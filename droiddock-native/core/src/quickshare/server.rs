//! Advertising this Mac as a Quick Share target, and accepting the transfers
//! that result.
//!
//! Off by default and explicitly opt-in: while it runs, this Mac is visible to
//! *everyone* on the local network — Quick Share's "contacts only" visibility
//! needs Google account state a third-party implementation cannot obtain, so
//! "visible to everyone" is the only mode available. That is a real privacy
//! decision and belongs to the user, not to a default.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::net::IpAddr;
use std::sync::{Arc, Mutex};

use mdns_sd::{ServiceDaemon, ServiceInfo};
use crate::host::{AppHandle, Emitter, Manager};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, oneshot};

use super::connection::{self, Event, IncomingFile};
use super::wire::{self, DeviceType, EndpointId};

/// Inbound connections at once, and per peer address. Nearby phones need the
/// listener open on every interface, so abuse is bounded here instead.
const MAX_CONNECTIONS: usize = 16;
const MAX_PER_IP: usize = 3;
/// Consent prompts that may be on screen at once; more are refused, not queued.
const MAX_PENDING_PROMPTS: usize = 3;

#[derive(Default)]
struct ConnTable {
    total: usize,
    per_ip: HashMap<IpAddr, usize>,
}

impl ConnTable {
    fn try_take(&mut self, ip: IpAddr, max_total: usize, max_ip: usize) -> bool {
        let n = self.per_ip.get(&ip).copied().unwrap_or(0);
        if self.total >= max_total || n >= max_ip {
            return false;
        }
        self.total += 1;
        self.per_ip.insert(ip, n + 1);
        true
    }
    fn release(&mut self, ip: IpAddr) {
        self.total = self.total.saturating_sub(1);
        match self.per_ip.get_mut(&ip) {
            Some(n) if *n > 1 => *n -= 1,
            _ => {
                self.per_ip.remove(&ip);
            }
        }
    }
}

/// Holds one connection slot; dropping it frees the slot however the task ends.
struct ConnSlot(Arc<Mutex<ConnTable>>, IpAddr);
impl Drop for ConnSlot {
    fn drop(&mut self) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).release(self.1);
    }
}

struct Running {
    task: crate::host::async_runtime::JoinHandle<()>,
    daemon: ServiceDaemon,
    advert: Advert,
}

/// What is needed to (re-)register the mDNS advert, and what is registered now.
/// The listener outlives any one network; the advert is re-registered whenever
/// the Mac's LAN addresses change (see [`refresh_advert`]).
struct Advert {
    instance: String,
    host: String,
    port: u16,
    txt: HashMap<String, String>,
    /// Addresses in the live registration; empty = not registered (offline).
    ips: Vec<IpAddr>,
    /// Full service name while registered.
    fullname: Option<String>,
}

impl Advert {
    /// Make the registration match `ips`. Returns true when something changed.
    fn sync(&mut self, daemon: &ServiceDaemon, mut ips: Vec<IpAddr>) -> bool {
        if !advert_needs_update(&self.ips, &ips, self.fullname.is_some()) {
            return false;
        }
        if let Some(old) = self.fullname.take() {
            let _ = daemon.unregister(&old);
        }
        self.ips.clear();
        if ips.is_empty() {
            eprintln!("[quickshare] no network interface: advert withdrawn until one is back");
            return true;
        }
        match ServiceInfo::new(wire::SERVICE_TYPE, &self.instance, &self.host, &ips[..], self.port, self.txt.clone()) {
            Ok(service) => {
                let name = service.get_fullname().to_string();
                match daemon.register(service) {
                    Ok(()) => {
                        eprintln!("[quickshare] advertising {} on {ips:?} port {}", self.instance, self.port);
                        self.fullname = Some(name);
                        ips.sort();
                        self.ips = ips;
                    }
                    Err(e) => eprintln!("[quickshare] mDNS register failed: {e}"),
                }
            }
            Err(e) => eprintln!("[quickshare] mDNS service info invalid: {e}"),
        }
        true
    }
}

