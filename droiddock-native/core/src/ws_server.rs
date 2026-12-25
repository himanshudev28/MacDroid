use crate::config::now_ms;
use crate::protocol::Message;
use crate::transfer::{self, TransferRegistry};
use futures_util::{SinkExt, StreamExt};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use crate::host::{AppHandle, Emitter, Manager};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot, watch, Mutex, Semaphore};
use tokio_tungstenite::tungstenite::Message as WsMessage;

const AUTH_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(8);
/// Thumbnail replies come back as a single binary frame, but the phone has to
/// decode+downscale the source image first — wifi.js/transfer.js allow 12s.
const THUMB_TIMEOUT: Duration = Duration::from_secs(12);
/// Bounded outbox depth. This IS the file-transfer backpressure mechanism:
/// tokio-tungstenite exposes no `bufferedAmount`, so capping the outbound queue
/// at `OUTBOX_CAP × CHUNK (256 KiB) ≈ 4 MiB` reproduces `transfer.js`'s
/// `MAX_INFLIGHT` window — a full queue back-pressures `send_binary(...).await`.
const OUTBOX_CAP: usize = 16;
/// Pre-auth hardening (S8): at most `MAX_PRE_AUTH` sockets may be
/// unauthenticated at once, at most `MAX_PRE_AUTH_PER_IP` of them from one
/// address (so one LAN peer can't lock the real phone out), and an
/// unauthenticated peer may send at most `PRE_AUTH_MAX_TEXT` bytes.
const MAX_PRE_AUTH: usize = 64;
const MAX_PRE_AUTH_PER_IP: usize = 4;
const PRE_AUTH_MAX_TEXT: usize = 8 * 1024;
/// OkHttp closes the phone's socket once its send queue passes 16 MiB, so no
/// legitimate message is larger; tungstenite's default is 64 MiB. Leaves room
/// for an 8 MiB clipboard image as base64 (~10.7 MB) and a 6 MiB screenshot.
const MAX_WS_MESSAGE: usize = 16 * 1024 * 1024;

#[derive(Default)]
struct SlotTable {
    total: usize,
    by_ip: HashMap<std::net::IpAddr, usize>,
}

impl SlotTable {
    fn try_take(&mut self, ip: std::net::IpAddr, global: usize, per_ip: usize) -> bool {
        let n = self.by_ip.get(&ip).copied().unwrap_or(0);
        if self.total >= global || n >= per_ip {
            return false;
        }
        self.total += 1;
        self.by_ip.insert(ip, n + 1);
        true
    }
    fn release(&mut self, ip: std::net::IpAddr) {
        self.total = self.total.saturating_sub(1);
        match self.by_ip.get_mut(&ip) {
            Some(n) if *n > 1 => *n -= 1,
            _ => {
                self.by_ip.remove(&ip);
            }
        }
    }
}

static PRE_AUTH: std::sync::Mutex<Option<SlotTable>> = std::sync::Mutex::new(None);

/// Releases the pre-auth slot exactly once, on auth or on drop.
struct PreAuthSlot(Option<std::net::IpAddr>);
impl PreAuthSlot {
    fn take(ip: std::net::IpAddr) -> Option<Self> {
        let mut g = PRE_AUTH.lock().unwrap_or_else(|e| e.into_inner());
        g.get_or_insert_with(SlotTable::default)
            .try_take(ip, MAX_PRE_AUTH, MAX_PRE_AUTH_PER_IP)
            .then_some(Self(Some(ip)))
    }
    fn release(&mut self) {
        if let Some(ip) = self.0.take() {
            if let Some(t) = PRE_AUTH.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
                t.release(ip);
            }
        }
    }
}
impl Drop for PreAuthSlot {
    fn drop(&mut self) {
        self.release();
    }
}
/// Phase 19: caps concurrent `mac-fs-pull` transfers a paired phone can have
/// in flight at once — unlike the existing Mac-initiated fs-pull/fs-push
/// paths (one at a time, from a user action), a phone can spam this request,
/// so it needs its own bound rather than trusting the caller's restraint.
const MAX_CONCURRENT_MAC_FS_PULLS: usize = 4;

// ── BLE fallback (docs/BLE-NEARBY-DESIGN.md §9a): block 1/N ───────────────
/// Which physical link a message travelled on / is addressed to.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum LinkKind {
    Ws,
    Ble,
}

static LINK_SEQ: AtomicU64 = AtomicU64::new(1);
fn next_link_id() -> u64 {
    LINK_SEQ.fetch_add(1, Ordering::Relaxed)
}

/// The Wi-Fi (WebSocket) half of a phone: everything that used to sit directly
/// on `PhoneHandle` before there could be a second link.
struct WsLink {
    id: u64,
    /// Tier C: present only when both sides negotiated `"enc"` — see
    /// `crate::crypto`. `None` means this session runs in plaintext, which is
    /// the default and the behaviour every build before Tier C had.
    key: Option<crate::crypto::LinkKey>,
    /// Tier C, second half: present only when both sides also negotiated
    /// `"enc2"` — sealed *binary* frames. Separate from `key` because a phone
    /// build can understand sealed JSON and not sealed frames; conflating them
    /// would break that phone's transfers the moment encryption was enabled.
    frame_key: Option<crate::crypto::LinkKey>,
    outbox: mpsc::Sender<WsMessage>,
    kill: Option<oneshot::Sender<()>>,
    up_since_ms: i64,
    /// The socket runs inside TLS (so `key` / `frame_key` stay `None`).
    tls: bool,
    /// The peer was loopback: the phone reached us through `adb reverse` (the USB link).
    usb: bool,
    /// Where the authenticated socket came from. Quick Share auto-accept compares
    /// a sender's address against this (see `phone_lan_ip`).
    peer_ip: std::net::IpAddr,
}

/// A WS peer on loopback is the USB link (`adb reverse` makes the phone's connection arrive from
/// 127.0.0.1 / ::1); nothing else can reach a loopback address.
pub(crate) fn is_usb_peer(ip: std::net::IpAddr) -> bool {
    ip.is_loopback()
}

/// The Bluetooth half. Always sealed at L2 by `ble_link`, never by `key`.
struct BleLinkTx {
    id: u64,
    conn: Arc<crate::ble_policy::Conn>,
}

struct PhoneHandle {
    /// The phone's own `hello.name` — display only ("MANUFACTURER MODEL").
    name: String,
    /// A stable per-install identifier the phone generates once and persists.
    /// This, not `name`, keys the photo-sync ledger: two phones of the same
    /// model report an identical `name`, so keying on that made each of them
    /// skip the other's photos as "already synced". Absent on phone builds
    /// older than this fix, where we fall back to `name` and keep the old
    /// (imperfect but unchanged) behaviour.
    device_id: Option<String>,
    caps: Vec<String>,
    /// The phone app's version from its Wi-Fi `hello` (`appVersion`, additive).
    /// `None` for older phones, and until a Wi-Fi hello has been seen. Display
    /// and support reports only; never a gate.
    app_version: Option<String>,
    /// Last `lock-state` the phone reported (cap `lockstate`); `None` until it does.
    lock: Option<PhoneLock>,
    ws: Option<WsLink>,
    ble: Option<BleLinkTx>,
}

/// The phone's lock screen state, as it last reported it (`lock-state`).
#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PhoneLock {
    /// The keyguard is showing: the phone needs unlocking before it can be used.
    pub locked: bool,
    /// The display is on. `None` when the phone did not say.
    pub screen_on: Option<bool>,
}

/// Parse a `lock-state` message. `locked` must be a real boolean: anything else
/// is "not reported" rather than a guess.
fn parse_lock_state(raw: &Value) -> Option<PhoneLock> {
    Some(PhoneLock {
        locked: raw.get("locked")?.as_bool()?,
        screen_on: raw.get("screenOn").and_then(Value::as_bool),
    })
}

/// The connected phone's lock state, if it reported one on this session.
pub async fn phone_lock(state: &SharedState) -> Option<PhoneLock> {
    state.phone.lock().await.as_ref().and_then(|p| p.lock)
}

/// The LAN address the paired phone can be *trusted* to be at right now: the
/// peer address of its Wi-Fi socket, and only while that socket is one to rely
/// on. Quick Share auto-accept saves files from this address without asking, so
/// every doubt reads as "unknown":
///
/// - the socket must run inside pinned TLS. A plain (or older sealed) link is
///   accepted from a phone the user allowed without encryption; its address is
///   good enough to talk to, not to skip a consent prompt on;
/// - it must be the live transport (not a Wi-Fi socket parked behind Bluetooth);
/// - it must not be stalled: a socket that stopped answering may belong to a
///   phone that has left, and its address may be someone else's by now;
/// - the USB link arrives from loopback and says nothing about the LAN.
fn trusted_lan_ip(p: &PhoneHandle, ws_primary: bool, stalled: bool) -> Option<std::net::IpAddr> {
    let w = p.ws.as_ref()?;
    lan_ip_is_trusted(transport_of(p, ws_primary), w.tls, w.usb, stalled).then_some(w.peer_ip)
}

/// The rule of [`trusted_lan_ip`] on plain values. `transport` is the live
/// transport (`transport_of`): `"wifi"`, `"usb"`, `"ble"` or none.
fn lan_ip_is_trusted(transport: Option<&str>, tls: bool, usb: bool, stalled: bool) -> bool {
    transport == Some("wifi") && tls && !usb && !stalled
}

/// See [`trusted_lan_ip`]. `stalled` is the link-quality verdict
/// (`LinkQuality::is_stalled`), passed in so the rule stays testable.
pub async fn phone_lan_ip(state: &SharedState, stalled: bool) -> Option<std::net::IpAddr> {
    let ws_primary = state.ws_primary.load(Ordering::Relaxed);
    state.phone.lock().await.as_ref().and_then(|p| trusted_lan_ip(p, ws_primary, stalled))
}

/// `hello.appVersion`, if present and plausible. Anything else (absent, not a
/// string, empty, oversized, odd characters) is "not reported", so a broken
/// phone can't put arbitrary text into the UI or a support report.
fn hello_app_version(hello: &Value) -> Option<String> {
    let v = hello.get("appVersion")?.as_str()?.trim();
    let ok = !v.is_empty()
        && v.len() <= 32
        && v.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+' | '_'));
    ok.then(|| v.to_string())
}

/// The connected phone's app version, when it reported one.
pub async fn phone_app_version(state: &SharedState) -> Option<String> {
    state.phone.lock().await.as_ref().and_then(|p| p.app_version.clone())
}

/// The connected phone's display name, read synchronously.
///
/// The async accessors below can't be used from the tray's title setter (not an
/// async context), so this mirrors the last name onto a plain mutex that
/// `emit_status` keeps current.
pub fn last_phone_name(app: &AppHandle) -> Option<String> {
    app.state::<LastPhoneName>().0.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

/// Sync mirror of the connected phone's name — see `last_phone_name`.
#[derive(Default)]
pub struct LastPhoneName(pub std::sync::Mutex<Option<String>>);

/// `(ledger key, legacy name key)` — the pair `photo_sync` needs to migrate a
/// ledger written before the key changed from display name to device id.
/// `None` for the legacy half when the phone never sent a device id, since then
/// the two keys are already the same thing.
pub async fn current_phone_keys(state: &SharedState) -> Option<(String, Option<String>)> {
    let phone = state.phone.lock().await;
    let p = phone.as_ref()?;
    match &p.device_id {
        Some(id) => Some((id.clone(), Some(p.name.clone()))),
        None => Some((p.name.clone(), None)),
    }
}

/// Whether a phone is linked right now — the `if (!phone) return` guard some
/// wifi.js paths (e.g. the clipboard watcher) check before doing any work.
pub async fn is_connected(state: &SharedState) -> bool {
    state.phone.lock().await.is_some()
}

/// Which link ANY-class traffic uses right now: `"wifi"`, `"usb"` (the WS link over the cable),
/// `"ble"` or `None`.
fn transport_of(p: &PhoneHandle, ws_primary: bool) -> Option<&'static str> {
    let ws = |w: &WsLink| if w.usb { "usb" } else { "wifi" };
    match (&p.ws, &p.ble) {
        (Some(w), None) => Some(ws(w)),
        (Some(w), Some(_)) if ws_primary => Some(ws(w)),
        (_, Some(_)) => Some("ble"),
        (None, None) => None,
    }
}

/// How the live link is protected: `tls`, `aes` (older sealed Wi-Fi), `ble`
/// (always sealed at L2), `plain`, or `none` with no phone.
pub async fn link_security(state: &SharedState) -> &'static str {
    let ws_primary = state.ws_primary.load(Ordering::Relaxed);
    let phone = state.phone.lock().await;
    let Some(p) = phone.as_ref() else { return "none" };
    security_of(p, ws_primary)
}

fn security_of(p: &PhoneHandle, ws_primary: bool) -> &'static str {
    match transport_of(p, ws_primary) {
        Some("wifi" | "usb") => match &p.ws {
            Some(w) if w.tls => "tls",
            Some(w) if w.key.is_some() => "aes",
            Some(_) => "plain",
            None => "none",
        },
        Some(_) => "ble",
        None => "none",
    }
}

/// Current transport label for the UI and for `link-quality`.
pub async fn transport(state: &SharedState) -> Option<&'static str> {
    let ws_primary = state.ws_primary.load(Ordering::Relaxed);
    state.phone.lock().await.as_ref().and_then(|p| transport_of(p, ws_primary))
}

/// What the BLE policy needs to know about the links.
#[derive(Clone, Copy, Default, Debug)]
pub struct LinkSnap {
    pub ws_up: bool,
    pub ws_since_ms: i64,
    pub ble_live: bool,
}

pub async fn link_snapshot(state: &SharedState) -> LinkSnap {
    let g = state.phone.lock().await;
    match g.as_ref() {
        Some(p) => LinkSnap {
            ws_up: p.ws.is_some(),
            ws_since_ms: p.ws.as_ref().map_or(0, |w| w.up_since_ms),
            ble_live: p.ble.is_some(),
        },
        None => LinkSnap::default(),
    }
}

