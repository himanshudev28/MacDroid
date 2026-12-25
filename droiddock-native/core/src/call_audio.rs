//! Quiet the Mac while the phone is on a call, and put it back afterwards.
//!
//! # What it does
//!
//! When a call becomes `active` (answered, or dialled and off-hook):
//!
//! * a dedicated player (Music, Spotify, TV, VLC) that reports **playing** is
//!   paused, and remembered;
//! * otherwise, if sound is coming out of the Mac but nobody can say from what
//!   (a browser tab, a game, a meeting), the output volume is ducked to a
//!   quarter of its level, and the old level remembered.
//!
//! One second after the call goes `idle` the same thing is undone — but only
//! what this module did, and only if nobody touched it in between.
//!
//! # Why there is no play/pause key anywhere in here
//!
//! The media key is a *toggle* aimed at whichever app macOS currently thinks is
//! "now playing". Sent on a wrong guess it starts music in the middle of a
//! phone call, which is the exact opposite of the feature. So this module never
//! sends it. A player is told `pause` / `play` by name, over AppleScript, and
//! the script re-checks that player's own state in the same breath (VLC's only
//! verb is a toggle, so its script reads `playing` first). A browser tab has no
//! state anyone can read, so it is never "paused": it is ducked.
//!
//! # The rules, all of which are in [`Machine`] and unit-tested
//!
//! * Unknown is not "playing": no probe answer, no action.
//! * Resume only a player that is still running and still paused.
//! * Resume only if nothing new started making sound during the call. Some Macs
//!   always have a client holding the output open (a meeting app, a system
//!   equaliser); that is measured right after the pause as the *baseline*, so
//!   it does not block the resume for ever.
//! * Everything is remembered together with the output device it was done on.
//!   The volume goes back on *that* device, even if another one is in use by
//!   the end of the call; a player only resumes if the device is still the same
//!   (music must not come out of the speakers because the headphones left).
//! * Restore the volume only if it still reads the ducked value. That check
//!   makes it safe at any time, so a ducked volume is always put back: after a
//!   call of any length, when the link drops (or the phone is replaced by
//!   another one) and when DroidDock quits. Nothing is said on the wire when
//!   the Mac sleeps through the end of a call: the link is then found dead on
//!   wake, which is the same link drop.
//! * A *paused player* is only resumed at the end of the call it was paused
//!   for. After two hours, a link drop or a quit it stays paused: starting
//!   music on a guess is worse than leaving it off.
//!
//! # What is accepted
//!
//! Nothing is written to disk. If DroidDock crashes or is force-quit during a
//! call, the volume stays where it was ducked to until someone turns it up. A
//! device that is unplugged while ducked keeps the low level too: it is gone
//! when the call ends, and comes back under a new CoreAudio id.

use crate::host::{AppHandle, Manager};
use serde_json::Value;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Ducked volume, as a share of the level at the moment the call started.
const DUCK_PERCENT: u32 = 25;
/// After this long a paused player is left paused. A ducked volume is still
/// restored (see the module notes).
const MAX_CALL: Duration = Duration::from_secs(2 * 60 * 60);
/// How long after `idle` the Mac waits before undoing anything.
const RESUME_DELAY: Duration = Duration::from_secs(1);
/// How long after pausing the output is sampled for the baseline.
const BASELINE_DELAY: Duration = Duration::from_secs(3);
/// A read-back volume this close to what was set counts as "unchanged".
const VOLUME_SLACK: u8 = 1;

/// One dedicated player and what it says it is doing.
#[derive(Debug, Clone, PartialEq)]
pub struct Player {
    pub app: String,
    pub playing: bool,
}

/// Everything the decision needs to know about the Mac at one instant. Built
/// from CoreAudio and AppleScript in the app, by hand in the tests.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Probe {
    /// The default output device (a CoreAudio id) that `output_active`,
    /// `volume` and `muted` were read from. `None` = could not be read.
    pub device: Option<u32>,
    /// `None` = could not be read, or the phone's own audio stream is what is
    /// making the sound. Never treated as "playing" or as "silent".
    pub output_active: Option<bool>,
    /// Every dedicated player that is running and answered.
    pub players: Vec<Player>,
    pub volume: Option<u8>,
    pub muted: Option<bool>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Effect {
    /// Tell these players to pause.
    Pause(Vec<String>),
    /// Tell these players to play again.
    Resume(Vec<String>),
    /// Set the volume (0-100) of this output device.
    SetVolume { device: u32, level: u8 },
}

#[derive(Debug, Clone, PartialEq)]
enum Saved {
    Paused {
        apps: Vec<String>,
        /// Whether the output was still busy a few seconds after the pause.
        baseline_active: Option<bool>,
        /// The output they were playing to.
        device: Option<u32>,
    },
    Ducked {
        device: u32,
        from: u8,
        to: u8,
    },
}

/// The whole policy, with no clock, no CoreAudio and no AppleScript in it.
#[derive(Debug)]
pub struct Machine {
    in_call: bool,
    /// Bumped on every start / end / link drop, so a slow probe that comes back
    /// after the world moved on is recognised and ignored.
    epoch: u64,
    saved: Option<(Saved, Instant)>,
    /// DroidDock is quitting: nothing may be changed that nobody would undo.
    closed: bool,
}