/// Whether the registration has to be redone: the address set changed, or there
/// are addresses and nothing is registered. Order does not matter.
fn advert_needs_update(registered: &[IpAddr], now: &[IpAddr], is_registered: bool) -> bool {
    let mut a = registered.to_vec();
    let mut b = now.to_vec();
    a.sort();
    b.sort();
    a != b || (!b.is_empty() && !is_registered)
}

/// The paired phone is the only sender that may skip the prompt, and it is
/// recognised by address, never by the name it advertises (anyone can claim a
/// name): the Quick Share connection must come from the very address the
/// phone's authenticated DroidDock link comes from. No Wi-Fi link (or only the
/// USB / Bluetooth one) means no known address, so the prompt is shown.
///
/// `phone` is `ws_server::phone_lan_ip`: known only for a TLS Wi-Fi link that is
/// live and not stalled. This is trust in an *address*: anything that arrives
/// from it is saved, so the address must also be on the network the user
/// turned the setting on in (`same_network`), or a stranger holding the same
/// address elsewhere would qualify.
fn auto_accept_allowed(enabled: bool, sender: IpAddr, phone: Option<IpAddr>, same_network: bool) -> bool {
    enabled && same_network && sender_is_phone(sender, phone)
}

fn sender_is_phone(sender: IpAddr, phone: Option<IpAddr>) -> bool {
    let canon = |ip: IpAddr| match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(ip, IpAddr::V4),
        v4 => v4,
    };
    let sender = canon(sender);
    !sender.is_loopback() && !sender.is_unspecified() && phone.map(canon) == Some(sender)
}

/// Remember the network "Accept from my phone automatically" was turned on in.
/// Runs right after the setting is saved. If the network cannot be identified
/// the switch goes back off and the user is told, rather than staying on and
/// silently doing nothing.
pub async fn arm_auto_accept(app: AppHandle) {
    let net = crate::net_identity::current().await;
    let updated = {
        let state = app.state::<crate::AppState>();
        let mut cfg = state.config.lock().unwrap_or_else(|e| e.into_inner());
        if !cfg.quick_share_auto_accept {
            return; // turned off again while the network was being read
        }
        if net.is_none() {
            cfg.quick_share_auto_accept = false;
        }
        cfg.quick_share_auto_accept_net = net.clone();
        crate::config::save(&app, &cfg);
        cfg.clone()
    };
    let _ = app.emit("config", &updated);
    if net.is_none() {
        eprintln!("[quickshare] auto-accept not armed: this network could not be identified");
        let text = "This network could not be identified, so files from your phone will still ask first.";
        let _ = app.emit("wifi-event", serde_json::json!({ "kind": "bad", "action": "notice", "key": text, "text": text }));
    }
}

#[derive(Default)]
pub struct QuickShareState {
    running: Mutex<Option<Running>>,
    /// Transfers waiting on the user's accept/reject.
    pending: Mutex<HashMap<u64, oneshot::Sender<bool>>>,
    next_id: AtomicU64,
    /// The network the user was last told auto-accept is not armed on.
    hinted_net: Mutex<Option<String>>,
    /// Serialises start / stop driven by the setting, so quick toggles cannot
    /// leave two listeners (or one that outlived its switch).
    apply: tokio::sync::Mutex<()>,
}

#[derive(Clone, serde::Serialize)]
struct RequestPayload {
    id: u64,
    peer: String,
    pin: String,
    files: Vec<IncomingFile>,
}