/// Policy output: Wi-Fi is (or is not) the primary link for ANY-class traffic.
pub async fn set_ws_primary(app: &AppHandle, state: &SharedState, on: bool) {
    if state.ws_primary.swap(on, Ordering::Relaxed) != on {
        refresh_status(app, state).await;
    }
}

/// Re-emit `wifi-status` after a transport change (deduped inside `emit_status`).
pub async fn refresh_status(app: &AppHandle, state: &SharedState) {
    let snap = {
        let ws_primary = state.ws_primary.load(Ordering::Relaxed);
        let g = state.phone.lock().await;
        g.as_ref().map(|p| (p.name.clone(), p.caps.clone(), transport_of(p, ws_primary)))
    };
    if let Some((name, caps, t)) = snap {
        emit_status(app, true, Some(name), caps, t);
    }
}

/// Fire the Wi-Fi socket's kill switch (stalled == lost in fallback mode).
pub async fn kill_ws(state: &SharedState) {
    if let Some(p) = state.phone.lock().await.as_mut() {
        if let Some(k) = p.ws.as_mut().and_then(|w| w.kill.take()) {
            let _ = k.send(());
        }
    }
}

/// Drop every link of the current phone (Wi-Fi and Bluetooth) right now. Each
/// connection's own cleanup then unregisters it. Used by "Reset pairing".
pub async fn drop_phone(state: &SharedState) {
    if let Some(p) = state.phone.lock().await.as_mut() {
        if let Some(k) = p.ws.as_mut().and_then(|w| w.kill.take()) {
            let _ = k.send(());
        }
        if let Some(b) = &p.ble {
            b.conn.kill();
        }
    }
}

/// Park until a phone is linked, waking on the link itself rather than on a
/// timer. Returns immediately when one already is.
///
/// This is the sleep half of [`is_connected`]: a loop that only has work to do
/// while a phone is around calls this instead of re-ticking into a `continue`,
/// which is the difference between an idle app that wakes the CPU twice a
/// second and one that wakes it not at all.
pub async fn await_connected(state: &SharedState) {
    let mut rx = state.connected.subscribe();
    // `borrow_and_update` marks the value seen, so `changed()` below waits for
    // a real transition instead of returning immediately on the first call.
    while !*rx.borrow_and_update() {
        if rx.changed().await.is_err() {
            // The sender lives in the same `Arc` as this receiver, so it
            // cannot outlive us — but park rather than spin if that ever
            // stops being true.
            std::future::pending::<()>().await;
        }
    }
}

/// Did the connected phone advertise `cap` in its `hello`?
///
/// Every Mac→phone feature added after the protocol froze has to ask this
/// before sending, or an older phone build gets messages it will log as
/// unknown. False when nothing is connected.
/// Why a Wi-Fi-only request could not be sent: honest about a Bluetooth-only link (§2).
pub async fn wifi_only_error(state: &SharedState) -> String {
    let ble_only = state.phone.lock().await.as_ref().is_some_and(|p| p.ws.is_none() && p.ble.is_some());
    if ble_only {
        "Needs Wi-Fi: the phone is connected over Bluetooth only".into()
    } else {
        "Phone not connected over Wi-Fi".into()
    }
}

pub async fn phone_has_cap(state: &SharedState, cap: &str) -> bool {
    state
        .phone
        .lock()
        .await
        .as_ref()
        .is_some_and(|p| p.caps.iter().any(|c| c == cap))
}

/// The link state as it stands right now.
///
/// `wifi-status` is only *emitted* on a change, so anything that mounts after
/// the phone connected — the Dashboard on its second visit, the menu-bar panel,
/// the status widget — starts at "not linked" and stays there until the link
/// next changes. They call this on mount to get the truth up front.
pub async fn status(state: &SharedState) -> WifiStatus {
    let ws_primary = state.ws_primary.load(Ordering::Relaxed);
    match state.phone.lock().await.as_ref() {
        Some(p) => WifiStatus {
            connected: true,
            phone_name: Some(p.name.clone()),
            caps: p.caps.clone(),
            transport: transport_of(p, ws_primary),
            security: Some(security_of(p, ws_primary)),
        },
        None => WifiStatus { connected: false, phone_name: None, caps: Vec::new(), transport: None, security: Some("none") },
    }
}

/// An id → waiter table. One implementation for JSON requests (`u64` →
/// family + sender) and binary thumbnails/icons (`u32` → sender).
struct Pending<K, V>(Mutex<HashMap<K, V>>);

impl<K, V> Default for Pending<K, V> {
    fn default() -> Self {
        Self(Mutex::new(HashMap::new()))
    }
}

impl<K: std::hash::Hash + Eq, V> Pending<K, V> {
    async fn add(&self, k: K, v: V) {
        self.0.lock().await.insert(k, v);
    }
    async fn take(&self, k: &K) -> Option<V> {
        self.0.lock().await.remove(k)
    }
}

pub struct ServerState {
    phone: Mutex<Option<PhoneHandle>>,
    /// reqId → (expected reply family, waiter) for JSON request/response
    /// (sms, contacts, fs-list, …). The family is carried so a reply can only
    /// resolve the request it actually belongs to — see `reply_matches`.
    pending: Pending<u64, (String, oneshot::Sender<Value>)>,
    req_seq: AtomicU64,
    /// Numeric thumb reqId → waiter, resolved by the KIND_THUMB binary frame.
    pending_thumb: Pending<u32, oneshot::Sender<Result<Vec<u8>, String>>>,
    thumb_seq: AtomicU32,
    /// transferId → in-flight file transfer, for binary chunk routing (Phase 5).
    pub transfers: TransferRegistry,
    /// Bounds concurrent `mac-fs-pull` transfers (Phase 19) — see
    /// `MAX_CONCURRENT_MAC_FS_PULLS`.
    mac_fs_pull_limit: Semaphore,
    /// reqId → waiter for the phone's `mac-fs-pull-ready` handshake, so chunks
    /// never start before the phone's receiver exists.
    mac_fs_ready: Mutex<HashMap<String, oneshot::Sender<()>>>,
    /// The caps the CURRENT link negotiated per-connection rather than from
    /// config — today just the two encryption caps. Kept so a later live caps
    /// push (see `push_caps`) can re-send them verbatim instead of trying to
    /// re-derive a negotiation that already happened.
    link_caps: Mutex<Vec<String>>,
    /// The full cap list last sent to the phone (welcome or a live update), so
    /// `push_caps` can stay silent when nothing actually changed.
    last_caps: Mutex<Vec<String>>,
    /// Mirrors `phone.is_some()` as something a task can *await* instead of
    /// poll. The background loops (clipboard, link quality, Mac media, Mac
    /// info) each used to wake on their own timer and immediately `continue`
    /// while nothing was linked — together about two timer wakeups a second,
    /// forever, on a Mac with no phone in sight. They now park on this until a
    /// phone actually arrives, so an unlinked DroidDock costs nothing.
    connected: watch::Sender<bool>,
    // BLE fallback: Wi-Fi is the primary link for ANY-class traffic (set by the policy).
    ws_primary: std::sync::atomic::AtomicBool,
    /// reqId -> link the request went out on, so a closing link fails its own
    /// requests immediately instead of after the 8 s timeout (§7).
    pending_link: Mutex<HashMap<u64, LinkKind>>,
    /// Last 512 `mid`s seen, for handover de-duplication (§7).
    seen_mids: std::sync::Mutex<MidLru>,
}

/// Bounded set of recently seen message ids.
#[derive(Default)]
pub struct MidLru {
    order: std::collections::VecDeque<String>,
    set: std::collections::HashSet<String>,
}

impl MidLru {
    /// True when `mid` was already seen (a duplicate); records it otherwise.
    pub fn seen(&mut self, mid: &str) -> bool {
        if self.set.contains(mid) {
            return true;
        }
        if self.order.len() >= 512 {
            if let Some(old) = self.order.pop_front() {
                self.set.remove(&old);
            }
        }
        self.order.push_back(mid.to_string());
        self.set.insert(mid.to_string());
        false
    }
}

impl Default for ServerState {
    fn default() -> Self {
        Self {
            phone: Mutex::default(),
            pending: Pending::default(),
            req_seq: AtomicU64::default(),
            pending_thumb: Pending::default(),
            thumb_seq: AtomicU32::default(),
            transfers: TransferRegistry::default(),
            mac_fs_pull_limit: Semaphore::new(MAX_CONCURRENT_MAC_FS_PULLS),
            mac_fs_ready: Mutex::default(),
            link_caps: Mutex::default(),
            last_caps: Mutex::default(),
            connected: watch::Sender::new(false),
            ws_primary: std::sync::atomic::AtomicBool::new(false),
            pending_link: Mutex::default(),
            seen_mids: std::sync::Mutex::default(),
        }
    }
}

pub type SharedState = Arc<ServerState>;

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct WifiStatus {
    pub connected: bool,
    pub phone_name: Option<String>,
    /// What the connected phone said it can do (`hello.caps`). The frontend
    /// uses this to hide controls an older phone build would silently ignore —
    /// a button that does nothing is worse than no button.
    #[serde(default)]
    pub caps: Vec<String>,
    /// `"wifi"` | `"usb"` | `"ble"` | null. Additive (BLE fallback, USB link).
    pub transport: Option<&'static str>,
    /// `tls` | `aes` | `ble` | `plain` | `none`. Additive.
    #[serde(default)]
    pub security: Option<&'static str>,
}

/// Fire-and-forget send of a JSON control message (clipboard, reply, dismiss,
/// action-call, media-cmd, …). Mirrors wifi.js's `push()` / `send()`: returns
/// whether the socket was open, never waits for a reply.
pub async fn push(state: &SharedState, value: Value) -> bool {
    send_json(state, value).await
}

/// Send a raw binary frame (file-transfer chunks). Returns false if no phone.
/// Awaits the bounded outbox, so a saturated socket back-pressures the caller.
pub async fn send_binary(state: &SharedState, bytes: Vec<u8>) -> bool {
    let (tx, frame_key) = {
        let g = state.phone.lock().await;
        match g.as_ref().and_then(|p| p.ws.as_ref()) {
            Some(w) => (w.outbox.clone(), w.frame_key.clone()),
            None => return false,
        }
    };
    // Sealed only when both sides negotiated `enc2`; otherwise the frame goes
    // out exactly as it always did. A seal that fails drops the frame rather
    // than falling back to plaintext — silently downgrading is the one
    // behaviour an encryption toggle must never have.
    let bytes = match frame_key {
        None => bytes,
        Some(key) => match crate::crypto::seal_frame(&key, &bytes) {
            Ok(sealed) => sealed,
            Err(_) => return false,
        },
    };
    tx.send(WsMessage::binary(bytes)).await.is_ok()
}

/// Ask the phone something and await its `reqId`-tagged reply. Mirrors
/// wifi.js's `request()`. Injects an incrementing `reqId`, resolves when the
/// phone echoes it, rejects on timeout.
pub async fn request(
    state: &SharedState,
    mut body: serde_json::Map<String, Value>,
    timeout: Duration,
) -> Result<Value, String> {
    let req_id = state.req_seq.fetch_add(1, Ordering::Relaxed) + 1;
    let family = reply_family(
        body.get("type").and_then(Value::as_str).unwrap_or_default(),
    );
    body.insert("reqId".into(), Value::from(req_id));

    let (tx, rx) = oneshot::channel();
    state.pending.add(req_id, (family, tx)).await;

    let wifi_class = {
        use crate::transport_class::{class_of, Class, Dir};
        class_of(&Value::Object(body.clone()), Dir::MacToPhone) == Class::Wifi
    };
    match send_json_on(state, Value::Object(body), None).await {
        Some(kind) => {
            state.pending_link.lock().await.insert(req_id, kind);
        }
        None => {
            state.pending.take(&req_id).await;
            return Err(if wifi_class { wifi_only_error(state).await } else { "Phone not connected".into() });
        }
    }

    let out = tokio::time::timeout(timeout, rx).await;
    state.pending_link.lock().await.remove(&req_id);
    match out {
        Ok(Ok(value)) if value.get(LINK_CLOSED_KEY).is_some() => {
            Err("Connection changed — try again".into())
        }
        Ok(Ok(value)) => Ok(value),
        _ => {
            state.pending.take(&req_id).await;
            Err("Phone did not respond".into())
        }
    }
}

/// Default-timeout convenience wrapper around [`request`].
pub async fn request_default(
    state: &SharedState,
    body: serde_json::Map<String, Value>,
) -> Result<Value, String> {
    request(state, body, REQUEST_TIMEOUT).await
}

/// Request a photo/video thumbnail. Sends `{type:"photo-thumb", reqId, id, kind}`
/// and awaits the matching KIND_THUMB binary frame (raw JPEG bytes). The `reqId`
/// here lives in its own numeric namespace (`thumb_seq`), exactly like
/// transfer.js's `thumbSeq++ & 0x7fffffff`, and is carried in the 4-byte
/// transferId slot of the binary header — see [`crate::transfer`] for the layout.
pub async fn request_thumb(state: &SharedState, id: i64, kind: &str) -> Result<Vec<u8>, String> {
    // Thumb reqIds live in a disjoint HIGH range (bit30 set, bit31 clear so it
    // stays a positive 32-bit int like transfer.js's `& 0x7fffffff`). This
    // keeps them from ever colliding with `request()`'s low-range reqIds — a
    // `photo-thumb-error` carries a thumb reqId, and without disjoint ranges
    // route_text's JSON `pending` fast-path could misroute it to a real request.
    request_binary_thumb(state, |req_id| {
        json!({ "type": "photo-thumb", "reqId": req_id, "id": id, "kind": kind })
    })
    .await
}