impl Default for Machine {
    fn default() -> Self {
        Self::new()
    }
}

impl Machine {
    pub const fn new() -> Self {
        Machine { in_call: false, epoch: 0, saved: None, closed: false }
    }

    /// The phone reported an active call. Returns the epoch to probe under, or
    /// `None` when there is nothing to decide: this is a repeat (`active` is
    /// re-sent for every mute / speaker change), or a previous call's state is
    /// still held (two calls back to back share one pause).
    pub fn call_started(&mut self) -> Option<u64> {
        if self.in_call || self.closed {
            return None;
        }
        self.in_call = true;
        self.epoch += 1;
        if self.saved.is_some() {
            return None;
        }
        Some(self.epoch)
    }

    /// Decide what to quiet, from a probe taken after [`Self::call_started`].
    pub fn decide_start(&mut self, epoch: u64, probe: &Probe, now: Instant) -> Option<Effect> {
        if !self.in_call || self.epoch != epoch || self.saved.is_some() {
            return None;
        }
        // Silent, or unknown: either way there is nothing this may touch.
        if probe.output_active != Some(true) {
            return None;
        }
        let playing: Vec<String> = probe
            .players
            .iter()
            .filter(|p| p.playing && !p.app.is_empty())
            .map(|p| p.app.clone())
            .collect();
        if !playing.is_empty() {
            self.saved = Some((Saved::Paused { apps: playing.clone(), baseline_active: None, device: probe.device }, now));
            return Some(Effect::Pause(playing));
        }
        // Sound from something that cannot be named. A muted Mac is already
        // quiet: leave it alone.
        if probe.muted == Some(true) {
            return None;
        }
        let device = probe.device?;
        let from = probe.volume?;
        let to = (u32::from(from) * DUCK_PERCENT / 100) as u8;
        if to == 0 || to >= from {
            return None;
        }
        self.saved = Some((Saved::Ducked { device, from, to }, now));
        Some(Effect::SetVolume { device, level: to })
    }

    /// The output's state a few seconds after the players were paused.
    pub fn note_baseline(&mut self, epoch: u64, output_active: Option<bool>) {
        if !self.in_call || self.epoch != epoch {
            return;
        }
        if let Some((Saved::Paused { baseline_active, .. }, _)) = self.saved.as_mut() {
            *baseline_active = output_active;
        }
    }

    /// The quieting could not be carried out: there is nothing to undo later.
    pub fn effect_failed(&mut self, epoch: u64) {
        if self.epoch == epoch {
            self.saved = None;
        }
    }

    /// The phone reported `idle`. Returns the epoch to re-probe under after
    /// [`RESUME_DELAY`], or `None` when this module changed nothing.
    pub fn call_ended(&mut self) -> Option<u64> {
        if !self.in_call {
            return None;
        }
        self.in_call = false;
        self.epoch += 1;
        self.saved.as_ref()?;
        Some(self.epoch)
    }

    /// Decide what to undo. Consumes the saved state whatever the answer.
    /// `volume_of` reads one device's level now: the ducked device may no longer
    /// be the default one the probe describes.
    pub fn decide_end(
        &mut self,
        epoch: u64,
        probe: &Probe,
        now: Instant,
        volume_of: impl Fn(u32) -> Option<u8>,
    ) -> Option<Effect> {
        if self.in_call || self.epoch != epoch {
            return None;
        }
        match self.saved.take()? {
            (Saved::Paused { apps, baseline_active, device }, at) => {
                if now.saturating_duration_since(at) > MAX_CALL {
                    return None;
                }
                // Another output (headphones unplugged, a TV connected), or one
                // that cannot be read: playing there was never asked for.
                if device.is_none() || probe.device != device {
                    return None;
                }
                // Did something new start making sound during the call? If the
                // output was busy even right after the pause, that question
                // cannot be asked of CoreAudio and the players' own state
                // (below) is all there is.
                let quiet_enough = match baseline_active {
                    Some(true) => true,
                    _ => probe.output_active == Some(false),
                };
                if !quiet_enough {
                    return None;
                }
                let resume: Vec<String> = apps
                    .into_iter()
                    .filter(|app| probe.players.iter().any(|p| &p.app == app && !p.playing))
                    .collect();
                (!resume.is_empty()).then_some(Effect::Resume(resume))
            }
            (ducked @ Saved::Ducked { .. }, _) => unduck(ducked, volume_of),
        }
    }

    /// The phone is gone, and with it any word of how its call ends. Paused
    /// players stay paused. A ducked volume is still this module's to put back:
    /// returns the epoch to pass to [`Self::decide_restore`] after
    /// [`RESUME_DELAY`] (a link that comes straight back with the call still
    /// active keeps the duck instead of bouncing the volume).
    pub fn link_dropped(&mut self) -> Option<u64> {
        self.in_call = false;
        self.epoch += 1;
        if !matches!(self.saved, Some((Saved::Ducked { .. }, _))) {
            self.saved = None;
            return None;
        }
        Some(self.epoch)
    }