/// Begin advertising and accepting. Idempotent: calling it while already
/// running is a no-op rather than a second advertisement.
pub async fn start(app: AppHandle) -> Result<u16, String> {
    if app.state::<QuickShareState>().running.lock().unwrap().is_some() {
        return Err("Quick Share is already running".into());
    }

    // Port 0: the protocol carries the port in the mDNS record, so there is no
    // reason to fight over a fixed one.
    let listener = TcpListener::bind(("0.0.0.0", 0))
        .await
        .map_err(|e| format!("could not listen for Quick Share: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| e.to_string())?
        .port();

    let endpoint_id = EndpointId::random();
    let device_name = crate::mdns::instance_name(&app);
    let instance = wire::mdns_instance_name(&endpoint_id);
    let info_blob = wire::endpoint_info(DeviceType::Laptop, &device_name);

    // No address yet (launched before Wi-Fi came up) is not an error: the
    // listener is ready, and `refresh_advert` registers the advert the moment an
    // interface appears. This used to fail here and leave Quick Share off for
    // the whole session although the setting was on.
    let ips = crate::mdns::lan_ipv4s();

    let daemon = crate::mdns::shared_daemon().map_err(|e| format!("mDNS unavailable: {e}"))?;
    let mut txt = HashMap::new();
    txt.insert(
        "n".to_string(),
        base64::Engine::encode(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD,
            &info_blob,
        ),
    );
    let mut advert = Advert {
        instance: instance.clone(),
        // Our own host record, for the same reason the DroidDock advert uses one:
        // never collide with whatever else claims `<host>.local.`
        host: format!("droiddock-qs-{}.local.", endpoint_id.as_str()),
        port,
        txt,
        ips: Vec::new(),
        fullname: None,
    };
    advert.sync(&daemon, ips);

    eprintln!("[quickshare] listening as {device_name:?} ({instance}) on port {port}");

    let handle = app.clone();
    let conns = Arc::new(Mutex::new(ConnTable::default()));
    let task = crate::host::async_runtime::spawn(async move {
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(a) => a,
                Err(e) => {
                    // Back off: EMFILE etc. fail instantly and would spin.
                    eprintln!("[quickshare] accept error: {e}");
                    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                    continue;
                }
            };
            let ip = peer.ip();
            if !conns.lock().unwrap_or_else(|e| e.into_inner()).try_take(ip, MAX_CONNECTIONS, MAX_PER_IP) {
                eprintln!("[quickshare] too many connections; dropping {peer}");
                continue; // `stream` drops here, closing the socket
            }
            let slot = ConnSlot(conns.clone(), ip);
            let app = handle.clone();
            let dest = match crate::transfer::download_dir(&app) {
                Some(d) => d,
                None => {
                    eprintln!("[quickshare] no Downloads directory; refusing {peer}");
                    continue;
                }
            };
            crate::host::async_runtime::spawn(async move {
                let _slot = slot;
                let (tx, rx) = mpsc::unbounded_channel();
                let pump = crate::host::async_runtime::spawn(forward_events(app.clone(), rx, ip));
                if let Err(e) = connection::serve(stream, dest, tx).await {
                    eprintln!("[quickshare] {peer}: {e}");
                }
                let _ = pump.await;
            });
        }
    });

    *app.state::<QuickShareState>().running.lock().unwrap() =
        Some(Running { task, daemon, advert });
    Ok(port)
}

/// Re-register the advert when the Mac's LAN addresses changed. The advert
/// carries explicit addresses, and they were only ever read once, at start: after
/// a Wi-Fi change it kept pointing nearby devices at an address this Mac no
/// longer had. Called by `mdns::run` on its interface poll and on every network
/// change the host reports; cheap, and a no-op when Quick Share is off.
pub fn refresh_advert(app: &AppHandle) {
    let state = app.state::<QuickShareState>();
    let mut guard = state.running.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(running) = guard.as_mut() {
        let Running { daemon, advert, .. } = running;
        advert.sync(daemon, crate::mdns::lan_ipv4s());
    }
}

/// Stop advertising and drop the listener. In-flight transfers are cut off —
/// the user asked to stop being visible, and finishing quietly in the
/// background is not what that means.
pub fn stop(app: &AppHandle) {
    let taken = app.state::<QuickShareState>().running.lock().unwrap().take();
    if let Some(running) = taken {
        // Wait (briefly) for the goodbye packet to go out. At quit, this is
        // the last chance; without it the process can end first and phones
        // keep offering this Mac as a Quick Share target.
        if let Some(name) = &running.advert.fullname {
            if let Ok(done) = running.daemon.unregister(name) {
                let _ = done.recv_timeout(std::time::Duration::from_millis(500));
            }
        }
        // The daemon is shared (see `mdns::shared_daemon`); only quit stops it.
        running.task.abort();
        eprintln!("[quickshare] stopped advertising");
    }
    // Anything waiting on consent will never get an answer now; decline so the
    // peer is told rather than left hanging until its own timeout.
    for (_, tx) in app.state::<QuickShareState>().pending.lock().unwrap().drain() {
        let _ = tx.send(false);
    }
}