/// Tier B: an app icon, over the same KIND_THUMB binary frame photo thumbnails
/// use. Sharing the transport means app icons inherit the disjoint thumb-reqId
/// namespace, the timeout, and the `*-error` failure path for free.
pub async fn request_app_icon(state: &SharedState, pkg: &str) -> Result<Vec<u8>, String> {
    request_binary_thumb(state, |req_id| {
        json!({ "type": "app-icon", "reqId": req_id, "pkg": pkg })
    })
    .await
}

/// Shared core: allocate a thumb-namespace reqId, register the waiter, send the
/// caller's message, and await the binary frame that answers it.
async fn request_binary_thumb(
    state: &SharedState,
    build: impl FnOnce(u32) -> Value,
) -> Result<Vec<u8>, String> {
    let req_id = (state.thumb_seq.fetch_add(1, Ordering::Relaxed) & 0x3fff_ffff) | 0x4000_0000;
    let (tx, rx) = oneshot::channel();
    state.pending_thumb.add(req_id, tx).await;

    if !send_json(state, build(req_id)).await {
        state.pending_thumb.take(&req_id).await;
        return Err(wifi_only_error(state).await);
    }

    match tokio::time::timeout(THUMB_TIMEOUT, rx).await {
        Ok(Ok(result)) => result,
        _ => {
            state.pending_thumb.take(&req_id).await;
            Err("Thumbnail request timed out".into())
        }
    }
}

async fn send_json(state: &SharedState, value: Value) -> bool {
    send_json_on(state, value, None).await.is_some()
}

/// Sentinel a closing link sends to its own pending requests.
const LINK_CLOSED_KEY: &str = "__linkClosed";

/// Send a JSON message, choosing the link by transport class (§2, §6):
/// WIFI-class goes on the Wi-Fi socket only; ANY-class goes on the primary
/// link (or `origin`, when answering a request), falling back to the other.
/// Returns the link used.
async fn send_json_on(state: &SharedState, mut value: Value, origin: Option<LinkKind>) -> Option<LinkKind> {
    use crate::transport_class::{class_of, Class, Dir};
    // Clone the senders AND the session key out from under the lock so we never
    // hold the phone mutex across the (potentially back-pressured) await.
    let ws_primary = state.ws_primary.load(Ordering::Relaxed);
    let (ws, ble, has_ble_cap) = {
        let g = state.phone.lock().await;
        let p = g.as_ref()?;
        (
            p.ws.as_ref().map(|w| (w.outbox.clone(), w.key.clone())),
            p.ble.as_ref().map(|b| b.conn.clone()),
            p.caps.iter().any(|c| c == "ble"),
        )
    };
    let class = class_of(&value, Dir::MacToPhone);
    // `mid` (§7): only on clipboard from this side, only when the phone has `ble`.
    if has_ble_cap
        && value.get("type").and_then(Value::as_str) == Some("clipboard")
        && value.get("mid").is_none()
    {
        if let Value::Object(m) = &mut value {
            m.insert("mid".into(), Value::from(crate::ble_policy::next_mid()));
        }
    }
    let order: Vec<LinkKind> = match class {
        Class::Wifi => {
            if ws.is_none() && ble.is_some() && value.get("type").and_then(Value::as_str) == Some("clipboard") {
                crate::ble_policy::note_clipboard_too_large();
            }
            vec![LinkKind::Ws]
        }
        Class::Any => {
            let first = match origin {
                Some(o) => o,
                None if ws.is_some() && (ws_primary || ble.is_none()) => LinkKind::Ws,
                None => LinkKind::Ble,
            };
            let second = if first == LinkKind::Ws { LinkKind::Ble } else { LinkKind::Ws };
            vec![first, second]
        }
    };
    for kind in order {
        match kind {
            LinkKind::Ble => {
                if let Some(conn) = &ble {
                    if conn.send_json(&value) {
                        return Some(LinkKind::Ble);
                    }
                }
            }
            LinkKind::Ws => {
                let Some((tx, key)) = &ws else { continue };
                // Tier C: seal when this session negotiated encryption. A seal failure is
                // treated as a send failure rather than silently falling back to plaintext —
                // quietly downgrading is exactly the bug that makes optional crypto useless.
                let payload = match key {
                    None => value.clone(),
                    Some(k) => match crate::crypto::seal(k, &value) {
                        Ok(envelope) => envelope,
                        Err(e) => {
                            eprintln!("[ws] encrypt failed, dropping message: {e}");
                            return None;
                        }
                    },
                };
                if tx.send(WsMessage::text(payload.to_string())).await.is_ok() {
                    return Some(LinkKind::Ws);
                }
            }
        }
    }
    None
}

/// Link-quality probes must test the Wi-Fi socket itself, even while BLE is primary.
pub async fn push_probe(state: &SharedState, value: Value) -> bool {
    let has_ws = state.phone.lock().await.as_ref().is_some_and(|p| p.ws.is_some());
    if has_ws {
        // A probe is ping-class (ANY); route it onto Ws by sending as the origin.
        send_json_on(state, value, Some(LinkKind::Ws)).await == Some(LinkKind::Ws)
    } else {
        send_json(state, value).await
    }
}

/// Answer a phone request on the link it arrived on (§7).
async fn reply_on(state: &SharedState, value: Value, origin: LinkKind) -> bool {
    send_json_on(state, value, Some(origin)).await.is_some()
}

/// Last transport published in `wifi-status`, so a transport-only change re-emits.
static LAST_TRANSPORT: std::sync::Mutex<Option<&'static str>> = std::sync::Mutex::new(None);
/// How the Wi-Fi link is protected right now (`tls`/`aes`/`plain`), set when a
/// Wi-Fi link registers; and the value last published, so a plain->TLS swap of
/// the same phone re-emits `wifi-status` and the Mac's security row refreshes.
static WIFI_SEC: std::sync::Mutex<&'static str> = std::sync::Mutex::new("plain");
static LAST_SEC: std::sync::Mutex<&'static str> = std::sync::Mutex::new("none");