    /// Put a ducked volume back after a link drop. Does nothing if a call has
    /// started again since.
    pub fn decide_restore(&mut self, epoch: u64, volume_of: impl Fn(u32) -> Option<u8>) -> Option<Effect> {
        if self.in_call || self.epoch != epoch {
            return None;
        }
        self.saved.take().and_then(|(saved, _)| unduck(saved, volume_of))
    }

    /// DroidDock is quitting. Put a ducked volume back now, and change nothing
    /// from here on: the link is still up for part of the shutdown.
    pub fn quit(&mut self, volume_of: impl Fn(u32) -> Option<u8>) -> Option<Effect> {
        self.closed = true;
        self.in_call = false;
        self.epoch += 1;
        self.saved.take().and_then(|(saved, _)| unduck(saved, volume_of))
    }

    #[cfg(test)]
    fn holds_state(&self) -> bool {
        self.saved.is_some()
    }
}

/// The volume to put back, if the device still reads what it was ducked to: a
/// level anyone changed since is theirs, and a device that is gone has none.
fn unduck(saved: Saved, volume_of: impl Fn(u32) -> Option<u8>) -> Option<Effect> {
    let Saved::Ducked { device, from, to } = saved else { return None };
    let now_at = volume_of(device)?;
    (now_at.abs_diff(to) <= VOLUME_SLACK).then_some(Effect::SetVolume { device, level: from })
}

// ── The app side: probes and effects ─────────────────────────────────────

/// One machine for the process: there is one phone link and one Mac to quiet.
static MACHINE: Mutex<Machine> = Mutex::new(Machine::new());

fn machine() -> std::sync::MutexGuard<'static, Machine> {
    MACHINE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Take a decision and, when it is a volume change, carry it out before the
/// lock is released. Quitting and link drops look at the volume to see whether
/// it is still ducked, so they must never run between "decided to duck" and
/// "ducked". CoreAudio is in-process and answers at once; what is left for the
/// caller to do outside the lock is AppleScript.
fn settle(decide: impl FnOnce(&mut Machine) -> Option<Effect>) -> Option<Effect> {
    let mut m = machine();
    match decide(&mut m) {
        Some(Effect::SetVolume { device, level }) => {
            if !crate::mac_audio::set_device_volume_percent(device, level) {
                // Not ducked after all (or not restorable): nothing to undo.
                m.saved = None;
            }
            None
        }
        other => other,
    }
}

fn enabled(app: &AppHandle) -> bool {
    let cfg = app.state::<crate::AppState>().config.lock().unwrap_or_else(|e| e.into_inner()).clone();
    cfg.pause_media_on_call && !cfg.is_paused()
}

/// A `call` message from the phone (`state`: `ringing` | `active` | `idle`).
/// Ringing changes nothing: the Mac goes quiet when the call is taken, not when
/// the phone starts to ring.
pub fn on_call(app: &AppHandle, raw: &Value) {
    match raw.get("state").and_then(Value::as_str) {
        Some("active") => on_active(app),
        Some("idle") => on_idle(app),
        _ => {}
    }
}

fn on_active(app: &AppHandle) {
    if !enabled(app) {
        return;
    }
    let Some(epoch) = machine().call_started() else { return };
    let app = app.clone();
    crate::host::async_runtime::spawn(async move {
        let probe = probe(&app).await;
        let Some(pause) = settle(|m| m.decide_start(epoch, &probe, Instant::now())) else { return };
        if !run_script(&pause).await {
            machine().effect_failed(epoch);
            return;
        }
        tokio::time::sleep(BASELINE_DELAY).await;
        let active = crate::mac_media::audio_active(&app);
        machine().note_baseline(epoch, active);
    });
}

fn on_idle(app: &AppHandle) {
    // Not gated on the setting: what was changed is put back even if the
    // switch was turned off during the call.
    let Some(epoch) = machine().call_ended() else { return };
    let app = app.clone();
    crate::host::async_runtime::spawn(async move {
        tokio::time::sleep(RESUME_DELAY).await;
        let probe = probe(&app).await;
        let volume_of = crate::mac_audio::device_volume_percent;
        if let Some(resume) = settle(|m| m.decide_end(epoch, &probe, Instant::now(), volume_of)) {
            let _ = run_script(&resume).await;
        }
    });
}

/// The last link to the phone closed (or another phone took its place).
pub fn on_disconnect() {
    let Some(epoch) = machine().link_dropped() else { return };
    crate::host::async_runtime::spawn(async move {
        tokio::time::sleep(RESUME_DELAY).await;
        let _ = settle(|m| m.decide_restore(epoch, crate::mac_audio::device_volume_percent));
    });
}

/// DroidDock is quitting. Blocking and quick: no script, no other process.
pub fn on_quit() {
    let _ = settle(|m| m.quit(crate::mac_audio::device_volume_percent));
}

async fn probe(app: &AppHandle) -> Probe {
    // The players first: they are asked over AppleScript, which can take
    // seconds, and the rest has to describe the same moment.
    let players = read_players().await;
    Probe {
        device: crate::mac_audio::default_output_device(),
        output_active: crate::mac_media::audio_active(app),
        players,
        volume: crate::mac_audio::output_volume_percent(),
        muted: crate::mac_audio::output_muted(),
    }
}