pub fn is_running(app: &AppHandle) -> bool {
    app.state::<QuickShareState>().running.lock().unwrap().is_some()
}

/// What the Transfers page calls a share: the file's name, or the first name
/// and how many more.
fn share_name(files: &[IncomingFile]) -> String {
    match files {
        [] => "Quick Share".into(),
        [one] => one.name.clone(),
        [first, rest @ ..] => format!("{} + {} more", first.name, rest.len()),
    }
}

/// Whether to tell the user that auto-accept is on but does not apply here: the
/// paired phone just offered files on a network other than the one the switch
/// was turned on in (a new router, a move). Not when the network cannot be
/// identified, since turning the switch on again would not help there, and
/// once per network: somebody who only wants it at home is told once.
fn rearm_hint_due(armed: Option<&str>, now: Option<&str>, hinted: Option<&str>) -> bool {
    now.is_some() && !crate::net_identity::same_network(armed, now) && hinted != now
}

/// Also a key in `i18n/*.json`: a changed word needs its translations changed too.
const REARM_HINT: &str = "Files from your phone are not accepted automatically on this network. To allow it here, turn \"Accept from my phone automatically\" off and on again in Settings.";

/// Translate one connection's events into Tauri events, holding the consent
/// channel until the UI answers.
///
/// Every event names the request it belongs to. That id is this connection's
/// own and is never kept anywhere shared: two transfers at once (one accepted
/// automatically, one waiting for an answer) used to overwrite each other's, and
/// the UI then closed the wrong prompt or kept one open that was over. An event
/// from a connection that never got as far as a request carries a null id.
async fn forward_events(app: AppHandle, mut rx: mpsc::UnboundedReceiver<Event>, sender_ip: IpAddr) {
    // One Transfers entry per share, opened by its first progress (so a
    // declined share never shows up) and closed by however it ends.
    let mut offered: Vec<IncomingFile> = Vec::new();
    let mut tracked: Option<crate::transfer_log::Tracked> = None;
    let mut request: Option<u64> = None;
    while let Some(event) = rx.recv().await {
        let state = app.state::<QuickShareState>();
        match event {
            Event::Introduced { peer, pin, files, reply } => {
                // The user's own paired phone, recognised by the address of its
                // authenticated link, may skip the prompt (opt-in setting).
                let (enabled, armed_net) = {
                    let cfg = app.state::<crate::AppState>().config.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    (cfg.quick_share_auto_accept, cfg.quick_share_auto_accept_net)
                };
                let phone_ip = if enabled {
                    let stalled = app.state::<crate::link_quality::LinkQuality>().is_stalled();
                    crate::ws_server::phone_lan_ip(app.state::<crate::ws_server::SharedState>().inner(), stalled).await
                } else {
                    None
                };
                // The network is read last, and only for a sender that already
                // matched the phone: it costs two short process launches.
                let mut same_network = false;
                if enabled && sender_is_phone(sender_ip, phone_ip) {
                    let now = crate::net_identity::current().await;
                    same_network = crate::net_identity::same_network(armed_net.as_deref(), now.as_deref());
                    let mut hinted = state.hinted_net.lock().unwrap_or_else(|e| e.into_inner());
                    if rearm_hint_due(armed_net.as_deref(), now.as_deref(), hinted.as_deref()) {
                        *hinted = now;
                        let _ = app.emit("wifi-event", serde_json::json!({ "kind": "info", "action": "notice", "key": REARM_HINT, "text": REARM_HINT }));
                    }
                }
                if auto_accept_allowed(enabled, sender_ip, phone_ip, same_network) {
                    offered = files.clone();
                    let id = state.next_id.fetch_add(1, Ordering::Relaxed);
                    eprintln!("[quickshare] auto-accepting {} file(s) from the paired phone at {sender_ip}", files.len());
                    if reply.send(true).is_ok() {
                        request = Some(id);
                        let _ = app.emit("quickshare-auto-accepted", RequestPayload { id, peer, pin, files });
                    }
                    continue;
                }
                let mut pending = state.pending.lock().unwrap_or_else(|e| e.into_inner());
                // Prompts whose connection already gave up are not pending.
                pending.retain(|_, tx| !tx.is_closed());
                if pending.len() >= MAX_PENDING_PROMPTS {
                    // Refuse rather than queue: dropping `reply` makes the
                    // connection decline and tell the peer.
                    eprintln!("[quickshare] too many pending prompts; refusing {peer}");
                    continue;
                }
                offered = files.clone();
                let id = state.next_id.fetch_add(1, Ordering::Relaxed);
                pending.insert(id, reply);
                drop(pending);
                request = Some(id);
                eprintln!("[quickshare] {peer} offers {} file(s), PIN {pin}", files.len());
                let _ = app.emit("quickshare-request", RequestPayload { id, peer, pin, files });
            }
            Event::Progress { received, total } => {
                let key = tracked.get_or_insert_with(|| {
                    crate::transfer_log::start(
                        &app,
                        crate::transfer_log::NewTransfer {
                            name: share_name(&offered),
                            dir: crate::transfer_log::Dir::ToMac,
                            source: crate::transfer_log::Source::QuickShare,
                            unit: crate::transfer_log::Unit::Bytes,
                            total: total.max(0) as u64,
                            cancel_id: None,
                        },
                    )
                })
                .key();
                crate::transfer_log::progress(&app, key, received.max(0) as u64);
                let _ = app.emit(
                    "quickshare-progress",
                    serde_json::json!({ "received": received, "total": total, "id": request }),
                );
            }
            Event::Done { paths } => {
                eprintln!("[quickshare] received {} file(s)", paths.len());
                if let Some(t) = tracked.take() {
                    // One file: that file. Several: the folder they landed in.
                    let path = match paths.as_slice() {
                        [one] => Some(one.clone()),
                        [first, ..] => first.parent().map(|p| p.to_path_buf()),
                        [] => None,
                    };
                    t.finish(crate::transfer_log::Outcome::Done { path });
                }
                let _ = app.emit(
                    "quickshare-received",
                    serde_json::json!({
                        "paths": paths.iter().map(|p| p.to_string_lossy()).collect::<Vec<_>>(),
                        "id": request,
                    }),
                );
            }
            // Declined on this Mac before any bytes moved, so there's no
            // Transfers row to close.
            Event::Rejected => {
                let _ = app.emit("quickshare-rejected", serde_json::json!({ "id": request }));
            }
            Event::Failed { error } => {
                eprintln!("[quickshare] transfer failed: {error}");
                if let Some(t) = tracked.take() {
                    t.finish(crate::transfer_log::Outcome::Failed(error.clone()));
                }
                let _ = app.emit("quickshare-error", serde_json::json!({ "error": error, "id": request }));
            }
        }
    }
    // The connection closed without saying how the share ended.
    if let Some(t) = tracked {
        t.finish(crate::transfer_log::Outcome::Failed("Connection to the sender was lost".into()));
    }
}