fn security_label(transport: Option<&'static str>) -> &'static str {
    match transport {
        Some("wifi" | "usb") => *WIFI_SEC.lock().unwrap_or_else(|e| e.into_inner()),
        Some(_) => "ble",
        None => "none",
    }
}

fn emit_status(
    app: &AppHandle,
    connected: bool,
    phone_name: Option<String>,
    caps: Vec<String>,
    transport: Option<&'static str>,
) {
    let state = app.state::<LastPhoneName>();
    let mut guard = state.0.lock().unwrap_or_else(|e| e.into_inner());
    let mut last_t = LAST_TRANSPORT.lock().unwrap_or_else(|e| e.into_inner());
    let security = if connected { security_label(transport) } else { "none" };
    let mut last_s = LAST_SEC.lock().unwrap_or_else(|e| e.into_inner());
    if !connected && guard.is_none() {
        return;
    }
    if connected && *guard == phone_name && *last_t == transport && *last_s == security {
        return;
    }
    *last_s = security;
    drop(last_s);
    let name_changed = *guard != phone_name;
    *guard = if connected { phone_name.clone() } else { None };
    *last_t = if connected { transport } else { None };
    drop(last_t);
    drop(guard);

    if !connected {
        // Clears the menu-bar title and re-arms the low-battery alert.
        crate::statusbar::on_disconnect(app);
        // Drop any live audio stream: the phone announces a fresh one on the
        // next session, and a stale replay would start a player for a stream
        // that no longer exists.
        crate::audio::on_disconnect(app);
        // Never leave the Mac with a stuck mouse button.
        crate::mac_remote::release_all();
        // A call the Mac can no longer follow: a volume turned down for it goes
        // back up, a player paused for it is forgotten.
        crate::call_audio::on_disconnect();
    } else if name_changed {
        crate::statusbar::refresh_title(app);
    }
    let _ = app.emit("wifi-status", WifiStatus { connected, phone_name, caps, transport, security: Some(security) });
}

/// Forward a feature message to the frontend as a Tauri event, mirroring
/// wifi.js's `onForward(channel, payload)`.
fn emit_event(app: &AppHandle, channel: &str, payload: &Value) {
    let _ = app.emit(channel, payload.clone());
}

pub async fn run(app: AppHandle, state: SharedState, port: u16) {
    // Never give up on the port. This used to return after 10 tries (5 s), which
    // left an app that could not accept a phone until it was relaunched, even
    // though the usual holder (the previous copy still quitting, an update
    // relaunch) frees the port moments later. The task is aborted by the
    // supervisor on a port change, so the loop cannot outlive its port.
    let mut tries: u32 = 0;
    let listener = loop {
        match TcpListener::bind(("0.0.0.0", port)).await {
            Ok(l) => break l,
            Err(e) => {
                tries += 1;
                if tries == BIND_FAST_TRIES {
                    // Losing the port is almost always a second copy of DroidDock still
                    // running — /Applications and a dev build, say. Staying quiet
                    // left an app that looked completely healthy but could never accept
                    // a phone, with the only clue on a stderr nobody reads.
                    eprintln!("ws_server: failed to bind 0.0.0.0:{port} after {tries} tries ({e}); still retrying");
                    LISTENING.store(false, Ordering::Relaxed);
                    emit_event(
                        &app,
                        "wifi-event",
                        &port_in_use_event(port),
                    );
                }
                tokio::time::sleep(bind_retry_delay(tries)).await;
            }
        }
    };
    if tries >= BIND_FAST_TRIES {
        // The port came free after the warning: the pairing card is valid again.
        let _ = app.emit("pairing-changed", json!({}));
    }
    eprintln!("[ws] listening on 0.0.0.0:{port}");
    LISTENING.store(true, Ordering::Relaxed);
    loop {
        match listener.accept().await {
            Ok((stream, peer)) => {
                // Nagle batches small writes for up to ~40ms waiting for more
                // to coalesce. Almost everything on this socket is small and
                // latency-shaped — a tap to inject, a keystroke, a clipboard
                // line, a ping being timed — so the one thing Nagle optimises
                // for (bulk throughput on tiny writes) is the one thing this
                // link never needs. File transfers already send 256 KiB
                // chunks, which fill segments on their own.
                let _ = stream.set_nodelay(true);
                tokio::spawn(handle_connection(app.clone(), state.clone(), stream, peer.ip()));
            }
            Err(e) => {
                // Persistent errors (EMFILE/ENFILE) return at once; without a
                // pause this loop would spin a core and flood the log.
                eprintln!("[ws] accept error: {e}");
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                continue;
            }
        }
    }
}

/// The "port in use" warning. `action` lets the host show it where the user
/// will see it (it used to be an untagged event no view read); `key` + `params`
/// make it translatable. Withdrawn by the `pairing-changed` that follows a
/// successful bind.
fn port_in_use_event(port: u16) -> Value {
    json!({
        "kind": "bad",
        "action": "port-in-use",
        "key": "Port {port} is already in use. Another copy of DroidDock is probably running: quit it, or change the port in Settings.",
        "params": { "port": port.to_string() },
        "text": format!(
            "Port {port} is already in use. Another copy of DroidDock is probably running: quit it, or change the port in Settings."
        ),
    })
}

/// Quick bind attempts (500 ms apart) before the "port in use" warning is shown.
const BIND_FAST_TRIES: u32 = 10;

/// Delay before bind attempt `tries + 1`: 500 ms for the first ten, then doubling
/// from 2 s up to 30 s, forever.
fn bind_retry_delay(tries: u32) -> Duration {
    if tries < BIND_FAST_TRIES {
        return Duration::from_millis(500);
    }
    let shift = (tries - BIND_FAST_TRIES).min(4);
    Duration::from_secs((2u64 << shift).min(30))
}

/// Bytes (upgrade request included) an unauthenticated socket may deliver to the
/// WebSocket layer. The 16 MiB message cap is for authenticated phones only.
const PRE_AUTH_READ_BUDGET: usize = 64 * 1024;

/// Shared switch between a `PreAuthGate` stream and the connection task.
struct AuthGate {
    open: std::sync::atomic::AtomicBool,
    waker: std::sync::Mutex<Option<std::task::Waker>>,
}

impl AuthGate {
    /// Lift the read budget (hello accepted) and wake a read parked on it.
    fn open(&self) {
        self.open.store(true, Ordering::Release);
        if let Some(w) = self.waker.lock().unwrap_or_else(|e| e.into_inner()).take() {
            w.wake();
        }
    }
}

/// Read-budget wrapper: before the gate opens, reads stop (the socket is simply
/// not polled, so TCP backpressure applies) once `budget` bytes were delivered.
/// A parked read is resumed by `open()`, or ends with the auth deadline. Nothing
/// is dropped or errored, so a phone that pipelines a big message right behind
/// its hello is unaffected.
struct PreAuthGate<S> {
    inner: S,
    gate: Arc<AuthGate>,
    left: usize,
}

impl<S> PreAuthGate<S> {
    fn wrap(inner: S, budget: usize) -> (Self, Arc<AuthGate>) {
        let gate = Arc::new(AuthGate {
            open: std::sync::atomic::AtomicBool::new(false),
            waker: std::sync::Mutex::new(None),
        });
        (Self { inner, gate: gate.clone(), left: budget }, gate)
    }
}

impl<S: tokio::io::AsyncRead + Unpin> tokio::io::AsyncRead for PreAuthGate<S> {
    fn poll_read(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let this = self.get_mut();
        if this.gate.open.load(Ordering::Acquire) {
            return std::pin::Pin::new(&mut this.inner).poll_read(cx, buf);
        }
        if this.left == 0 {
            *this.gate.waker.lock().unwrap_or_else(|e| e.into_inner()) = Some(cx.waker().clone());
            // open() may have run between the check and the waker store.
            if this.gate.open.load(Ordering::Acquire) {
                cx.waker().wake_by_ref();
            }
            return std::task::Poll::Pending;
        }
        let cap = buf.remaining().min(this.left);
        let mut limited = buf.take(cap);
        let r = std::pin::Pin::new(&mut this.inner).poll_read(cx, &mut limited);
        let n = limited.filled().len();
        if let std::task::Poll::Ready(Ok(())) = r {
            // `take` shares the same memory: mark those bytes filled on `buf`.
            unsafe { buf.assume_init(n) };
            buf.advance(n);
            this.left -= n;
        }
        r
    }
}

impl<S: tokio::io::AsyncWrite + Unpin> tokio::io::AsyncWrite for PreAuthGate<S> {
    fn poll_write(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        b: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        std::pin::Pin::new(&mut self.get_mut().inner).poll_write(cx, b)
    }
    fn poll_flush(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }
    fn poll_shutdown(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}

/// English template of the blocked-plain-link event; Swift localizes it via `tr(key, params)`.
const BLOCKED_KEY: &str = "Blocked an unencrypted connection from {name}, which normally connects securely. Update DroidDock on the phone.";
/// Same, for a hello with no `deviceId` (an old phone, or something pretending to be one).
const BLOCKED_NO_ID_KEY: &str = "Blocked an unencrypted connection from {name}. If this is your phone, use Reset pairing in Settings and pair it again.";

async fn handle_connection(app: AppHandle, state: SharedState, stream: TcpStream, peer_ip: std::net::IpAddr) {
    // One port, two protocols: a ClientHello (0x16) gets the TLS handshake first,
    // anything else is the plain WebSocket upgrade as before. A bare TCP probe
    // returns None here without a log line.
    let Some(mut pre_auth) = PreAuthSlot::take(peer_ip) else {
        eprintln!("[ws] too many unauthenticated connections; dropping one");
        return;
    };
    let Some(stream) = crate::tls::accept(&app, stream).await else { return };
    let secure = stream.is_tls();
    // Until `hello` is accepted the socket delivers at most PRE_AUTH_READ_BUDGET
    // bytes, so a stranger cannot make tungstenite buffer a 16 MiB message.
    let (stream, auth_gate) = PreAuthGate::wrap(stream, PRE_AUTH_READ_BUDGET);
    // A peer that sends one byte ("G") or goes silent after the TLS handshake
    // must not hold this task and its fd forever.
    let upgraded = tokio::time::timeout(
        Duration::from_secs(10),
        tokio_tungstenite::accept_async_with_config(
            stream,
            Some(
                tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
                    .max_message_size(Some(MAX_WS_MESSAGE))
                    .max_frame_size(Some(MAX_WS_MESSAGE)),
            ),
        ),
    )
        .await
        .unwrap_or_else(|_| {
            Err(tokio_tungstenite::tungstenite::Error::Io(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "WebSocket upgrade timed out",
            )))
        });
    let ws_stream = match upgraded {
        Ok(s) => s,
        Err(e) => {
            // Was a silent `else { return }`. A failed upgrade is the one error
            // that makes the whole app look dead — the TCP connect succeeds, the
            // phone waits for a welcome that never comes, and nothing is logged.
            eprintln!("[ws] WebSocket upgrade failed: {e}");
            return;
        }
    };
    let (mut write, mut read) = ws_stream.split();
    let (outbox_tx, mut outbox_rx) = mpsc::channel::<WsMessage>(OUTBOX_CAP);
    let (kill_tx, mut kill_rx) = oneshot::channel::<()>();
    let mut kill_tx = Some(kill_tx);

    // Funnel every outbound send (welcome, pushes, replies, binary chunks)
    // through one writer task so nothing races on the socket's write half.
    let mut writer = tokio::spawn(async move {
        while let Some(msg) = outbox_rx.recv().await {
            // A close frame is always the last thing on this socket: stop after
            // it is flushed so a caller can await this task to know it went out.
            let is_close = msg.is_close();
            if write.send(msg).await.is_err() || is_close {
                break;
            }
        }
    });

    let mut authed = false;
    let mut my_link_id: Option<u64> = None;
    // The session's binary-frame key, kept here rather than read back out of
    // `state.phone` on every frame. It is decided once at `hello` and never
    // changes for the life of this socket, so the per-frame async lock it used
    // to take — contending with every concurrent `push` at 60 frames a second —
    // bought nothing.
    let mut session_frame_key: Option<crate::crypto::LinkKey> = None;
    let auth_deadline = tokio::time::sleep(AUTH_TIMEOUT);
    tokio::pin!(auth_deadline);

    loop {
        tokio::select! {
            _ = &mut kill_rx => break,
            () = &mut auth_deadline, if !authed => break,
            incoming = read.next() => {
                let Some(Ok(ws_msg)) = incoming else { break };
                // Any frame (text, binary, WS ping/pong) shows the phone side is
                // alive; `link_quality` uses it to tell a busy link from a dead one.
                crate::link_quality::note_inbound();

                // Binary frames: only meaningful post-auth (mirror + transfer).
                if ws_msg.is_binary() {
                    if authed {
                        // `into_data()` hands over tungstenite's buffer without
                        // copying; the `to_vec()` below is the one copy, and on
                        // the plaintext video path even that is skipped.
                        let data = ws_msg.into_data();
                        // Mirror (kind 3) and audio (kind 4) are the only
                        // frames that arrive at the frame rate, and on an
                        // unencrypted session they need no unsealing at all —
                        // so they go straight out of the socket buffer, with
                        // neither the whole-frame memcpy nor the `state.phone`
                        // lock the general path takes. At 60fps × ~100 KB that
                        // copy alone was several MB/s of pure memory traffic.
                        if session_frame_key.is_none() {
                            match data.first() {
                                Some(&3) => {
                                    crate::mirror::on_frame(&app, &data);
                                    continue;
                                }
                                Some(&4) => {
                                    crate::audio::on_frame(&app, &data);
                                    continue;
                                }
                                _ => {}
                            }
                        }
                        if let Some(frame) =
                            unseal_binary(session_frame_key.as_ref(), data.to_vec())
                        {
                            route_binary(&app, &state, frame).await;
                        }
                    }
                    continue;
                }
                if !ws_msg.is_text() {
                    continue;
                }
                let Ok(text) = ws_msg.into_text() else { continue };
                if !authed && text.len() > PRE_AUTH_MAX_TEXT {
                    eprintln!("[ws] HANDSHAKE REJECT: oversized pre-auth message");
                    break;
                }
                let Ok(raw): Result<Value, _> = serde_json::from_str(&text) else { continue };

                if !authed {
                    let parsed = serde_json::from_value::<Message>(raw.clone());
                    let Ok(Message::Hello { token, name: hello_name, caps, device_id }) = parsed
                    else {
                        eprintln!("[ws] HANDSHAKE REJECT: first message was not a valid hello: {raw}");
                        tokio::time::sleep(Duration::from_millis(1000)).await;
                        break; // not a valid hello — close, matching wifi.js
                    };
                    if !crate::crypto::ct_eq(token.as_bytes(), live_config(&app).token.as_bytes()) {
                        eprintln!("[ws] HANDSHAKE REJECT: token mismatch from {hello_name:?}");
                        tokio::time::sleep(Duration::from_millis(1000)).await;
                        break;
                    }
                    // Downgrade guard: a phone that has already done TLS must not
                    // fall back to a plain link (someone stripping the handshake).
                    if !secure && crate::tls::plain_blocked(&app, device_id.as_deref()) {
                        eprintln!("[ws] HANDSHAKE REJECT: plain hello from TLS-capable {hello_name:?}");
                        let has_cap = caps.iter().any(|c| c == crate::tls::CAP);
                        let identity = crate::tls::identity(&app);
                        let close = WsMessage::Close(Some(tokio_tungstenite::tungstenite::protocol::CloseFrame {
                            code: tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode::from(4003u16),
                            reason: "tls-required".into(),
                        }));
                        match (crate::tls::hello_decision(true, true, has_cap, identity.is_some()), identity) {
                            (crate::tls::HelloAction::PinAndClose4003, Some(id)) => {
                                // Re-pair path: hand the phone the pin (no AES session
                                // exists yet, so it goes out unsealed), then close with
                                // 4003. No welcome, no registration. The writer task
                                // drains the outbox in order and stops after the close
                                // frame, so awaiting it means the pin was flushed first.
                                let pin = crate::tls::pin_message(&token, &id.fp);
                                let _ = outbox_tx.send(WsMessage::text(pin.to_string())).await;
                            }
                            _ => {
                                // Old phone (no `tls` cap) on the block list: offer the
                                // user a one-click "Allow", at most once per device per
                                // 10 minutes. Anything else gets the plain notice.
                                let offer = if has_cap { None } else { device_id.as_deref() };
                                let payload = match offer {
                                    Some(id) if crate::tls::prompt_due(id) => Some(json!({
                                        "kind": "bad",
                                        "key": BLOCKED_KEY,
                                        "params": { "name": hello_name },
                                        "text": BLOCKED_KEY.replace("{name}", &hello_name),
                                        "deviceId": id,
                                        "action": "allow-plain",
                                    })),
                                    Some(_) => None,
                                    None => {
                                        let key = if device_id.is_none() { BLOCKED_NO_ID_KEY } else { BLOCKED_KEY };
                                        Some(json!({
                                            "kind": "bad",
                                            "key": key,
                                            "params": { "name": hello_name },
                                            "text": key.replace("{name}", &hello_name),
                                        }))
                                    }
                                };
                                if let Some(p) = payload {
                                    emit_event(&app, "wifi-event", &p);
                                }
                            }
                        }
                        // The writer drains the outbox in order and stops after the close
                        // frame, so awaiting it means anything queued above went out first.
                        finish_blocked(&outbox_tx, &mut writer, &mut read, close).await;
                        break;
                    }
                    eprintln!("[ws] HANDSHAKE OK: {hello_name:?} caps={caps:?} deviceId={device_id:?} tls={secure}");
                    authed = true;
                    auth_gate.open();
                    pre_auth.release();
                    let phone_tls = caps.iter().any(|c| c == crate::tls::CAP);

                    // Tier C: encryption engages only when the phone asked for
                    // it AND the user enabled it here. Either side silent →
                    // plaintext, exactly as before, so turning this on can
                    // never strand an older phone build.
                    let cfg = live_config(&app);
                    let want_enc =
                        !secure && cfg.encrypt_link && caps.iter().any(|c| c == crate::crypto::CAP);
                    let session_key =
                        want_enc.then(|| crate::crypto::derive(&cfg.token));
                    // Frames need the phone to advertise `enc2` as well. Same
                    // master switch, so a user who turned encryption off gets
                    // plaintext frames too.
                    let want_enc_frames = !secure
                        && cfg.encrypt_link
                        && caps.iter().any(|c| c == crate::crypto::CAP_FRAMES);
                    let frame_key =
                        want_enc_frames.then(|| crate::crypto::derive(&cfg.token));
                    session_frame_key = frame_key.clone();

                    // The caps the handshake itself decided, as opposed to
                    // the ones settings decide (`feature_caps`). Stashed on the
                    // state so a later live caps push can re-send them verbatim
                    // rather than re-deriving a negotiation that already
                    // happened.
                    let mut enc_caps: Vec<String> = Vec::new();
                    if want_enc {
                        enc_caps.push(crate::crypto::CAP.to_string());
                    }
                    if want_enc_frames {
                        enc_caps.push(crate::crypto::CAP_FRAMES.to_string());
                    }
                    if phone_tls {
                        enc_caps.push(crate::tls::CAP.to_string());
                    }
                    let link = WsLink {
                        id: next_link_id(),
                        key: session_key,
                        frame_key,
                        outbox: outbox_tx.clone(),
                        kill: Some(kill_tx.take().expect("hello only authenticates once per connection")),
                        up_since_ms: now_ms(),
                        tls: secure,
                        usb: is_usb_peer(peer_ip),
                        peer_ip,
                    };
                    my_link_id = Some(link.id);
                    let Some(reg) = register_link(
                        &app,
                        &state,
                        hello_name.clone(),
                        device_id.clone(),
                        caps,
                        NewLink::Ws(link, enc_caps),
                        Some(&token),
                    )
                    .await
                    else {
                        eprintln!("[ws] HANDSHAKE REJECT: token changed during the handshake");
                        break;
                    };
                    if let Some(p) = state.phone.lock().await.as_mut() {
                        p.app_version = hello_app_version(&raw);
                    }
                    // Deliberately sent unsealed: it is the message that tells
                    // the phone encryption is on, so it cannot itself be
                    // encrypted. Everything after it is sealed.
                    let welcome =
                        json!({ "type": "welcome", "name": mac_name(&app), "caps": reg.welcome_caps });
                    if outbox_tx.send(WsMessage::text(welcome.to_string())).await.is_err() {
                        break;
                    }
                    finish_register(&app, &state, &reg, LinkKind::Ws).await;
                    if secure {
                        crate::tls::note_tls_device(&app, device_id.as_deref());
                    } else if phone_tls {
                        // Plain Wi-Fi only (never BLE): hand an existing pairing its
                        // pin, authenticated with the token. Sealed by `reply_on` if
                        // the older AES layer is on.
                        if let Some(id) = crate::tls::identity(&app) {
                            let pin = crate::tls::pin_message(&live_config(&app).token, &id.fp);
                            reply_on(&state, pin, LinkKind::Ws).await;
                        }
                    }
                    continue;
                }

                route_text(&app, &state, raw, LinkKind::Ws).await;
            }
        }
    }

    writer.abort();
    if let Some(id) = my_link_id {
        unregister_link(&app, &state, LinkKind::Ws, id).await;
    }
}

// ── BLE fallback: link registration (§9a.1) ─────────────────────────────

enum NewLink {
    /// The socket plus the encryption caps this handshake negotiated.
    Ws(WsLink, Vec<String>),
    Ble(BleLinkTx),
}

/// What `register_link` decided; carried to `finish_register`.
pub(crate) struct Registered {
    /// No other link of this phone existed: run the fresh-session side effects.
    pub fresh: bool,
    pub welcome_caps: Vec<String>,
    name: String,
    device_id: Option<String>,
    caps: Vec<String>,
}

/// Attach a link to the phone, or replace the phone entirely when a different
/// device says hello (today's single-phone rule). Same `deviceId` (or name,
/// when absent) → attach or replace the link of that kind.
async fn register_link(
    app: &AppHandle,
    state: &SharedState,
    name: String,
    device_id: Option<String>,
    caps: Vec<String>,
    link: NewLink,
    // The token the hello presented; re-checked under the phone lock so a
    // "Reset pairing" that lands mid-handshake can't register an old-token phone.
    token: Option<&str>,
) -> Option<Registered> {
    let enc_caps = if let NewLink::Ws(_, e) = &link { Some(e.clone()) } else { None };
    let mut fresh = true;
    let mut evicted: Option<PhoneHandle> = None;
    let mut old_kills: Vec<oneshot::Sender<()>> = Vec::new();
    let mut old_ble: Option<Arc<crate::ble_policy::Conn>> = None;
    {
        // take+insert under ONE lock acquisition so two near-simultaneous
        // hellos can't both see "no previous" and leave a ghost connection
        // whose kill switch is never fired.
        let mut phone = state.phone.lock().await;
        if let Some(t) = token {
            if !crate::crypto::ct_eq(t.as_bytes(), live_config(app).token.as_bytes()) {
                return None;
            }
        }
        let same = phone.as_ref().is_some_and(|p| match (&p.device_id, &device_id) {
            (Some(a), Some(b)) => a == b,
            (None, None) => p.name == name,
            _ => false,
        });
        if same {
            let p = phone.as_mut().unwrap();
            // Replacing a live Wi-Fi link: fail the OLD link's requests and
            // transfers now, before the new link exists, so the sweep can't hit
            // requests the new socket makes. (Its own cleanup is skipped: its
            // link id is no longer the registered one.)
            if matches!(link, NewLink::Ws(..)) && p.ws.is_some() {
                state.transfers.abort_all().await;
                fail_link_requests(state, LinkKind::Ws).await;
                crate::audio::on_disconnect(app);
                crate::mac_remote::release_all();
                state.last_caps.lock().await.clear();
                state.link_caps.lock().await.clear();
            }
            p.caps = caps.clone();
            p.name = name.clone();
            match link {
                NewLink::Ws(l, _) => {
                    fresh = p.ble.is_none();
                    if let Some(mut old) = p.ws.replace(l) {
                        old_kills.extend(old.kill.take());
                    }
                }
                NewLink::Ble(b) => {
                    fresh = p.ws.is_none();
                    old_ble = p.ble.replace(b).map(|o| o.conn);
                }
            }
        } else {
            // Another phone takes over: everything still waiting on the old one
            // fails now, before the new link exists, for the reason above. (Its
            // own cleanup is skipped too.) Otherwise a pull waiting for chunks
            // from the dead socket would hang until the app restarts.
            if phone.is_some() {
                state.transfers.abort_all().await;
                fail_link_requests(state, LinkKind::Ws).await;
                fail_link_requests(state, LinkKind::Ble).await;
                state.last_caps.lock().await.clear();
                state.link_caps.lock().await.clear();
                state.ws_primary.store(false, Ordering::Relaxed);
            }
            let mut h = PhoneHandle { name: name.clone(), device_id: device_id.clone(), caps: caps.clone(), app_version: None, lock: None, ws: None, ble: None };
            match link {
                NewLink::Ws(l, _) => h.ws = Some(l),
                NewLink::Ble(b) => h.ble = Some(b),
            }
            evicted = phone.replace(h);
        }
    }
    if let Some(mut prev) = evicted {
        if let Some(k) = prev.ws.as_mut().and_then(|w| w.kill.take()) {
            let _ = k.send(());
        }
        if let Some(b) = prev.ble {
            b.conn.kill();
        }
        // To everything else this is one phone leaving and another arriving:
        // say so before the new one is announced. Going straight from one
        // "connected" to the next left the old phone's call history, call and
        // media on screen under the new phone's name, and its call still
        // quieting the Mac.
        state.connected.send_replace(false);
        emit_status(app, false, None, Vec::new(), None);
    }
    for k in old_kills {
        let _ = k.send(());
    }
    if let Some(c) = old_ble {
        c.kill();
    }
    let mut welcome_caps = feature_caps(app);
    if let Some(enc) = enc_caps {
        welcome_caps.extend(enc.iter().cloned());
        *state.link_caps.lock().await = enc;
    }
    *state.last_caps.lock().await = welcome_caps.clone();
    Some(Registered { fresh, welcome_caps, name, device_id, caps })
}

/// Everything that follows a successful hello/welcome. The fresh-session side
/// effects run only when no other link was already carrying the phone (§7:
/// a handover is not a new session); the Wi-Fi-only ones run whenever Wi-Fi appears.
async fn finish_register(app: &AppHandle, state: &SharedState, reg: &Registered, kind: LinkKind) {
    if kind == LinkKind::Ws {
        // A probe left outstanding by the previous socket must not make the
        // new one start out "stalled".
        app.state::<crate::link_quality::LinkQuality>().reset_for_new_link();
    }
    let transport = transport(state).await;
    if kind == LinkKind::Ws {
        let sec = state.phone.lock().await.as_ref().and_then(|p| p.ws.as_ref()).map_or("plain", |w| {
            if w.tls {
                "tls"
            } else if w.key.is_some() {
                "aes"
            } else {
                "plain"
            }
        });
        *WIFI_SEC.lock().unwrap_or_else(|e| e.into_inner()) = sec;
    }
    if reg.fresh {
        // Wakes every loop parked in `await_connected`, so the first
        // clipboard poll / link ping / media push happens now. (`send_replace`:
        // plain `send` drops the value when nobody happens to be parked, and a
        // loop about to park would then sleep through this session.)
        state.connected.send_replace(true);
        emit_status(app, true, Some(reg.name.clone()), reg.caps.clone(), transport);
        // Phone reconnected after a pause → clear the pause and resume ADB
        // reconnect scanning, matching wifi.js's `statusCb`.
        app.state::<crate::adb::AdbState>().paused.store(false, std::sync::atomic::Ordering::Relaxed);
        // A fresh link is the moment to retry adb right away, and to forget
        // any reconnect back-off built up while away.
        crate::pacing::poke_reconnect();
        crate::pacing::poke_settings();
        // The phone's Home screen should show the Mac's status and what it's
        // playing the moment it links. Both are cheap no-ops when the phone
        // didn't advertise the matching cap.
        let app2 = app.clone();
        let state2 = state.clone();
        tokio::spawn(async move {
            crate::mac_info::push_now(&app2, &state2).await;
            crate::mac_media::push_now(&app2, &state2).await;
        });
    } else {
        emit_status(app, true, Some(reg.name.clone()), reg.caps.clone(), transport);
    }
    if kind == LinkKind::Ws {
        // Phase 17: a (re)connect is the retry signal for any edit that failed
        // its writeback while the phone was away.
        if let Some(cache) = app.state::<Option<crate::edit_cache::EditCache>>().inner().clone() {
            tokio::spawn(crate::edit_cache::retry_pending(app.clone(), state.clone(), cache));
        }
        // Phase 18: a (re)connect is also the "went offline, took photos, came
        // back" backfill signal — caps-gated so an un-updated phone is left alone.
        if reg.caps.iter().any(|c| c == "photosync") {
            let cfg = live_config(app);
            if cfg.photo_sync_enabled {
                if let Some(photo) = app.state::<Option<crate::photo_sync::PhotoSync>>().inner().clone() {
                    let (device_key, legacy) = match &reg.device_id {
                        Some(id) => (id.clone(), Some(reg.name.clone())),
                        None => (reg.name.clone(), None),
                    };
                    tokio::spawn(crate::photo_sync::check(
                        app.clone(),
                        state.clone(),
                        photo,
                        cfg,
                        device_key,
                        legacy,
                    ));
                }
            }
        }
    }
    crate::ble_policy::after_register(app, state).await;
}

/// Fail every request that was in flight on a dead link of `kind` (and, for
/// Wi-Fi, the pending thumbnail waiters) instead of letting them time out.
async fn fail_link_requests(state: &SharedState, kind: LinkKind) {
    {
        let mut links = state.pending_link.lock().await;
        let dead: Vec<u64> = links.iter().filter(|(_, k)| **k == kind).map(|(r, _)| *r).collect();
        let mut pending = state.pending.0.lock().await;
        for r in dead {
            links.remove(&r);
            if let Some((_, tx)) = pending.remove(&r) {
                let _ = tx.send(json!({ LINK_CLOSED_KEY: true }));
            }
        }
    }
    if kind == LinkKind::Ws {
        let mut thumbs = state.pending_thumb.0.lock().await;
        for (_, tx) in thumbs.drain() {
            let _ = tx.send(Err("Connection changed — try again".into()));
        }
    }
}

/// Remove one link. The phone is only "disconnected" when the last link goes;
/// losing Wi-Fi while Bluetooth is up still aborts the Wi-Fi-only machinery.
async fn unregister_link(app: &AppHandle, state: &SharedState, kind: LinkKind, id: u64) {
    let (last, remaining_snapshot) = {
        let mut phone = state.phone.lock().await;
        let Some(p) = phone.as_mut() else { return };
        let mine = match kind {
            LinkKind::Ws => p.ws.as_ref().is_some_and(|w| w.id == id),
            LinkKind::Ble => p.ble.as_ref().is_some_and(|b| b.id == id),
        };
        if !mine {
            return;
        }
        match kind {
            LinkKind::Ws => p.ws = None,
            LinkKind::Ble => p.ble = None,
        }
        if p.ws.is_none() && p.ble.is_none() {
            *phone = None;
            (true, None)
        } else {
            let ws_primary = state.ws_primary.load(Ordering::Relaxed);
            let p = phone.as_ref().unwrap();
            (false, Some((p.name.clone(), p.caps.clone(), transport_of(p, ws_primary))))
        }
    };
    // Requests that went out on the dead link fail now, not after 8 s.
    fail_link_requests(state, kind).await;
    if last {
        // Sends the background loops back to sleep. Set before `abort_all` so
        // nothing starts fresh per-tick work on the way down.
        state.connected.send_replace(false);
        state.ws_primary.store(false, Ordering::Relaxed);
        state.last_caps.lock().await.clear();
        state.link_caps.lock().await.clear();
        // Fail any in-flight file transfers so their commands don't hang.
        state.transfers.abort_all().await;
        emit_status(app, false, None, Vec::new(), None);
    } else if let Some((name, caps, t)) = remaining_snapshot {
        if kind == LinkKind::Ws {
            // Today's Wi-Fi-loss effects, minus the disconnect UI (§7).
            state.transfers.abort_all().await;
            crate::audio::on_disconnect(app);
            crate::mac_remote::release_all();
        }
        emit_status(app, true, Some(name), caps, t);
    }
    crate::ble_policy::poke();
}

/// BLE side of `register_link`, called by `ble_policy` once the encrypted
/// `hello` checks out. Returns the new link id.
pub(crate) async fn ble_attach(
    app: &AppHandle,
    state: &SharedState,
    name: String,
    device_id: Option<String>,
    caps: Vec<String>,
    conn: Arc<crate::ble_policy::Conn>,
) -> (u64, Registered) {
    let id = next_link_id();
    let reg = register_link(
        app,
        state,
        name,
        device_id,
        caps,
        NewLink::Ble(BleLinkTx { id, conn }),
        None,
    )
    .await
    .expect("no token check on BLE");
    (id, reg)
}

pub(crate) async fn ble_attached(app: &AppHandle, state: &SharedState, reg: &Registered) {
    finish_register(app, state, reg, LinkKind::Ble).await;
}

pub(crate) async fn ble_detach(app: &AppHandle, state: &SharedState, id: u64) {
    unregister_link(app, state, LinkKind::Ble, id).await;
}

/// Route an authenticated, decrypted message that arrived over BLE.
pub(crate) async fn route_from_ble(app: &AppHandle, state: &SharedState, raw: Value) {
    use crate::transport_class::{class_of, Class, Dir};
    // A WIFI-class message has no business arriving on BLE.
    if class_of(&raw, Dir::PhoneToMac) == Class::Wifi {
        eprintln!("[ble] dropping Wi-Fi-only message over BLE: {:?}", raw.get("type"));
        return;
    }
    route_text(app, state, raw, LinkKind::Ble).await;
}

/// Dispatch one authenticated JSON message. Mirrors wifi.js's post-auth
/// `ws.on('message')` switch: first the reqId reply table, then per-type
/// handling / forwarding to the frontend.
async fn route_text(app: &AppHandle, state: &SharedState, raw: Value, origin: LinkKind) {
    // Tier C: unwrap first, so every downstream branch keeps seeing plaintext
    // and no feature had to learn about encryption. An envelope that fails to
    // open is dropped rather than routed — a bad tag means tampering or a key
    // mismatch, and neither is something to act on.
    let raw = if raw.get("type").and_then(Value::as_str) == Some("enc") {
        let key = state.phone.lock().await.as_ref().and_then(|p| p.ws.as_ref().and_then(|w| w.key.clone()));
        match key {
            Some(k) => match crate::crypto::open(&k, &raw) {
                Ok(inner) => inner,
                Err(e) => {
                    eprintln!("[ws] dropping undecryptable message: {e}");
                    return;
                }
            },
            None => {
                eprintln!("[ws] dropping encrypted message on a plaintext session");
                return;
            }
        }
    } else {
        raw
    };

    // BLE fallback §7: a message the phone resent on the other link after a
    // handover carries the same `mid`; drop the repeat before it is routed.
    if let Some(mid) = raw.get("mid").and_then(Value::as_str) {
        if state.seen_mids.lock().unwrap_or_else(|e| e.into_inner()).seen(mid) {
            return;
        }
    }

    // 1. request/response replies (wifi.js: msg.reqId && pending.has(...)).
    //    NOTE: TransferManager.kt reads reqId via `optString` and echoes it back
    //    as a STRING (e.g. "5"), whereas ConnectionManager.respond() echoes it
    //    numeric. So fs-pull-begin / fs-push replies arrive with a string reqId
    //    and must be parsed back — otherwise transfers never match their
    //    pending request. (Phone-initiated `phone-push` uses a non-numeric
    //    reqId like "pp1"; that fails the parse and correctly falls through to
    //    type routing → transfer::on_control.)
    if let Some(req_id) = raw.get("reqId").and_then(reqid_key) {
        let ty = raw.get("type").and_then(Value::as_str).unwrap_or("");
        let mut pending = state.pending.0.lock().await;
        // Only resolve when the reply belongs to the request family that
        // allocated this reqId. Without that check, a phone could craft a
        // message with a small numeric reqId and have it delivered as the
        // answer to an unrelated in-flight request (contacts, sms, fs-list…),
        // which the whole feature layer above would then trust.
        let matches = pending
            .get(&req_id)
            .is_some_and(|(family, _)| reply_matches(family, ty));
        if matches {
            if let Some((_, tx)) = pending.remove(&req_id) {
                drop(pending);
                let _ = tx.send(raw);
                return;
            }
        }
        drop(pending);
    }

    let msg_type = raw.get("type").and_then(Value::as_str).unwrap_or("");
    match msg_type {
        // Clipboard: write to the Mac pasteboard through the echo-loop guard.
        "clipboard" => crate::clipboard::on_incoming(app, &raw),

        // Notifications: native banner (+ dedupe) and in-app panel list.
        "notification" => {
            // "Off everywhere" for this app: drop it before the banner, the
            // menu-bar badge and the in-app list ever see it.
            if let Some(pkg) = raw.get("pkg").and_then(Value::as_str) {
                if live_config(app).notif_tier(pkg) == "hidden" {
                    return;
                }
            }
            // wifi.js: onForward('notification', { ...msg, time: msg.when || Date.now() }).
            let mut m = raw.clone();
            if m.get("time").is_none() {
                let when = m
                    .get("when")
                    .and_then(Value::as_i64)
                    .unwrap_or_else(now_ms);
                if let Value::Object(map) = &mut m {
                    map.insert("time".into(), Value::from(when));
                }
            }
            crate::notifications::on_notification(app, &m);
            // Backfill is a replay of what's already on the phone, not new
            // arrivals — counting it would badge the menu bar on every connect.
            // A ride/download/timer ticking is shown live in the panel, not as a new unread item.
            if m.get("backfill").and_then(Value::as_bool) != Some(true)
                && !crate::notifications::is_live_update(&m)
            {
                crate::statusbar::on_notification(app);
            }
            emit_event(app, "notification", &m);
        }
        "notification-removed" => {
            let key = raw.get("key").cloned().unwrap_or(Value::Null);
            crate::notifications::on_removed(app, key.as_str());
            emit_event(app, "notification-removed", &json!({ "key": key }));
        }
        // The phone got a tap/swipe/nav press it cannot perform. Mirror video
        // keeps flowing in that state, so without this the Mac looks like it
        // simply isn't sending — the phone throttles these to one per 5s.
        //
        // Two causes, opposite fixes, so `reason` picks the wording: the
        // accessibility service is off (system Settings) or screen control is
        // switched off while the service still runs for auto-clipboard
        // (DroidDock's own Settings). Absent `reason` means an older phone
        // build — fall back to naming both places rather than guessing.
        "control-unavailable" => {
            let text = match raw.get("reason").and_then(Value::as_str) {
                Some("disabled") => "Phone screen control is switched off — turn it back on in DroidDock on your phone (Settings › Permissions › Mac screen control)",
                Some("service") => "Phone screen control needs Accessibility — enable DroidDock in your phone's Settings › Accessibility",
                // Lock has a second route that needs no accessibility service
                // at all, which is the answer for anyone keeping it off.
                Some("lock-needs-admin") => "Can't lock the phone — grant \"Lock Without Accessibility\" in DroidDock on your phone (Settings › Permissions), or turn its Accessibility service back on",
                _ => "Phone screen control is off — check DroidDock on your phone (Settings › Permissions)",
            };
            emit_event(app, "wifi-event", &json!({ "kind": "bad", "text": text }));
            // Mac-side addition: with an adb device available, input already goes through
            // `adb shell input` and never reaches here; without one, tell the mirror window so it
            // can show a persistent hint instead of only this toast.
            if crate::mirror::adb_target(app).is_none() {
                emit_event(app, "mirror-control", &json!({
                    "state": "unavailable",
                    "reason": raw.get("reason").cloned().unwrap_or(Value::Null),
                }));
            }
        }

        // wifi.js turns reply-result into a wifi-event toast (there is no
        // renderer 'reply-result' channel): ok → "Reply sent from Mac".
        "reply-result" => {
            let ok = raw.get("ok").and_then(Value::as_bool).unwrap_or(false);
            let ev = if ok {
                json!({ "kind": "ok", "text": "Reply sent from Mac" })
            } else {
                json!({ "kind": "bad", "text": "Reply failed on phone" })
            };
            emit_event(app, "wifi-event", &ev);
        }

        // Incoming call: only `ringing` surfaces (wifi.js showCall early-returns
        // otherwise), with a Mac-side key/time stamp added like wifi.js does
        // (`key: call-${Date.now()}` — unique per ring, so two calls make two
        // NOTIFS-panel cards instead of collapsing into one).
        "call" => {
            // Pause or duck what the Mac is playing while the call is live.
            crate::call_audio::on_call(app, &raw);
            if raw.get("state").and_then(Value::as_str) == Some("ringing") {
                let mut m = raw.clone();
                if let Value::Object(map) = &mut m {
                    let ts = now_ms();
                    map.insert("key".into(), Value::from(format!("call-{ts}")));
                    map.insert("time".into(), Value::from(ts));
                }
                crate::notifications::on_call(app, &m);
                emit_event(app, "call", &m);
            } else {
                // idle/ended: clear any live call alert + tell the UI to hide.
                crate::notifications::on_call_cleared(app);
                emit_event(app, "call", &raw);
            }
        }

        // Media now-playing metadata push.
        "media" => {
            // Emit the *merged* message, not the raw one: `on_media` re-attaches
            // the artwork the phone only sends on a track change, so every
            // listener gets a complete picture rather than one that depends on
            // when it happened to subscribe.
            let merged = crate::statusbar::on_media(app, &raw);
            emit_event(app, "media", &merged)
        }

        // Device info (battery/model/etc) — forwarded as it came, except that
        // the status extras (signal, network, storage, ringer) are checked
        // first: see `phone_status`.
        "device-info" => {
            let info = crate::phone_status::sanitize(&raw);
            // Drives the menu-bar title and the low-battery alert.
            crate::statusbar::on_device_info(app, &info);
            emit_event(app, "device-info", &info)
        }

        // Continue browsing, phone -> Mac (cap `openurl`). Checked and handed
        // to the host, which asks before opening anything.
        "open-url" => crate::open_url::on_incoming(app, &raw),

        // Lock screen state (cap `lockstate`): kept for late readers and forwarded.
        // A malformed one is ignored rather than shown as "unlocked".
        "lock-state" => {
            if let Some(lock) = parse_lock_state(&raw) {
                let changed = {
                    let mut g = state.phone.lock().await;
                    match g.as_mut() {
                        Some(p) if p.lock != Some(lock) => {
                            p.lock = Some(lock);
                            true
                        }
                        _ => false,
                    }
                };
                if changed {
                    let _ = app.emit("phone-lock", lock);
                }
            }
        }

        // SMS content changed on the phone — bare ping, UI refetches.
        "sms-changed" => emit_event(app, "sms-changed", &json!({})),

        // Phase 18: MediaStore changed on the phone. No item IDs on the wire
        // by design (see BridgeService.kt) — the Mac re-diffs its own ledger
        // against a fresh photos-list on every fire. Always safe to receive
        // even if the feature is off; just a no-op then.
        "photos-changed" => {
            let cfg = live_config(app);
            if cfg.photo_sync_enabled {
                if let (Some(photo), Some((device_key, legacy))) = (
                    app.state::<Option<crate::photo_sync::PhotoSync>>().inner().clone(),
                    current_phone_keys(state).await,
                ) {
                    let app2 = app.clone();
                    let state2 = state.clone();
                    tokio::spawn(crate::photo_sync::check(
                        app2, state2, photo, cfg, device_key, legacy,
                    ));
                }
            }
        }

        // Phase 19: reverse file browsing — phone-originated request/reply,
        // NOT routed through the `pending`/`request()` table above: that
        // mechanism is for Mac-initiated requests awaiting a phone reply, but
        // here the PHONE initiated, so its `reqId` is just an opaque string we
        // echo back verbatim. It lives in its own namespace, disjoint from
        // both `req_seq`'s numeric reqIds and the `phone-push*` string reqIds
        // — never look it up in `state.pending`.
        "mac-fs-list" => {
            let Some((req_id, path, cfg)) = mac_fs_gate(app, state, &raw, "mac-fs-list-error").await else { return };
            let roots = cfg.mac_fs_roots;
            // Spawned, not awaited inline: a slow or hung root would otherwise
            // stall the whole inbound read loop for every other feature.
            let state2 = state.clone();
            tokio::spawn(async move {
                let reply = match if path.is_empty() {
                    Ok(crate::mac_fs::list_roots(&roots))
                } else {
                    crate::mac_fs::list(&roots, &path).await
                } {
                    Ok(entries) => json!({ "type": "mac-fs-list-result", "reqId": req_id, "entries": entries }),
                    Err(error) => json!({ "type": "mac-fs-list-error", "reqId": req_id, "error": error }),
                };
                let _ = send_json(&state2, reply).await;
            });
        }
        "mac-fs-pull" => {
            let Some((req_id, path, cfg)) = mac_fs_gate(app, state, &raw, "mac-fs-pull-error").await else { return };
            let roots = cfg.mac_fs_roots;
            let app2 = app.clone();
            let state2 = state.clone();
            tokio::spawn(async move {
                // A phone can spam this request unlike the Mac-initiated
                // fs-pull/fs-push paths (one at a time, from a user click) —
                // reject outright over the cap instead of queueing unbounded
                // waiters, so a malicious/broken client can't grow memory
                // just by firing requests faster than they're served.
                let Ok(permit) = state2.mac_fs_pull_limit.try_acquire() else {
                    let _ = send_json(
                        &state2,
                        json!({ "type": "mac-fs-pull-error", "reqId": req_id, "error": "Too many concurrent Mac file transfers — try again shortly" }),
                    )
                    .await;
                    return;
                };
                if let Err(error) =
                    crate::mac_fs::pull_to_phone(app2, state2.clone(), &roots, path, req_id.clone()).await
                {
                    let _ = send_json(
                        &state2,
                        json!({ "type": "mac-fs-pull-error", "reqId": req_id, "error": error }),
                    )
                    .await;
                }
                drop(permit);
            });
        }

        // Transfer control that is keyed by transferId (not reqId): done/error
        // for pulls, push acks, phone-initiated pushes, cancels, thumb errors.
        other
            if other.starts_with("fs-")
                || other.starts_with("phone-push")
                || other == "photo-thumb-error"
                // Tier B app icons share the thumb transport, so they share its
                // failure path too.
                || other == "app-icon-error" =>
        {
            transfer::on_control(app, state, &raw).await;
        }

        // JSON ping/pong kept for parity with wifi.js (the live Android app
        // uses OkHttp protocol-level pings instead, so this is never observed).
        "ping" => {
            let _ = reply_on(state, json!({ "type": "pong" }), origin).await;
        }
        // BLE fallback: the other side's connection mode / forced transport.
        "link-mode" => crate::ble_policy::on_link_mode(app, &raw),
        "link-prefer" => crate::ble_policy::on_link_prefer(app, &raw),
        // Tier C: the echo of our own link-quality probe. `t` is the timestamp
        // we sent, so the phone needs no synchronised clock to answer usefully.
        "pong" => app.state::<crate::link_quality::LinkQuality>().on_pong(&raw),
        // Tier D: phone → Mac input. `mac_remote` re-checks the enable flag
        // itself rather than trusting that the caps advert was ever sent.
        "remote" => {
            crate::mac_remote::on_message(app, &raw);
            // A media key changes what the Mac is playing, so the card that
            // sent it should follow the press rather than wait for the next
            // heartbeat. `mac_media` notices a play or pause within about a
            // second on its own; this just closes the loop on the one case
            // where we already know a change is coming.
            if raw.get("action").and_then(Value::as_str) == Some("media") {
                let app2 = app.clone();
                let state2 = state.clone();
                tokio::spawn(async move {
                    // Long enough for the target app to have acted on the HID
                    // key — reading before that reports the state we just left.
                    tokio::time::sleep(std::time::Duration::from_millis(600)).await;
                    crate::mac_media::push_now(&app2, &state2).await;
                });
            }
        }
        // Press-and-hold of the pointer button (drag). Cap `remotedrag`.
        "remote-button" => crate::mac_remote::on_button_message(app, &raw),
        // Absolute built-in display brightness from the phone's slider. Gated by
        // `remote_control` inside the handler, and only if we advertised the cap.
        "mac-brightness-set" => {
            if crate::mac_brightness::get().is_some() {
                crate::mac_brightness::on_message(app, state, &raw);
            }
        }
        // The phone asking what this Mac can run, or asking to run one.
        // `mac_apps` re-checks the enable flag itself, exactly like `remote`.
        "mac-apps-list" | "mac-app-launch" => {
            if let Some(reply) = crate::mac_apps::on_message(app, &raw) {
                let _ = reply_on(state, reply, origin).await;
            }
        }
        // The phone's receiver for a `mac-fs-pull` is now registered; releasing
        // this lets `mac_fs::pull_to_phone` start streaming chunks.
        "mac-fs-pull-ready" => {
            if let Some(req_id) = raw.get("reqId").and_then(Value::as_str) {
                if let Some(tx) = state.mac_fs_ready.lock().await.remove(req_id) {
                    let _ = tx.send(());
                }
            }
        }

        // Screen mirroring / camera streaming (Phase 11): forwarded to the
        // pop-out mirror window only, mirroring index.js's forwardCb (which
        // never sends these three to the main window either).
        "mirror-started" => crate::mirror::on_started(app, &raw),
        "mirror-stopped" => crate::mirror::on_stopped(app, &raw),
        "mirror-error" => crate::mirror::on_error(app, &raw),
        "camera-zoom-state" => crate::mirror::on_zoom_state(app, &raw),
        "camera-orientation" => crate::mirror::on_orientation(app, &raw),
        "camera-photo-data" => crate::mirror::on_photo_data(app, &raw),
        "camera-photo-error" => crate::mirror::on_photo_error(app, &raw),
        "camera-lens-failed" => crate::mirror::on_lens_failed(app, &raw),
        "audio-started" => crate::audio::on_started(app, &raw),
        "audio-stopped" => crate::audio::on_stopped(app, &raw),
        "audio-error" => crate::audio::on_error(app, &raw),

        // Phone-initiated pause (Phase 14): the phone closes its own socket
        // right after sending this, so its ONLY practical Mac-side effect is
        // stopping the ADB mDNS/tcp reconnect scan — mirrors wifi.js's
        // `forwardCb('pause', ...)` (which also ignores `until`; the Mac just
        // reacts to the next successful hello, above, rather than doing
        // timestamp math). (No phone build ever sent a
        // "resume" message, so there is no handler for one.)
        "pause" => {
            app.state::<crate::adb::AdbState>().paused.store(true, std::sync::atomic::Ordering::Relaxed);
            emit_event(app, "wifi-event", &json!({ "kind": "info", "text": "Phone paused the link" }));
        }

        // Nothing else is wired. Silently ignored, exactly like wifi.js's
        // final no-op else branch.
        _ => {}
    }
}

/// End a refused connection cleanly: queue the close frame, wait for the writer
/// to flush it, then read until the peer's Close, end of stream, or 2 s, so
/// dropping the socket can't RST away the frames just sent.
async fn finish_blocked<S>(
    outbox: &mpsc::Sender<WsMessage>,
    writer: &mut tokio::task::JoinHandle<()>,
    read: &mut S,
    close: WsMessage,
) where
    S: futures_util::Stream<Item = Result<WsMessage, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let _ = outbox.send(close).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), &mut *writer).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), async {
        while let Some(Ok(m)) = read.next().await {
            if m.is_close() {
                break;
            }
        }
    })
    .await;
}