/// The players this module may address, by the name AppleScript knows them by.
/// A closed list: these names are spliced into scripts.
const SCRIPTABLE: &[&str] = &["Music", "Spotify", "TV", "VLC"];

fn is_scriptable(app: &str) -> bool {
    SCRIPTABLE.contains(&app)
}

/// `state` of one iTunes-family player, or "" when it has none to give.
const STATE_BODY: &str = r#"tell application "@APP@"
  set ps to ""
  try
    set ps to (player state as text)
  end try
  return ps
end tell"#;

/// VLC answers a boolean rather than a state.
const VLC_STATE_BODY: &str = r#"tell application "VLC"
  if playing then return "playing"
  return "paused"
end tell"#;

fn state_body(app: &str) -> String {
    if app == "VLC" { VLC_STATE_BODY.to_string() } else { STATE_BODY.replace("@APP@", app) }
}

/// `pause` is idempotent for the iTunes family. VLC only has a toggle, so its
/// script reads `playing` first and toggles only out of that state.
fn pause_body(app: &str) -> String {
    if app == "VLC" {
        "tell application \"VLC\"\n  if playing then play\nend tell".to_string()
    } else {
        format!("tell application \"{app}\" to pause")
    }
}

/// VLC only says whether it is playing, so "paused" is worked out: it still has
/// an item, part-way through. After a stop there is no item and the time reads
/// -1 (or 0), and `play` would start the playlist again. If either property
/// cannot be read, nothing is played.
const VLC_RESUME_BODY: &str = r#"tell application "VLC"
  if not playing then
    set nm to ""
    set secs to 0
    try
      set nm to (name of current item) as text
      set secs to (current time) as integer
    end try
    if nm is not "" and nm is not "missing value" and secs > 0 then play
  end if
end tell"#;

/// Plays only a player that is paused right now: one that the user stopped, or
/// that moved on to another state, is left as it is.
fn resume_body(app: &str) -> String {
    if app == "VLC" {
        VLC_RESUME_BODY.to_string()
    } else {
        format!("tell application \"{app}\"\n  if (player state as text) is \"paused\" then play\nend tell")
    }
}

/// One line per running player: `app<TAB>state`. Each body is compiled at run
/// time (`run script`), so a player that is not installed cannot break the
/// script for the ones that are — see `mac_media`.
fn players_state_script() -> String {
    let mut script = String::from("set out to \"\"\nset sep to tab\nset eol to linefeed\n");
    for app in SCRIPTABLE {
        script.push_str(&format!(
            "try\n  if application \"{app}\" is running then set out to out & \"{app}\" & sep & (run script {}) & eol\nend try\n",
            crate::mac_media::as_literal(&state_body(app))
        ));
    }
    script.push_str("return out\n");
    script
}

/// Run `body_for(app)` against each named player that is still running.
fn command_script(apps: &[String], body_for: fn(&str) -> String) -> Option<String> {
    let mut script = String::new();
    for app in apps.iter().filter(|a| is_scriptable(a)) {
        script.push_str(&format!(
            "try\n  if application \"{app}\" is running then run script {}\nend try\n",
            crate::mac_media::as_literal(&body_for(app))
        ));
    }
    (!script.is_empty()).then_some(script)
}

/// Parse the probe's output. Unknown apps and empty states are dropped: a
/// player with nothing loaded is neither playing nor resumable.
pub fn parse_players(out: &str) -> Vec<Player> {
    out.lines()
        .filter_map(|line| {
            let (app, state) = line.trim_end_matches('\r').split_once('\t')?;
            let (app, state) = (app.trim(), state.trim());
            if !is_scriptable(app) || state.is_empty() {
                return None;
            }
            Some(Player { app: app.to_string(), playing: state.eq_ignore_ascii_case("playing") })
        })
        .collect()
}

async fn read_players() -> Vec<Player> {
    // No player running: nothing to ask, and no interpreter to fork.
    let running = crate::mac_media::running_app_names();
    if !crate::mac_media::any_running(&running, crate::mac_media::PLAYER_BUNDLES) {
        return Vec::new();
    }
    parse_players(&crate::mac_media::osascript(&players_state_script()).await)
}