// ── Tauri commands ───────────────────────────────────────────────────────

/// What has to happen for the listener to match what is wanted.
#[derive(Debug, PartialEq, Clone, Copy)]
enum Apply {
    Start,
    Stop,
    Nothing,
}

fn apply_action(want: bool, running: bool) -> Apply {
    match (want, running) {
        (true, false) => Apply::Start,
        (false, true) => Apply::Stop,
        _ => Apply::Nothing,
    }
}

/// Start or stop, under the apply lock.
async fn apply_with(app: &AppHandle, want: impl FnOnce() -> bool) -> Result<bool, String> {
    let state = app.state::<QuickShareState>();
    converge(
        &state.apply,
        want,
        || is_running(app),
        || async { start(app.clone()).await.map(|_port| ()) },
        || stop(app),
    )
    .await
}

/// The rule of [`apply_with`], without the listener in it. One start / stop at a
/// time: `start` awaits between its "already running?" check and storing the
/// listener, so two overlapping calls could both start. `want` is evaluated only
/// once the lock is held, so callers that mean "whatever the setting says" never
/// act on a value that went stale while they waited their turn.
async fn converge<F: std::future::Future<Output = Result<(), String>>>(
    lock: &tokio::sync::Mutex<()>,
    want: impl FnOnce() -> bool,
    running: impl FnOnce() -> bool,
    start: impl FnOnce() -> F,
    stop: impl FnOnce(),
) -> Result<bool, String> {
    let _serial = lock.lock().await;
    let want = want();
    match apply_action(want, running()) {
        Apply::Start => start().await?,
        Apply::Stop => stop(),
        // "Off" while already stopped still declines anything left waiting.
        Apply::Nothing if !want => stop(),
        Apply::Nothing => {}
    }
    Ok(want)
}