/// Shared front door of the phone-initiated Mac-file requests: the string
/// `reqId`, the enabled/paused gate (answered with `error_type` when off), and
/// the requested path.
async fn mac_fs_gate(
    app: &AppHandle,
    state: &SharedState,
    raw: &Value,
    error_type: &str,
) -> Option<(String, String, crate::config::Config)> {
    let req_id = raw.get("reqId").and_then(Value::as_str)?.to_string();
    let cfg = live_config(app);
    if !cfg.mac_fs_enabled || cfg.is_paused() {
        let _ = send_json(
            state,
            json!({ "type": error_type, "reqId": req_id, "error": "Mac file browsing is turned off" }),
        )
        .await;
        return None;
    }
    let path = raw.get("path").and_then(Value::as_str).unwrap_or("").to_string();
    Some((req_id, path, cfg))
}

/// Route an inbound binary frame by its leading kind byte. Layout (see
/// [`crate::transfer`]): `[1B kind][4B transferId/reqId BE][4B seq BE][payload]`.
/// Kind 3 is the one exception — a fixed 2-byte `[3][flags]` mirror-frame
/// header (see `ConnectionManager.kt::sendVideo`), not the 9-byte transfer
/// header, so it's peeled off before the transfer-shaped frames below.
/// Unseal an inbound frame if this session negotiated `enc2`.
///
/// Strict in both directions once engaged: with a frame key, a frame that is
/// *not* sealed is dropped, and a sealed frame that fails authentication is
/// dropped. Accepting plaintext on an encrypted link would let anyone on the
/// network inject frames simply by not encrypting them.
///
/// Without a frame key, a sealed frame is likewise dropped — it can only be
/// noise, since we never advertised the capability.
fn unseal_binary(key: Option<&crate::crypto::LinkKey>, buf: Vec<u8>) -> Option<Vec<u8>> {
    let sealed = buf.first() == Some(&crate::crypto::KIND_SEALED);
    match (key, sealed) {
        (None, false) => Some(buf),
        (Some(key), true) => crate::crypto::open_frame(key, &buf),
        _ => None,
    }
}