/// Carry out a pause or a resume. Volume changes never get here: see [`settle`].
async fn run_script(effect: &Effect) -> bool {
    let script = match effect {
        Effect::Pause(apps) => command_script(apps, pause_body),
        Effect::Resume(apps) => command_script(apps, resume_body),
        Effect::SetVolume { .. } => None,
    };
    let Some(script) = script else { return false };
    crate::mac_media::osascript(&script).await;
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn player(app: &str, playing: bool) -> Player {
        Player { app: app.to_string(), playing }
    }

    /// The output device every test uses unless it is about changing it.
    const DEV: u32 = 42;
    /// Another one: headphones, a TV.
    const OTHER: u32 = 77;

    fn probe(output: Option<bool>, players: Vec<Player>, volume: Option<u8>) -> Probe {
        Probe { device: Some(DEV), output_active: output, players, volume, muted: Some(false) }
    }

    fn vol(level: u8) -> Effect {
        Effect::SetVolume { device: DEV, level }
    }

    /// Reads `level` on [`DEV`] and nothing anywhere else.
    fn dev_at(level: u8) -> impl Fn(u32) -> Option<u8> {
        move |d| (d == DEV).then_some(level)
    }

    fn started(m: &mut Machine, p: &Probe, now: Instant) -> Option<Effect> {
        let epoch = m.call_started().expect("a fresh call starts an epoch");
        m.decide_start(epoch, p, now)
    }

    fn ended(m: &mut Machine, p: &Probe, now: Instant) -> Option<Effect> {
        let epoch = m.call_ended()?;
        // The ducked device is still the one the probe read.
        m.decide_end(epoch, p, now, |d| p.volume.filter(|_| Some(d) == p.device))
    }

    /// A Mac at 80 with sound nobody can name, ducked to 20.
    fn ducked(t: Instant) -> Machine {
        let mut m = Machine::default();
        assert_eq!(started(&mut m, &probe(Some(true), vec![], Some(80)), t), Some(vol(20)));
        m
    }

    #[test]
    fn a_playing_player_is_paused_and_resumed() {
        let mut m = Machine::default();
        let t = Instant::now();
        let start = probe(Some(true), vec![player("Spotify", true)], Some(60));
        assert_eq!(started(&mut m, &start, t), Some(Effect::Pause(vec!["Spotify".into()])));

        let end = probe(Some(false), vec![player("Spotify", false)], Some(60));
        assert_eq!(ended(&mut m, &end, t + Duration::from_secs(90)), Some(Effect::Resume(vec!["Spotify".into()])));
        assert!(!m.holds_state(), "the saved state is used once");
    }

    #[test]
    fn only_the_players_that_were_playing_are_paused() {
        let mut m = Machine::default();
        let t = Instant::now();
        // Music is open and paused, Spotify is what is actually playing.
        let start = probe(Some(true), vec![player("Music", false), player("Spotify", true)], Some(60));
        assert_eq!(started(&mut m, &start, t), Some(Effect::Pause(vec!["Spotify".into()])));
        let end = probe(Some(false), vec![player("Music", false), player("Spotify", false)], Some(60));
        // Music was paused before the call: it is not this module's to start.
        assert_eq!(ended(&mut m, &end, t), Some(Effect::Resume(vec!["Spotify".into()])));
    }

    #[test]
    fn nothing_is_touched_when_the_output_is_silent_or_unknown() {
        for output in [Some(false), None] {
            let mut m = Machine::default();
            // A player that claims to be playing is not enough on its own.
            let p = probe(output, vec![player("Music", true)], Some(60));
            assert_eq!(started(&mut m, &p, Instant::now()), None, "output {output:?}");
            assert!(!m.holds_state());
            assert_eq!(m.call_ended(), None, "nothing was changed, so nothing is undone");
        }
    }

    #[test]
    fn sound_with_no_player_ducks_the_volume_and_restores_it() {
        let mut m = Machine::default();
        let t = Instant::now();
        // A paused player is not the source: the sound is something else.
        let start = probe(Some(true), vec![player("Music", false)], Some(80));
        assert_eq!(started(&mut m, &start, t), Some(vol(20)));
        let end = probe(Some(true), vec![], Some(20));
        assert_eq!(ended(&mut m, &end, t + Duration::from_secs(30)), Some(vol(80)));
    }

    #[test]
    fn a_read_back_one_step_off_still_counts_as_unchanged() {
        let mut m = Machine::default();
        let t = Instant::now();
        assert_eq!(started(&mut m, &probe(Some(true), vec![], Some(50)), t), Some(vol(12)));
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(13)), t), Some(vol(50)));
    }

    #[test]
    fn a_volume_the_user_changed_is_left_alone() {
        let mut m = Machine::default();
        let t = Instant::now();
        assert_eq!(started(&mut m, &probe(Some(true), vec![], Some(80)), t), Some(vol(20)));
        // Turned up during the call.
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(45)), t), None);
        assert!(!m.holds_state());
    }

    #[test]
    fn a_muted_or_already_quiet_mac_is_not_ducked() {
        let mut m = Machine::default();
        let mut p = probe(Some(true), vec![], Some(80));
        p.muted = Some(true);
        assert_eq!(started(&mut m, &p, Instant::now()), None, "setting a level would clear mute");

        for quiet in [0u8, 1, 3] {
            let mut m = Machine::default();
            assert_eq!(started(&mut m, &probe(Some(true), vec![], Some(quiet)), Instant::now()), None, "volume {quiet}");
        }
        // No software volume on this output (HDMI): nothing to duck with.
        let mut m = Machine::default();
        assert_eq!(started(&mut m, &probe(Some(true), vec![], None), Instant::now()), None);
    }

    #[test]
    fn a_player_the_user_resumed_or_quit_is_not_played_again() {
        let t = Instant::now();
        let start = probe(Some(true), vec![player("Music", true)], Some(60));

        // Resumed by hand during the call: it is playing, nothing to do.
        let mut m = Machine::default();
        started(&mut m, &start, t);
        assert_eq!(ended(&mut m, &probe(Some(true), vec![player("Music", true)], Some(60)), t), None);

        // Quit during the call: `play` would launch it again.
        let mut m = Machine::default();
        started(&mut m, &start, t);
        assert_eq!(ended(&mut m, &probe(Some(false), vec![], Some(60)), t), None);
        assert!(!m.holds_state());
    }

    #[test]
    fn something_new_playing_at_the_end_blocks_the_resume() {
        let mut m = Machine::default();
        let t = Instant::now();
        let epoch = m.call_started().unwrap();
        m.decide_start(epoch, &probe(Some(true), vec![player("Spotify", true)], Some(60)), t);
        // After the pause the Mac was silent…
        m.note_baseline(epoch, Some(false));
        // …and at the end it is not: the user started a video meanwhile.
        let end = probe(Some(true), vec![player("Spotify", false)], Some(60));
        assert_eq!(ended(&mut m, &end, t), None);
    }

    #[test]
    fn an_output_that_is_always_busy_does_not_block_the_resume() {
        let mut m = Machine::default();
        let t = Instant::now();
        let epoch = m.call_started().unwrap();
        m.decide_start(epoch, &probe(Some(true), vec![player("Spotify", true)], Some(60)), t);
        // Still busy right after the pause: some other client holds it open.
        m.note_baseline(epoch, Some(true));
        let end = probe(Some(true), vec![player("Spotify", false)], Some(60));
        assert_eq!(ended(&mut m, &end, t), Some(Effect::Resume(vec!["Spotify".into()])));
    }

    #[test]
    fn an_unknown_output_at_the_end_blocks_the_resume() {
        let mut m = Machine::default();
        let t = Instant::now();
        started(&mut m, &probe(Some(true), vec![player("Spotify", true)], Some(60)), t);
        assert_eq!(ended(&mut m, &probe(None, vec![player("Spotify", false)], Some(60)), t), None);
    }

    #[test]
    fn repeated_active_messages_are_one_call() {
        let mut m = Machine::default();
        let t = Instant::now();
        let p = probe(Some(true), vec![player("Music", true)], Some(60));
        assert!(started(&mut m, &p, t).is_some());
        // Mute and speaker changes re-send `active`.
        assert_eq!(m.call_started(), None);
        assert_eq!(m.call_started(), None);
        let end = probe(Some(false), vec![player("Music", false)], Some(60));
        assert_eq!(ended(&mut m, &end, t), Some(Effect::Resume(vec!["Music".into()])));
        // And a second `idle` undoes nothing twice.
        assert_eq!(m.call_ended(), None);
    }

    #[test]
    fn a_probe_that_answers_after_the_call_ended_is_ignored() {
        let mut m = Machine::default();
        let t = Instant::now();
        let epoch = m.call_started().unwrap();
        // The call ends while AppleScript is still thinking.
        assert_eq!(m.call_ended(), None);
        let late = probe(Some(true), vec![player("Music", true)], Some(60));
        assert_eq!(m.decide_start(epoch, &late, t), None, "pausing now would never be undone");
        assert!(!m.holds_state());
    }

    #[test]
    fn a_second_call_within_the_resume_delay_keeps_the_first_pause() {
        let mut m = Machine::default();
        let t = Instant::now();
        started(&mut m, &probe(Some(true), vec![player("Music", true)], Some(60)), t);
        let end_epoch = m.call_ended().expect("there is something to undo");
        // The next call starts before the one-second resume fires.
        assert_eq!(m.call_started(), None, "the held pause carries over; nothing new to probe");
        let quiet = probe(Some(false), vec![player("Music", false)], Some(60));
        assert_eq!(m.decide_end(end_epoch, &quiet, t, dev_at(60)), None, "the first call's resume is stale");
        assert!(m.holds_state());
        // The second call's end resumes it.
        assert_eq!(ended(&mut m, &quiet, t), Some(Effect::Resume(vec!["Music".into()])));
    }

    #[test]
    fn after_two_hours_players_stay_paused_but_the_volume_comes_back() {
        let t = Instant::now();
        let long = t + MAX_CALL + Duration::from_secs(1);

        let mut m = Machine::default();
        started(&mut m, &probe(Some(true), vec![player("Music", true)], Some(60)), t);
        assert_eq!(ended(&mut m, &probe(Some(false), vec![player("Music", false)], Some(60)), long), None);
        assert!(!m.holds_state());

        // Nobody touched the level: it is still ours to put back.
        let mut m = ducked(t);
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(20)), long), Some(vol(80)));
        // Touched: left alone, however long the call was.
        let mut m = ducked(t);
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(35)), long), None);
    }

    /// An internet call rings or is taken during a carrier call and ends: the
    /// phone announces the carrier call as `active` again, never `idle`.
    #[test]
    fn a_call_announced_again_is_still_the_same_call() {
        let t = Instant::now();
        let mut m = Machine::default();
        let start = probe(Some(true), vec![player("Music", true)], Some(60));
        assert!(started(&mut m, &start, t).is_some());
        // Taken (active), over (the carrier call again), and once more for a
        // mute change. None of them looks at the players again: something the
        // user started meanwhile must not be paused.
        for _ in 0..3 {
            assert_eq!(m.call_started(), None);
        }
        assert!(m.holds_state());
        // One `idle` at the very end undoes the one pause.
        let quiet = probe(Some(false), vec![player("Music", false)], Some(60));
        assert_eq!(ended(&mut m, &quiet, t), Some(Effect::Resume(vec!["Music".into()])));
        assert_eq!(m.call_ended(), None);

        let mut m = ducked(t);
        assert_eq!(m.call_started(), None, "not ducked a second time, to a quarter of a quarter");
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(20)), t), Some(vol(80)));
    }

    #[test]
    fn a_dropped_link_leaves_players_paused() {
        let mut m = Machine::default();
        let t = Instant::now();
        started(&mut m, &probe(Some(true), vec![player("Music", true)], Some(60)), t);
        assert_eq!(m.link_dropped(), None, "nothing to restore later");
        assert!(!m.holds_state());
        // The phone reconnects and reports idle: nothing is resumed on a guess.
        assert_eq!(m.call_ended(), None);
        // And the next call starts clean.
        assert!(m.call_started().is_some());
    }

    #[test]
    fn a_dropped_link_puts_a_ducked_volume_back() {
        let t = Instant::now();
        let mut m = ducked(t);
        let epoch = m.link_dropped().expect("a ducked volume is restored after a drop");
        assert_eq!(m.decide_restore(epoch, dev_at(20)), Some(vol(80)));
        assert!(!m.holds_state(), "used once");
        assert_eq!(m.decide_restore(epoch, dev_at(20)), None);
        // The next call ducks afresh from the restored level.
        assert_eq!(started(&mut m, &probe(Some(true), vec![], Some(80)), t), Some(vol(20)));

        // Changed by hand during the call: left alone.
        let mut m = ducked(t);
        let epoch = m.link_dropped().unwrap();
        assert_eq!(m.decide_restore(epoch, dev_at(50)), None);
        assert!(!m.holds_state());

        // Nothing was ducked: nothing to do.
        let mut m = Machine::default();
        assert_eq!(m.link_dropped(), None);
    }

    #[test]
    fn a_link_that_drops_between_the_end_and_the_restore_still_restores() {
        let mut m = ducked(Instant::now());
        let end_epoch = m.call_ended().unwrap();
        // The phone reports idle and is gone within the one-second delay.
        let drop_epoch = m.link_dropped().expect("the pending restore carries over");
        let p = probe(Some(true), vec![], Some(20));
        assert_eq!(m.decide_end(end_epoch, &p, Instant::now(), dev_at(20)), None, "stale");
        assert_eq!(m.decide_restore(drop_epoch, dev_at(20)), Some(vol(80)));
    }

    #[test]
    fn a_link_that_comes_straight_back_mid_call_keeps_the_duck() {
        let t = Instant::now();
        let mut m = ducked(t);
        let epoch = m.link_dropped().unwrap();
        // Reconnected within the delay; the call is still active.
        assert_eq!(m.call_started(), None, "the held duck carries over");
        assert_eq!(m.decide_restore(epoch, dev_at(20)), None, "no bounce");
        assert_eq!(ended(&mut m, &probe(Some(true), vec![], Some(20)), t), Some(vol(80)));
    }

    #[test]
    fn quitting_puts_a_ducked_volume_back_and_changes_nothing_after() {
        let t = Instant::now();
        let mut m = ducked(t);
        assert_eq!(m.quit(dev_at(20)), Some(vol(80)));
        assert!(!m.holds_state());
        // The link outlives the first seconds of a quit: `active` again (a mute
        // change re-sends it) must not duck a Mac nobody would un-duck.
        assert_eq!(m.call_started(), None);

        // The user's own level wins at quit too.
        assert_eq!(ducked(t).quit(dev_at(65)), None);
        // Paused players are not started by a quit.
        let mut m = Machine::default();
        started(&mut m, &probe(Some(true), vec![player("Music", true)], Some(60)), t);
        assert_eq!(m.quit(dev_at(60)), None);
        // A decision that was still being made when the quit came is void.
        let mut m = Machine::default();
        let epoch = m.call_started().unwrap();
        assert_eq!(m.quit(dev_at(80)), None);
        assert_eq!(m.decide_start(epoch, &probe(Some(true), vec![], Some(80)), t), None);
    }

    #[test]
    fn the_volume_is_restored_on_the_device_that_was_ducked() {
        let t = Instant::now();
        // The user switched to another output during the call. Its level is
        // nobody's business here; the first device is put back.
        let mut m = ducked(t);
        let end = Probe { device: Some(OTHER), ..probe(Some(true), vec![], Some(20)) };
        let epoch = m.call_ended().unwrap();
        let levels = |d: u32| match d {
            DEV => Some(20),
            OTHER => Some(55),
            _ => None,
        };
        assert_eq!(m.decide_end(epoch, &end, t, levels), Some(vol(80)));

        // The other device happens to read the ducked level, the ducked one was
        // changed: neither is touched.
        let mut m = ducked(t);
        let epoch = m.call_ended().unwrap();
        let levels = |d: u32| match d {
            DEV => Some(40),
            OTHER => Some(20),
            _ => None,
        };
        assert_eq!(m.decide_end(epoch, &end, t, levels), None);

        // The ducked device is gone (unplugged headphones): nothing to set.
        let mut m = ducked(t);
        let epoch = m.call_ended().unwrap();
        assert_eq!(m.decide_end(epoch, &end, t, |d| (d == OTHER).then_some(20)), None);
        assert!(!m.holds_state());

        // No device could be read at the start: nothing is ducked at all.
        let mut m = Machine::default();
        let blind = Probe { device: None, ..probe(Some(true), vec![], Some(80)) };
        assert_eq!(started(&mut m, &blind, t), None);
    }

    #[test]
    fn players_only_resume_on_the_output_they_were_playing_to() {
        let t = Instant::now();
        let start = probe(Some(true), vec![player("Spotify", true)], Some(60));
        let quiet = probe(Some(false), vec![player("Spotify", false)], Some(60));

        // Headphones unplugged during the call: the speakers stay silent.
        let mut m = Machine::default();
        started(&mut m, &start, t);
        assert_eq!(ended(&mut m, &Probe { device: Some(OTHER), ..quiet.clone() }, t), None);
        assert!(!m.holds_state());

        // Unknown is not "the same", at either end.
        let mut m = Machine::default();
        started(&mut m, &start, t);
        assert_eq!(ended(&mut m, &Probe { device: None, ..quiet.clone() }, t), None);
        let mut m = Machine::default();
        started(&mut m, &Probe { device: None, ..start.clone() }, t);
        assert_eq!(ended(&mut m, &Probe { device: None, ..quiet.clone() }, t), None);

        // Away and back again by the end of the call: resumes.
        let mut m = Machine::default();
        started(&mut m, &start, t);
        assert_eq!(ended(&mut m, &quiet, t), Some(Effect::Resume(vec!["Spotify".into()])));
    }

    #[test]
    fn a_failed_effect_leaves_nothing_to_undo() {
        let mut m = Machine::default();
        let epoch = m.call_started().unwrap();
        assert!(m.decide_start(epoch, &probe(Some(true), vec![], Some(80)), Instant::now()).is_some());
        m.effect_failed(epoch);
        assert_eq!(m.call_ended(), None);
    }

    #[test]
    fn the_probe_output_is_parsed_strictly() {
        let out = "Music\tpaused\nSpotify\tplaying\nVLC\tplaying\r\nTV\t\nSafari\tplaying\ngarbage\n";
        assert_eq!(
            parse_players(out),
            vec![player("Music", false), player("Spotify", true), player("VLC", true)]
        );
        assert!(parse_players("").is_empty());
        // `stopped` is kept as "not playing"; whether it may be played again is
        // the resume script's own "is paused" check, not this parser's call.
        assert_eq!(parse_players("Music\tstopped\n"), vec![player("Music", false)]);
    }

    #[test]
    fn scripts_only_ever_name_the_known_players() {
        let hostile = vec!["Music".to_string(), "X\" to do shell script \"id".to_string()];
        let script = command_script(&hostile, pause_body).unwrap();
        assert!(script.contains("application \"Music\""));
        assert!(!script.contains("shell script"));
        assert!(command_script(&["Nope".to_string()], pause_body).is_none());
    }

    #[test]
    fn vlc_is_only_toggled_out_of_a_known_state() {
        assert!(pause_body("VLC").contains("if playing then play"));
        // Not playing is not enough to press play: VLC looks the same after a
        // stop. An item part-way through is what "paused" means.
        let vlc = resume_body("VLC");
        assert!(!vlc.contains("if not playing then play"));
        assert!(vlc.contains("name of current item") && vlc.contains("current time"));
        assert!(vlc.contains(r#"if nm is not "" and nm is not "missing value" and secs > 0 then play"#));
        assert!(resume_body("Spotify").contains("is \"paused\" then play"));
        assert_eq!(pause_body("Music"), "tell application \"Music\" to pause");
    }

    /// Compiling is the assertion: a script that does not parse is a feature
    /// that is silently dead (see the same test in `mac_media`).
    #[test]
    #[cfg(target_os = "macos")]
    fn the_generated_scripts_compile_on_this_mac() {
        let all: Vec<String> = SCRIPTABLE.iter().map(|s| s.to_string()).collect();
        for (name, script) in [
            ("state", players_state_script()),
            ("pause", command_script(&all, pause_body).unwrap()),
            ("resume", command_script(&all, resume_body).unwrap()),
        ] {
            let src = std::env::temp_dir().join(format!("droiddock-callaudio-{name}.applescript"));
            std::fs::write(&src, script).unwrap();
            let out = std::process::Command::new("/usr/bin/osacompile")
                .arg("-o")
                .arg("/dev/null")
                .arg(&src)
                .output()
                .expect("osacompile is part of the base macOS install");
            let _ = std::fs::remove_file(&src);
            assert!(out.status.success(), "the {name} script does not compile:\n{}", String::from_utf8_lossy(&out.stderr));
        }
    }
}