/// Bring Quick Share in line with the saved `quickShareEnabled`. Used at launch
/// and after every change of the setting.
pub async fn apply_setting(app: AppHandle) -> Result<bool, String> {
    apply_with(&app, || app.state::<crate::AppState>().config.lock().unwrap_or_else(|e| e.into_inner()).quickshare_enabled).await
}

/// The `quickshare_set_enabled` command: an explicit on / off for this session
/// (it does not change the saved setting).
pub async fn quickshare_set_enabled(app: AppHandle, on: bool) -> Result<bool, String> {
    apply_with(&app, || on).await
}

pub fn quickshare_status(app: AppHandle) -> bool {
    is_running(&app)
}

/// The user's answer to a transfer prompt.
pub fn quickshare_respond(app: AppHandle, id: u64, accept: bool) -> Result<(), String> {
    let tx = app
        .state::<QuickShareState>()
        .pending
        .lock()
        .unwrap()
        .remove(&id);
    match tx {
        Some(tx) => tx.send(accept).map_err(|_| "the sender gave up before the answer arrived".to_string()),
        // Already answered, or the sender gave up first.
        None => Err("that transfer is no longer waiting".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn only_the_paired_phones_own_address_skips_the_prompt() {
        let phone = Some(ip("192.168.1.20"));
        assert!(auto_accept_allowed(true, ip("192.168.1.20"), phone, true));
        // the setting is off
        assert!(!auto_accept_allowed(false, ip("192.168.1.20"), phone, true));
        // another device on the LAN, whatever name it advertises
        assert!(!auto_accept_allowed(true, ip("192.168.1.21"), phone, true));
        // no trusted address for the phone (not connected, USB or Bluetooth
        // only, a link without TLS, a stalled link: see `ws_server::trusted_lan_ip`)
        assert!(!auto_accept_allowed(true, ip("192.168.1.20"), None, true));
        // loopback never qualifies, even if a link claimed it
        assert!(!auto_accept_allowed(true, ip("127.0.0.1"), Some(ip("127.0.0.1")), true));
        assert!(!auto_accept_allowed(true, ip("0.0.0.0"), Some(ip("0.0.0.0")), true));
        // an IPv4-mapped IPv6 peer is the same host
        assert!(auto_accept_allowed(true, ip("::ffff:192.168.1.20"), phone, true));
        assert!(!auto_accept_allowed(true, ip("::ffff:192.168.1.21"), phone, true));
    }

    #[test]
    fn the_right_address_on_another_network_still_gets_the_prompt() {
        let phone = Some(ip("192.168.1.20"));
        // Same address, but not the network the setting was turned on in (or a
        // network that cannot be identified): the normal prompt.
        assert!(!auto_accept_allowed(true, ip("192.168.1.20"), phone, false));
        assert!(!auto_accept_allowed(true, ip("::ffff:192.168.1.20"), phone, false));
        // The network check is the last link of the chain the server evaluates.
        let armed = Some("home");
        let on = |now: Option<&str>| {
            let same = crate::net_identity::same_network(armed, now);
            auto_accept_allowed(true, ip("192.168.1.20"), phone, same)
        };
        assert!(on(Some("home")));
        assert!(!on(Some("cafe")));
        assert!(!on(None));
        // An old config: switch on, no network remembered.
        assert!(!auto_accept_allowed(true, ip("192.168.1.20"), phone, crate::net_identity::same_network(None, Some("home"))));
    }

    #[test]
    fn the_listener_follows_what_is_wanted_now() {
        assert_eq!(apply_action(true, false), Apply::Start);
        assert_eq!(apply_action(false, true), Apply::Stop);
        // Already there: a second start would be a second advert.
        assert_eq!(apply_action(true, true), Apply::Nothing);
        assert_eq!(apply_action(false, false), Apply::Nothing);
    }

    /// A listener that takes a moment to start, driven through the real
    /// [`converge`]. `on` is the state; `starts` counts how often it was started.
    #[derive(Default)]
    struct FakeListener {
        lock: tokio::sync::Mutex<()>,
        saved: std::sync::atomic::AtomicBool,
        on: std::sync::atomic::AtomicBool,
        starts: AtomicU64,
        stops: AtomicU64,
    }

    impl FakeListener {
        async fn apply(&self) -> Result<bool, String> {
            converge(
                &self.lock,
                || self.saved.load(Ordering::SeqCst),
                || self.on.load(Ordering::SeqCst),
                || async {
                    // Like binding the socket: other tasks run in here.
                    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
                    self.starts.fetch_add(1, Ordering::SeqCst);
                    self.on.store(true, Ordering::SeqCst);
                    Ok(())
                },
                || {
                    self.stops.fetch_add(1, Ordering::SeqCst);
                    self.on.store(false, Ordering::SeqCst);
                },
            )
            .await
        }
    }

    /// Two quick toggles (on, then off) spawn two apply tasks. Each used to
    /// carry the value it was spawned with, so if "off" ran first the late "on"
    /// left Quick Share running with the switch off. Reading the setting when
    /// the task's turn comes makes every order converge on the saved value.
    #[tokio::test]
    async fn quick_toggles_converge_on_the_saved_value() {
        // Switched off while the start for "on" is still under way.
        let l = FakeListener::default();
        l.saved.store(true, Ordering::SeqCst);
        let off = async {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            l.saved.store(false, Ordering::SeqCst);
            l.apply().await
        };
        let (first, second) = tokio::join!(l.apply(), off);
        assert_eq!((first, second), (Ok(true), Ok(false)));
        assert!(!l.on.load(Ordering::SeqCst), "off is what is saved");
        assert_eq!(l.starts.load(Ordering::SeqCst), 1);

        // Both toggles saved before either task runs: neither starts anything.
        let l = FakeListener::default();
        let (a, b) = tokio::join!(l.apply(), l.apply());
        assert_eq!((a, b), (Ok(false), Ok(false)));
        assert_eq!(l.starts.load(Ordering::SeqCst), 0);
        assert_eq!(l.stops.load(Ordering::SeqCst), 2, "off while stopped still clears what is waiting");
    }

    #[tokio::test]
    async fn overlapping_starts_open_one_listener() {
        let l = FakeListener::default();
        l.saved.store(true, Ordering::SeqCst);
        let (a, b, c) = tokio::join!(l.apply(), l.apply(), l.apply());
        assert_eq!((a, b, c), (Ok(true), Ok(true), Ok(true)));
        assert!(l.on.load(Ordering::SeqCst));
        assert_eq!(l.starts.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn a_failed_start_is_reported_and_leaves_the_lock_free() {
        let lock = tokio::sync::Mutex::new(());
        let r = converge(&lock, || true, || false, || async { Err("no socket".to_string()) }, || panic!("nothing to stop")).await;
        assert_eq!(r, Err("no socket".to_string()));
        assert!(lock.try_lock().is_ok());
    }

    #[test]
    fn the_user_is_told_once_per_network_that_auto_accept_does_not_apply() {
        let home = Some("home");
        assert!(!rearm_hint_due(home, home, None), "armed here: it works");
        assert!(rearm_hint_due(home, Some("new-router"), None));
        assert!(!rearm_hint_due(home, Some("new-router"), Some("new-router")), "told already");
        assert!(rearm_hint_due(home, Some("office"), Some("new-router")));
        // An old config: on, with no network remembered.
        assert!(rearm_hint_due(None, home, None));
        // Turning it on again would not work on a network that cannot be read.
        assert!(!rearm_hint_due(home, None, None));
    }

    fn offer(peer: &str) -> (Event, oneshot::Receiver<bool>) {
        let (reply, answer) = oneshot::channel();
        let files = vec![IncomingFile { name: format!("{peer}.txt"), size: 4, mime: "text/plain".into() }];
        (Event::Introduced { peer: peer.into(), pin: "1234".into(), files, reply }, answer)
    }

    /// Two connections at once, through the real event pump. Their ids used to
    /// live in one shared slot, so the second transfer's events named the first
    /// one's prompt (or the other way round).
    #[tokio::test]
    async fn each_connection_keeps_its_own_request_id() {
        let (app, events) = crate::host::testing::recording_app();
        app.manage(QuickShareState::default());
        app.manage(crate::transfer_log::TransferLog::default());

        let mut pumps = Vec::new();
        let mut link = || {
            let (tx, rx) = mpsc::unbounded_channel();
            pumps.push(tokio::spawn(forward_events(app.clone(), rx, ip("192.168.1.50"))));
            tx
        };
        let (a, b, c) = (link(), link(), link());

        // A asks, then B asks: B's is now the latest request.
        let (offer_a, answer_a) = offer("A");
        a.send(offer_a).ok().unwrap();
        let id_a = events.wait("quickshare-request", 1).await["id"].as_u64().unwrap();
        let (offer_b, answer_b) = offer("B");
        b.send(offer_b).ok().unwrap();
        let id_b = events.wait("quickshare-request", 2).await["id"].as_u64().unwrap();
        assert_ne!(id_a, id_b);

        // A is accepted and starts moving; B is still waiting for an answer.
        quickshare_respond(app.clone(), id_a, true).unwrap();
        assert!(answer_a.await.unwrap());
        a.send(Event::Progress { received: 2, total: 4 }).ok().unwrap();
        assert_eq!(events.wait("quickshare-progress", 1).await["id"], serde_json::json!(id_a));

        // B gives up: it is B's prompt that ends, and A's transfer is untouched.
        b.send(Event::Rejected).ok().unwrap();
        assert_eq!(events.wait("quickshare-rejected", 1).await["id"], serde_json::json!(id_b));
        drop(answer_b);

        // A connection that never made a request fails: it names nobody's.
        c.send(Event::Failed { error: "the handshake took too long".into() }).ok().unwrap();
        assert_eq!(events.wait("quickshare-error", 1).await["id"], serde_json::Value::Null);

        // A finishes under its own id, although B and C ended in between.
        a.send(Event::Done { paths: vec!["/tmp/A.txt".into()] }).ok().unwrap();
        assert_eq!(events.wait("quickshare-received", 1).await["id"], serde_json::json!(id_a));

        drop((a, b, c));
        for p in pumps {
            p.await.unwrap();
        }
    }

    #[test]
    fn the_advert_follows_the_address_set() {
        let a = [ip("192.168.1.5")];
        let b = [ip("10.0.0.7")];
        let both = [ip("10.0.0.7"), ip("192.168.1.5")];
        let both_rev = [ip("192.168.1.5"), ip("10.0.0.7")];
        // same set (any order) and registered: nothing to do
        assert!(!advert_needs_update(&a, &a, true));
        assert!(!advert_needs_update(&both, &both_rev, true));
        // the network changed
        assert!(advert_needs_update(&a, &b, true));
        assert!(advert_needs_update(&a, &both, true));
        // went offline: withdraw; still offline: nothing to do
        assert!(advert_needs_update(&a, &[], true));
        assert!(!advert_needs_update(&[], &[], false));
        // started offline, an interface appeared: register
        assert!(advert_needs_update(&[], &a, false));
        // a register that failed is retried on the next pass
        assert!(advert_needs_update(&a, &a, false));
    }

    #[test]
    fn connection_caps_apply_globally_and_per_address() {
        let a: IpAddr = "10.0.0.1".parse().unwrap();
        let b: IpAddr = "10.0.0.2".parse().unwrap();
        let mut t = ConnTable::default();
        for _ in 0..MAX_PER_IP {
            assert!(t.try_take(a, MAX_CONNECTIONS, MAX_PER_IP));
        }
        assert!(!t.try_take(a, MAX_CONNECTIONS, MAX_PER_IP), "one peer is capped");
        assert!(t.try_take(b, MAX_CONNECTIONS, MAX_PER_IP), "another peer still gets in");
        t.release(a);
        assert!(t.try_take(a, MAX_CONNECTIONS, MAX_PER_IP));
        let mut g = ConnTable::default();
        assert!(g.try_take(a, 1, 3));
        assert!(!g.try_take(b, 1, 3), "global cap");
        g.release(a);
        assert!(g.per_ip.is_empty() && g.total == 0);
    }
}