async fn route_binary(app: &AppHandle, state: &SharedState, buf: Vec<u8>) {
    if buf.first() == Some(&3) {
        crate::mirror::on_frame(app, &buf);
        return;
    }
    // Kind 4 shares kind 3's fixed 2-byte header, not the 9-byte transfer one,
    // so it is peeled off here for the same reason.
    if buf.first() == Some(&4) {
        crate::audio::on_frame(app, &buf);
        return;
    }
    if buf.len() < transfer::HEADER {
        return;
    }
    let kind = buf[0];
    let id = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);

    match kind {
        transfer::KIND_THUMB => {
            // The transferId slot IS the thumb reqId for KIND_THUMB frames.
            if let Some(tx) = state.pending_thumb.take(&id).await {
                let _ = tx.send(Ok(buf[transfer::HEADER..].to_vec()));
            }
        }
        transfer::KIND_DATA => transfer::on_chunk(state, id, &buf).await,
        _ => {}
    }
}

/// Resolve a pending thumb request with an error (called from transfer control
/// on `photo-thumb-error`).
pub async fn fail_thumb(state: &SharedState, req_id: u32, error: String) {
    if let Some(tx) = state.pending_thumb.take(&req_id).await {
        let _ = tx.send(Err(error));
    }
}

/// Extract a pending-table reqId from a reply, accepting either a JSON number
/// or a numeric JSON string (the transfer path echoes reqId as a string).
/// How long to wait for the phone's `mac-fs-pull-ready`. Generous, because it
/// only has to cover the phone registering a receiver — and on expiry we stream
/// anyway, so an older phone build that never sends it still works exactly as
/// it did before, race and all, rather than hanging forever.
const MAC_FS_READY_TIMEOUT: Duration = Duration::from_secs(5);

/// Register interest in a `mac-fs-pull-ready` before announcing the transfer.
/// The returned future resolves when the phone acks, or on timeout.
pub async fn arm_mac_fs_ready(
    state: &SharedState,
    req_id: &str,
) -> impl std::future::Future<Output = ()> {
    let (tx, rx) = oneshot::channel();
    state.mac_fs_ready.lock().await.insert(req_id.to_string(), tx);
    let state = state.clone();
    let req_id = req_id.to_string();
    async move {
        let _ = tokio::time::timeout(MAC_FS_READY_TIMEOUT, rx).await;
        state.mac_fs_ready.lock().await.remove(&req_id);
    }
}

/// The reply family a request type expects back. `fs-push-begin` is answered
/// with `fs-push`/`fs-push-error`, so the trailing `-begin` is stripped;
/// everything else is answered with its own type or a `<type>-…` variant.
fn reply_family(request_type: &str) -> String {
    request_type
        .strip_suffix("-begin")
        .unwrap_or(request_type)
        .to_string()
}

/// Whether `reply_type` is a legitimate answer for a request of `family`.
fn reply_matches(family: &str, reply_type: &str) -> bool {
    if family.is_empty() {
        return false;
    }
    reply_type == family
        || (reply_type.len() > family.len()
            && reply_type.starts_with(family)
            && reply_type.as_bytes()[family.len()] == b'-')
}

fn reqid_key(v: &Value) -> Option<u64> {
    v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse::<u64>().ok()))
}

/// The capabilities this Mac currently offers, as decided by *settings* —
/// everything except the two encryption caps, which are negotiated per
/// connection in the handshake and live in `ServerState::link_caps`.
///
/// Split out of the `welcome` block because caps used to be sent exactly once,
/// at connect. Switching "Mac files" (or remote control, or Mac apps) on while
/// the phone was already linked therefore changed nothing the phone could see:
/// it went on believing the feature did not exist, and the Mac Files tab never
/// appeared, until something happened to drop and remake the socket. Settings
/// changes now recompute this list and push it — see `push_caps`.
pub fn feature_caps(app: &AppHandle) -> Vec<String> {
    let cfg = live_config(app);
    let mut caps: Vec<String> = Vec::new();
    // Reverse file browsing is opt-in, matching photo-sync's posture. Not
    // advertising the cap makes the phone's tab disappear entirely rather than
    // fail on use.
    if cfg.mac_fs_enabled {
        caps.push("macfs".to_string());
    }
    // Tier D: the phone can't even see the remote-control surface unless the
    // user switched it on here.
    if crate::mac_remote::enabled(app) {
        caps.push(crate::mac_remote::CAP.to_string());
        caps.push(crate::mac_remote::CAP_DRAG.to_string());
        caps.push(crate::mac_remote::CAP_GESTURES.to_string());
    }
    // Absolute brightness slider: same authority as the rest of remote control,
    // and only when the built-in display can actually be read.
    if crate::mac_remote::enabled(app) && crate::mac_brightness::get().is_some() {
        caps.push(crate::mac_brightness::CAP.to_string());
    }
    // Mac → phone status. Read-only and on by default, so the cap is really
    // just "this Mac build can do it" — the phone uses it to decide whether to
    // render the row at all.
    if crate::mac_info::enabled(app) {
        caps.push(crate::mac_info::CAP.to_string());
    }
    // Phase 3: what's playing on this Mac. Same shape as the row above — the
    // phone hides the player entirely rather than showing an empty one.
    if crate::mac_media::enabled(app) {
        caps.push(crate::mac_media::CAP.to_string());
    }
    // Launching a Mac app is the same class of power as driving its pointer,
    // so it rides the same switch — see mac_apps.
    if cfg.remote_control {
        caps.push(crate::mac_apps::CAP.to_string());
    }
    // BLE fallback: this build understands the transport, `mid` and `link-mode`.
    caps.push("ble".to_string());
    // This build shows the phone's lock state: the phone only sends `lock-state`
    // (on connect and on every lock / unlock) to a Mac that says so.
    caps.push(CAP_LOCK_STATE.to_string());
    // This build honours `clipboard {sensitive:true}`: the text goes on the
    // pasteboard marked concealed, so clipboard managers skip it.
    caps.push(crate::clipboard::CAP_SENSITIVE.to_string());
    // Continue browsing: this build shows a prompt for `open-url` from the phone.
    caps.push(crate::open_url::CAP.to_string());
    caps
}

/// Mac -> phone cap: `lock-state` messages are understood.
pub const CAP_LOCK_STATE: &str = "lockstate";

/// Re-advertise capabilities to an already-connected phone after a settings
/// change, as `{"type":"caps","caps":[…]}`.
///
/// Sends the same list `welcome` would send now: the settings-derived caps plus
/// whatever the current link negotiated for encryption. The enc caps ride along
/// unchanged rather than being recomputed — encryption is settled once, in the
/// handshake, and re-deriving it here from live config would let a mid-session
/// toggle tell the phone the link is sealed when it is not.
///
/// A no-op when nothing changed, and when no phone is connected (`push`
/// returns false, and the next `welcome` carries the new list anyway). Older
/// phone builds ignore the unknown message type, so this is purely additive.
pub async fn push_caps(app: &AppHandle, state: &SharedState) {
    let mut caps = feature_caps(app);
    caps.extend(state.link_caps.lock().await.iter().cloned());

    {
        let last = state.last_caps.lock().await;
        if *last == caps {
            return;
        }
    }
    if push(state, json!({ "type": "caps", "caps": caps.clone() })).await {
        *state.last_caps.lock().await = caps;
    }
}

/// Whether the accept loop is actually bound to its port.
///
/// Losing the port is the app's most deceptive failure: a second copy of
/// DroidDock takes it first, and the loser presents a completely healthy
/// window that can never accept a phone. The bind failure was already
/// detected and toasted — this makes it a state the health panel can *ask*
/// about, minutes later, when the toast is long gone.
static LISTENING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn set_listening(on: bool) {
    LISTENING.store(on, Ordering::Relaxed);
}

pub fn is_listening() -> bool {
    LISTENING.load(Ordering::Relaxed)
}

fn live_config(app: &AppHandle) -> crate::config::Config {
    app.state::<crate::AppState>().config.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

pub fn mac_name(app: &AppHandle) -> String {
    live_config(app)
        .device_name
        .filter(|n| !n.trim().is_empty())
        .unwrap_or_else(|| {
            gethostname::gethostname()
                .to_string_lossy()
                .trim_end_matches(".local")
                .to_string()
        })
}

#[cfg(test)]
mod tests {
    /// An older phone's hello has no `appVersion`: it must still parse as a
    /// hello and simply report no version. Odd values are rejected, not shown.
    #[test]
    fn hello_without_app_version_still_parses() {
        let old = json!({ "type": "hello", "token": "t", "name": "Pixel", "caps": ["health"] });
        assert!(matches!(serde_json::from_value::<Message>(old.clone()), Ok(Message::Hello { .. })));
        assert_eq!(hello_app_version(&old), None);
        let new = json!({ "type": "hello", "token": "t", "name": "Pixel", "appVersion": "3.6.2" });
        assert!(matches!(serde_json::from_value::<Message>(new.clone()), Ok(Message::Hello { .. })));
        assert_eq!(hello_app_version(&new).as_deref(), Some("3.6.2"));
        for bad in [json!(""), json!(7), json!("x y"), json!("<b>"), json!("a".repeat(40))] {
            assert_eq!(hello_app_version(&json!({ "appVersion": bad })), None);
        }
    }

    use super::*;

    /// Phone B says hello while phone A is linked: the host must see A leave
    /// before B arrives, or it keeps A's call history (and call) under B's name.
    #[tokio::test]
    async fn another_phone_taking_over_is_announced_as_a_disconnect_first() {
        let (app, events) = crate::host::testing::recording_app();
        app.manage(LastPhoneName::default());
        app.manage(crate::statusbar::StatusState::default());
        app.manage(crate::audio::AudioState::default());
        let state = SharedState::default();

        let link = || {
            let (outbox, rx) = mpsc::channel(4);
            let (kill, killed) = oneshot::channel();
            let peer_ip = "192.168.1.20".parse().unwrap();
            let ws = WsLink { id: next_link_id(), key: None, frame_key: None, outbox, kill: Some(kill), up_since_ms: 0, tls: true, usb: false, peer_ip };
            (NewLink::Ws(ws, vec![]), killed, rx)
        };
        // Both report the same name, as two phones of one model do.
        let hello = |id: &str, link| register_link(&app, &state, "Pixel 8".into(), Some(id.into()), vec!["calllog".into()], link, None);
        let announce = |reg: &Registered| emit_status(&app, true, Some(reg.name.clone()), reg.caps.clone(), Some("wifi"));
        let seen = || -> Vec<bool> { events.all("wifi-status").iter().map(|v| v["connected"].as_bool().unwrap()).collect() };

        let (a, mut a_killed, _a_rx) = link();
        let reg = hello("phone-a", a).await.unwrap();
        assert!(reg.fresh);
        state.connected.send_replace(true);
        announce(&reg);
        assert_eq!(seen(), [true]);
        assert!(*state.connected.borrow());

        // A request to A that A will never answer now.
        let (tx, waiting) = oneshot::channel();
        state.pending.add(7, ("call-log".into(), tx)).await;
        state.pending_link.lock().await.insert(7, LinkKind::Ws);

        // A reconnecting on a new socket is the same phone: no disconnect.
        let (a2, mut a2_killed, _a2_rx) = link();
        let reg = hello("phone-a", a2).await.unwrap();
        announce(&reg);
        assert!(a_killed.try_recv().is_ok(), "the old socket is closed");
        assert_eq!(seen(), [true]);
        assert_eq!(waiting.await.unwrap()[LINK_CLOSED_KEY], json!(true));

        let (tx, waiting) = oneshot::channel();
        state.pending.add(8, ("call-log".into(), tx)).await;
        state.pending_link.lock().await.insert(8, LinkKind::Ws);

        // B: a different phone.
        let (b, mut b_killed, _b_rx) = link();
        let reg = hello("phone-b", b).await.unwrap();
        assert!(reg.fresh);
        assert_eq!(seen(), [true, false], "A is gone before B is announced");
        assert!(a2_killed.try_recv().is_ok(), "A's socket is closed");
        assert!(!*state.connected.borrow(), "the background loops see the gap too");
        assert_eq!(waiting.await.unwrap()[LINK_CLOSED_KEY], json!(true), "A's request fails now, not after its timeout");
        announce(&reg);
        assert_eq!(seen(), [true, false, true]);

        // B stays: the old connection's own cleanup must not touch it.
        assert!(b_killed.try_recv().is_err());
        assert_eq!(state.phone.lock().await.as_ref().unwrap().device_id.as_deref(), Some("phone-b"));
    }

    #[test]
    fn lock_state_needs_a_real_boolean() {
        assert_eq!(
            parse_lock_state(&json!({ "type": "lock-state", "locked": true, "screenOn": false })),
            Some(PhoneLock { locked: true, screen_on: Some(false) })
        );
        assert_eq!(
            parse_lock_state(&json!({ "type": "lock-state", "locked": false })),
            Some(PhoneLock { locked: false, screen_on: None })
        );
        for bad in [json!({}), json!({ "locked": "yes" }), json!({ "locked": 1 }), json!({ "screenOn": true })] {
            assert_eq!(parse_lock_state(&bad), None, "{bad}");
        }
        // The wire names the UI reads.
        let v = serde_json::to_value(PhoneLock { locked: true, screen_on: Some(true) }).unwrap();
        assert_eq!(v, json!({ "locked": true, "screenOn": true }));
    }

    #[test]
    fn the_port_in_use_warning_is_tagged_and_translatable() {
        let ev = port_in_use_event(48484);
        assert_eq!(ev["kind"], json!("bad"));
        assert_eq!(ev["action"], json!("port-in-use"));
        assert_eq!(ev["params"]["port"], json!("48484"));
        let key = ev["key"].as_str().unwrap();
        assert!(key.contains("{port}"));
        // The English fallback is the template with the port filled in.
        assert_eq!(ev["text"].as_str().unwrap(), key.replace("{port}", "48484"));
    }

    #[test]
    fn the_listener_keeps_retrying_its_port_with_a_capped_backoff() {
        assert_eq!(bind_retry_delay(1), Duration::from_millis(500));
        assert_eq!(bind_retry_delay(BIND_FAST_TRIES - 1), Duration::from_millis(500));
        let later: Vec<u64> = (BIND_FAST_TRIES..BIND_FAST_TRIES + 6).map(|t| bind_retry_delay(t).as_secs()).collect();
        assert_eq!(later, vec![2, 4, 8, 16, 30, 30]);
        assert_eq!(bind_retry_delay(u32::MAX), Duration::from_secs(30));
    }

    #[tokio::test]
    async fn the_phones_lan_address_is_only_trusted_on_a_healthy_tls_wifi_link() {
        let state = SharedState::default();
        state.ws_primary.store(true, Ordering::Relaxed);
        assert_eq!(phone_lan_ip(&state, false).await, None);
        let link = |ip: &str, tls: bool| {
            let (outbox, _rx) = mpsc::channel(1);
            let peer_ip: std::net::IpAddr = ip.parse().unwrap();
            WsLink { id: 1, key: None, frame_key: None, outbox, kill: None, up_since_ms: 0, tls, usb: is_usb_peer(peer_ip), peer_ip }
        };
        let phone = |ws| PhoneHandle { name: "P".into(), device_id: None, caps: vec![], app_version: None, lock: None, ws, ble: None };
        let home: std::net::IpAddr = "192.168.1.20".parse().unwrap();

        *state.phone.lock().await = Some(phone(Some(link("192.168.1.20", true))));
        assert_eq!(phone_lan_ip(&state, false).await, Some(home));
        // Stalled: the socket is still there, but nothing proves the phone is.
        assert_eq!(phone_lan_ip(&state, true).await, None);

        // A link without TLS (a phone allowed in unencrypted) is never trusted,
        // and neither is the older sealed-JSON link.
        *state.phone.lock().await = Some(phone(Some(link("192.168.1.20", false))));
        assert_eq!(phone_lan_ip(&state, false).await, None);
        let mut sealed = link("192.168.1.20", false);
        sealed.key = Some(crate::crypto::derive("test-token"));
        *state.phone.lock().await = Some(phone(Some(sealed)));
        assert_eq!(phone_lan_ip(&state, false).await, None);

        // The USB link arrives from loopback: it says nothing about the LAN.
        *state.phone.lock().await = Some(phone(Some(link("127.0.0.1", true))));
        assert_eq!(phone_lan_ip(&state, false).await, None);
        *state.phone.lock().await = Some(phone(None));
        assert_eq!(phone_lan_ip(&state, false).await, None);
        assert_eq!(phone_lock(&state).await, None);
    }

    #[test]
    fn the_address_is_trusted_only_when_every_condition_holds() {
        // (transport, tls, usb, stalled)
        assert!(lan_ip_is_trusted(Some("wifi"), true, false, false));
        // A Wi-Fi socket parked behind Bluetooth is not the live transport.
        assert!(!lan_ip_is_trusted(Some("ble"), true, false, false));
        assert!(!lan_ip_is_trusted(Some("usb"), true, true, false));
        assert!(!lan_ip_is_trusted(None, true, false, false));
        // No TLS, stalled, or a loopback (USB) peer: each one alone is enough to refuse.
        assert!(!lan_ip_is_trusted(Some("wifi"), false, false, false));
        assert!(!lan_ip_is_trusted(Some("wifi"), true, false, true));
        assert!(!lan_ip_is_trusted(Some("wifi"), true, true, false));

        // On a handle: Wi-Fi alone is the transport whatever the policy flag says.
        let (outbox, _rx) = mpsc::channel(1);
        let peer_ip: std::net::IpAddr = "192.168.1.20".parse().unwrap();
        let ws = WsLink { id: 1, key: None, frame_key: None, outbox, kill: None, up_since_ms: 0, tls: true, usb: false, peer_ip };
        let mut p = PhoneHandle { name: "P".into(), device_id: None, caps: vec![], app_version: None, lock: None, ws: Some(ws), ble: None };
        assert_eq!(trusted_lan_ip(&p, false, false), Some(peer_ip));
        assert_eq!(trusted_lan_ip(&p, true, false), Some(peer_ip));
        assert_eq!(trusted_lan_ip(&p, true, true), None);
        p.ws.as_mut().unwrap().tls = false;
        assert_eq!(trusted_lan_ip(&p, true, false), None);
        p.ws = None;
        assert_eq!(trusted_lan_ip(&p, true, false), None);
    }

    #[test]
    fn loopback_peers_are_the_usb_link() {
        use std::net::IpAddr;
        assert!(is_usb_peer("127.0.0.1".parse::<IpAddr>().unwrap()));
        assert!(is_usb_peer("::1".parse::<IpAddr>().unwrap()));
        assert!(!is_usb_peer("192.168.1.20".parse::<IpAddr>().unwrap()));
        assert!(!is_usb_peer("fe80::1".parse::<IpAddr>().unwrap()));
    }

    #[test]
    fn pre_auth_limits_are_per_ip_and_global() {
        use std::net::IpAddr;
        let a: IpAddr = "10.0.0.1".parse().unwrap();
        let b: IpAddr = "10.0.0.2".parse().unwrap();
        let mut t = SlotTable::default();
        for _ in 0..MAX_PRE_AUTH_PER_IP {
            assert!(t.try_take(a, MAX_PRE_AUTH, MAX_PRE_AUTH_PER_IP));
        }
        assert!(!t.try_take(a, MAX_PRE_AUTH, MAX_PRE_AUTH_PER_IP), "one peer is capped");
        assert!(t.try_take(b, MAX_PRE_AUTH, MAX_PRE_AUTH_PER_IP), "the real phone still gets in");
        t.release(a);
        assert!(t.try_take(a, MAX_PRE_AUTH, MAX_PRE_AUTH_PER_IP));
        let mut g = SlotTable::default();
        assert!(g.try_take(a, 1, 4));
        assert!(!g.try_take(b, 1, 4), "global cap");
    }

    #[test]
    fn message_cap_fits_the_largest_legitimate_frames() {
        // 8 MiB clipboard image -> base64 is 4/3 larger, plus envelope slack.
        assert!(MAX_WS_MESSAGE >= 8 * 1024 * 1024 * 4 / 3 + 1024 * 1024);
        assert!(MAX_WS_MESSAGE >= 16 * 1024 * 1024);
        assert!(PRE_AUTH_MAX_TEXT <= 8 * 1024);
    }

    use super::{reply_family, reply_matches};

    #[tokio::test]
    async fn pre_auth_gate_caps_reads_until_opened() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (mut a, b) = tokio::io::duplex(1 << 20);
        let (mut gated, gate) = super::PreAuthGate::wrap(b, 100);
        a.write_all(&[7u8; 300]).await.unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 64];
        while got.len() < 100 {
            let n = gated.read(&mut buf).await.unwrap();
            got.extend_from_slice(&buf[..n]);
        }
        assert_eq!(got.len(), 100, "never delivers past the budget");
        assert!(tokio::time::timeout(Duration::from_millis(100), gated.read(&mut buf)).await.is_err());
        gate.open();
        let mut rest = Vec::new();
        while rest.len() < 200 {
            let n = tokio::time::timeout(Duration::from_secs(2), gated.read(&mut buf)).await.unwrap().unwrap();
            rest.extend_from_slice(&buf[..n]);
        }
        assert_eq!(rest, vec![7u8; 200]);
    }

    #[test]
    fn push_begin_is_answered_by_the_push_family() {
        // `fs-push-begin` is answered with `fs-push` / `fs-push-error`, so the
        // trailing `-begin` has to be stripped or those replies never match.
        assert_eq!(reply_family("fs-push-begin"), "fs-push");
        assert!(reply_matches("fs-push", "fs-push"));
        assert!(reply_matches("fs-push", "fs-push-error"));
    }

    #[test]
    fn pull_is_answered_by_its_own_variants() {
        assert_eq!(reply_family("fs-pull"), "fs-pull");
        assert!(reply_matches("fs-pull", "fs-pull-begin"));
        assert!(reply_matches("fs-pull", "fs-pull-error"));
    }

    #[test]
    fn plain_request_types_match_themselves() {
        for ty in ["contacts", "sms-threads", "photos-list", "wallpaper", "apps-list", "fs-list"] {
            assert!(reply_matches(&reply_family(ty), ty), "{ty} should match itself");
        }
    }

    #[test]
    fn a_crafted_reply_cannot_hijack_an_unrelated_request() {
        // The pre-existing hole: any message carrying a small numeric reqId
        // used to resolve whatever request happened to hold that id.
        assert!(!reply_matches("contacts", "clipboard"));
        assert!(!reply_matches("contacts", "notification"));
        assert!(!reply_matches("fs-list", "fs-delete"));
        // Prefix-but-not-a-family-member must not match either: `fs-pull` is
        // not a reply to `fs-push`, and `contacts-x` is a different type from
        // a shared-prefix string with no separator.
        assert!(!reply_matches("fs-push", "fs-pull"));
        assert!(!reply_matches("sms", "smsthreads"));
    }

    #[test]
    fn an_untyped_request_can_never_be_resolved() {
        // No type on the way out means nothing can be trusted on the way back.
        assert!(!reply_matches("", "anything"));
        assert!(!reply_matches("", ""));
    }
}
