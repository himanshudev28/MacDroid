import Foundation
import Observation
import os
import SwiftUI

/// Single source of truth for UI state. Consumes `Core.shared.events` in ONE task (order preserved).
@Observable @MainActor
final class AppModel {
    static let shared = AppModel()

    // Core lifecycle
    private(set) var coreReady = false
    private(set) var coreError: String?
    private(set) var appVersion = "dev"

    // Config / pairing
    private(set) var config: DroidConfig? { didSet { dropHiddenNotifications() } }
    private(set) var pairing: PairingInfo?

    // Link
    private(set) var wifi = WifiStatus()
    private(set) var deviceInfo: AppDeviceInfo?
    /// The phone's lock screen state (`phone-lock`); nil when unknown (not linked, or an older phone app).
    private(set) var phoneLock: PhoneLockState?
    private(set) var linkQuality: LinkQuality?
    private(set) var bleStatus = BleStatus()
    /// Which link carries traffic: `.wifi` or `.ble` (the pill label).
    var pillTransport: DDTransport { wifi.transport == "ble" ? .ble : (wifi.transport == "usb" ? .usb : .wifi) }
    var onBluetooth: Bool { wifi.connected && wifi.transport == "ble" }
    /// Files, photos, mirror, camera, Mac Files, wallpaper... need the Wi-Fi socket (BLE fallback §2).
    var wifiFeaturesAvailable: Bool { wifi.connected && (wifi.transport != "ble" || bleStatus.wifiAvailable) }
    private(set) var lastWifiEvent: WifiEvent?
    /// The core could not open its port (another copy of DroidDock usually holds it), so no phone can connect.
    /// Localized, ready to show; nil again once the port is free. Shown in Settings > Connection and as a banner.
    private(set) var portInUseWarning: String?
    /// Set when the core blocked an older phone's unencrypted connection; cleared by Allow or when a phone links.
    private(set) var blockedPlain: BlockedPlain?
    var isConnected: Bool { wifi.connected }
    /// While set (and not connected) the phone card says "Reconnecting…". Armed at launch and whenever an
    /// established link drops; the phone is the one dialling in, so this is a bounded grace period, not a promise.
    private var reconnectGraceUntil: Date?
    private var graceTask: Task<Void, Never>?
    private var graceTick = 0
    var isReconnecting: Bool {
        _ = graceTick
        guard !wifi.connected, let c = config, c.autoReconnect, !isPaused,
              c.deviceName?.isEmpty == false || c.deviceGuid != nil,
              let until = reconnectGraceUntil else { return false }
        return until > Date()
    }
    #if DEBUG
    private static let traceLink = ProcessInfo.processInfo.environment["DD_TRACE_LINK"] != nil
    #endif
    private func armReconnectGrace(seconds: Double = 45) {
        reconnectGraceUntil = Date().addingTimeInterval(seconds)
        graceTask?.cancel()
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.graceTick += 1
        }
    }
    var phoneName: String? { wifi.connected ? wifi.phoneName : nil }  // config.deviceName is THIS Mac's name, never the phone's
    var batteryPercent: Int? { deviceInfo?.battery.map { $0.rounded().clampedInt } }
    var isCharging: Bool { deviceInfo?.charging ?? false }
    var isPaused: Bool {
        guard let until = config?.pausedUntil, until > 0 else { return false }
        return until > Date().timeIntervalSince1970 * 1000
    }

    // Phone data
    private(set) var notifications: [PhoneNotification] = []
    private(set) var activeCall: IncomingCall?
    private(set) var media: MediaState?
    private(set) var mediaArt: String?
    private(set) var transfers: [TransferEntry] = []
    private(set) var transferProgress: [Int: TransferProgress] = [:]
    private(set) var editSync: [String: EditSync] = [:]
    private(set) var photoSync: PhotoSyncProgress?
    /// Bumped on `sms-changed`; screens `.task(id:)` on it to reload.
    private(set) var smsRevision = 0
    /// Stored (not recomputed per read); kept in step by `setTransfers`.
    private(set) var activeTransferCount = 0
    /// Stored so `MenuBarLabel` doesn't rebuild on every notification, only when the badge flips.
    private(set) var hasNotifications = false

    // ADB
    private(set) var devices: [AdbDevice] = []
    private(set) var tools: ToolsStatus?
    private(set) var qrPair: QrPairStatus?
    private(set) var callState: CallState?

    // Mirror / audio (WP4 consumes these)
    private(set) var mirror: MirrorStarted?
    private(set) var mirrorError: String?
    private(set) var audio: AudioStarted?
    private(set) var audioError: String?
    /// "open" | "close" requests from the core; WP4's MirrorWindowController observes this via `onMirrorWindow`.
    var onMirrorWindow: (@MainActor (String) -> Void)?
    var onMirrorStarted: (@MainActor (MirrorStarted) -> Void)?
    var onMirrorStopped: (@MainActor () -> Void)?
    var onMirrorError: (@MainActor (String?) -> Void)?
    /// `camera-photo-saved` | `camera-photo-error` | `camera-lens-failed` | `camera-switching`, with the event's payload.
    var onCameraEvent: (@MainActor (String, CameraEventPayload) -> Void)?
    func clearAudioError() { if audioError != nil { audioError = nil } }
    /// The phone cannot act on taps / keys (accessibility service off) and no adb route exists.
    var onMirrorControlUnavailable: (@MainActor () -> Void)?
    var onAudioStarted: (@MainActor (AudioStarted) -> Void)?
    var onAudioStopped: (@MainActor () -> Void)?

    // Quick Share
    var quickShare: QuickShareRequest?
    /// Id of the request already accepted (from the sheet or the notification); the sheet then shows progress.
    var quickShareAcceptedId: Int?
    private(set) var quickShareProgress: QuickShareProgress?
    /// Transfers under way that were accepted without a prompt: their outcome is shown even with the window closed.
    @ObservationIgnored private var quickShareAutoAccepted: Set<Int> = []
    private(set) var quickShareReceived: [String] = []
    /// Quick Share *send* (Mac → nearby device). Devices appear while discovery runs.
    private(set) var quickShareDevices: [QuickShareDevice] = []
    /// Outgoing sends keyed by transfer id.
    private(set) var quickShareSends: [Int: QuickShareSend] = [:]
    /// Drops outgoing Quick Share sends that are no longer running (Transfers › Clear History).
    func clearFinishedQuickShareSends() {
        let live = quickShareSends.filter { $0.value.isLive }
        if live.count != quickShareSends.count { quickShareSends = live }
    }
    /// Last phone screenshot saved (`phone-screenshot`).
    private(set) var lastScreenshot: PhoneScreenshot?

    // Updates
    private(set) var updateInfo: UpdateInfo?
    private(set) var updateProgress: UpdateProgress?
    enum UpdateInstallState: Equatable { case idle, installing, updated, failed(String) }
    private(set) var updateInstallState = UpdateInstallState.idle

    // Shell
    private(set) var menubarTitle: String?
    private(set) var toasts: [Toast] = []
    /// DEBUG builds only: `DD_START_DEST=<destination>` overrides the first screen (QA).
    #if DEBUG
    var selection: Destination = Destination(rawValue: ProcessInfo.processInfo.environment["DD_START_DEST"] ?? "") ?? .dashboard {
        didSet { if oldValue != selection { NavTrail.log("screen \(oldValue.rawValue) → \(selection.rawValue)") } }
    }
    #else
    var selection: Destination = .dashboard {
        didSet { if oldValue != selection { NavTrail.log("screen \(oldValue.rawValue) → \(selection.rawValue)") } }
    }
    #endif
    private(set) var lastAutomation: AutomationEvent?
    /// Hook for the screen that handles `droiddock://` routes (mirror, desktop, app, clipboard-push).
    var onAutomation: (@MainActor (AutomationEvent) -> Void)?

    private let decoder = JSONDecoder()
    private var eventTask: Task<Void, Never>?
    private var pendingURLs: [String] = []

    private init() {}

    // MARK: Start

    func start() {
        guard eventTask == nil else { return }
        // Consumer first: AsyncStream buffers anything emitted during start.
        eventTask = Task { [weak self] in
            for await ev in Core.shared.events {
                guard let self else { return }
                self.handle(ev)
            }
        }
        do {
            BleService.shared.install()   // sinks only: creates no CBCentralManager, so no Bluetooth prompt
            try Core.shared.start()
            coreReady = true
            PrivacyShield.shared.start()   // lock / mirroring watch for banner redaction; event-driven
        } catch {
            coreError = error.localizedDescription
            dlog("core start failed: \(error)")
            return
        }
        Task { await bootstrap() }
    }

    private func bootstrap() async {
        let core = Core.shared
        if let pong = try? await core.corePing() { dlog("core_ping -> \(pong)") }
        if let c = try? await core.getConfig() { set(\.config, c) }
        if let p = try? await core.getPairingInfo() { pairing = p }
        if let w = try? await core.wifiStatus() { set(\.wifi, w) }
        if !wifi.connected { armReconnectGrace(seconds: 30) }
        if let v = try? await core.appVersion() { appVersion = v }
        if let t = try? await core.adbTools() { set(\.tools, t) }
        if let d = try? await core.adbDevices() { set(\.devices, d) }
        if let tr = try? await core.transfersList() { setTransfers(tr) }
        if let m = try? await core.mediaState() { applyMedia(m) }
        for url in pendingURLs { try? await core.automationOpenUrl(url) }
        pendingURLs.removeAll()
        #if DEBUG
        if let c = config { dlog("config loaded: port \(c.port)") }
        // QA: `DD_NEXT_PROBE=1` exercises the two new phone commands once a (fake) phone is linked and prints the results.
        if ProcessInfo.processInfo.environment["DD_NEXT_PROBE"] != nil {
            Task { @MainActor [weak self] in
                for _ in 0..<60 where self?.wifi.connected != true { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(1))
                do {
                    let page = try await Core.shared.phoneCallLog()
                    print("PROBE call-log: \(page.items.count) items, more=\(page.more), first=\(page.items.first?.name ?? "-") kind=\(page.items.first?.kind ?? "-")")
                } catch { print("PROBE call-log error: \(error.localizedDescription)") }
                do { try await Core.shared.phoneOpenUrl("https://example.com/from-mac", title: "From the Mac"); print("PROBE open-url: sent") }
                catch { print("PROBE open-url error: \(error.localizedDescription)") }
                do { try await Core.shared.phoneOpenUrl("javascript:alert(1)"); print("PROBE open-url bad: SENT (wrong)") }
                catch { print("PROBE open-url bad: refused (\(error.localizedDescription))") }
                print("PROBE device-info: \(String(describing: self?.deviceInfo))")
                fflush(stdout)
            }
        }
        // QA: `DD_FAKE_CALL=ringing|active` shows the call banner a few seconds after launch (the fake phone has no `--ring`).
        if let st = ProcessInfo.processInfo.environment["DD_FAKE_CALL"], !st.isEmpty {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.set(\.activeCall, IncomingCall(state: st, number: "+14155550134", name: "Ada Lovelace", key: "dbg",
                                                      canAnswer: st == "ringing", canEnd: true, canAudio: true, muted: false, speaker: false))
            }
        }
        #endif
    }

    #if DEBUG
    /// QA only (probe step `fake:on`): pretend a phone is connected so connected visuals can be screenshotted.
    private(set) var debugFake = false
    func debugFakeNotifications() {
        let apps = [("com.whatsapp", "WhatsApp"), ("com.google.android.gm", "Gmail"), ("org.telegram.messenger", "Telegram"),
                    ("com.spotify.music", "Spotify"), ("com.instagram.android", "Instagram"), ("net.one97.paytm", "Paytm")]
        for (i, a) in apps.enumerated() {
            putNotification(PhoneNotification(key: "fake-\(i)", app: a.1, title: "Ada", text: "Hello \(i)", replyable: false,
                                              time: Date().timeIntervalSince1970 * 1000, type: nil, pkg: a.0))
        }
    }

    /// QA (probe step `callstate:<ringing|active|idle>`): a fake phone call.
    func debugSetCall(_ st: String) {
        if st == "idle" { set(\.activeCall, nil); return }
        set(\.activeCall, IncomingCall(state: st, number: "+14155550134", name: "Ada Lovelace", key: "dbg",
                                       canAnswer: st == "ringing", canEnd: true, canAudio: true, muted: false, speaker: false))
    }

    /// QA (probe step `kick:<what>`): one model change of the kind a real phone streams.
    func debugKick(_ what: String) {
        switch what {
        case "devices":
            let d = AdbDevice(id: "dbg\(Int.random(in: 0...9))", serial: "adb-DBG._adb-tls-connect._tcp", model: "Pixel 8 Pro",
                              state: "device", transport: "wifi", usbSerial: nil, wifiSerial: "adb-DBG._adb-tls-connect._tcp")
            set(\.devices, devices.isEmpty ? [d] : [])
        case "rtt": set(\.linkQuality, LinkQuality(rttMs: Double(Int.random(in: 2...40) * 5), grade: "good"))
        case "battery": set(\.deviceInfo, AppDeviceInfo(model: "Pixel 8 Pro", android: "15", battery: Double(Int.random(in: 20...99)), charging: false))
        case "notif": debugFakeNotifications()
        case "media":
            var m = media ?? MediaState(); m.pos = (m.pos ?? 0) + 1000; applyMedia(m)
        case "sms": smsRevision += 1
        case "transfer":
            let now = Date().timeIntervalSince1970 * 1000
            setTransfers([TransferEntry(key: 1, name: "IMG_2041.jpg", dir: "toPhone", source: "files", unit: "bytes", total: 100, done: 64, status: "active",
                                        startedMs: now, updatedMs: now, speed: 0, cancellable: true)])
        default: break
        }
    }

    func debugFakeConnected(rtt: Double? = nil) {
        debugFake = true
        set(\.wifi, WifiStatus(connected: true, phoneName: "Pixel 8 Pro", caps: []))
        set(\.deviceInfo, AppDeviceInfo(model: "Pixel 8 Pro", android: "15", battery: 82, charging: false))
        set(\.linkQuality, LinkQuality(rttMs: rtt, grade: "good"))
    }

    /// QA only (probe step `fake:content`): notifications with package names, plus a playing track with artwork.
    /// `bad` reproduces the old "-0:00" track (position beyond the reported duration).
    func debugFakeContent(badDuration: Bool = false) {
        let now = Date().timeIntervalSince1970 * 1000
        func n(_ i: Int, _ app: String, _ pkg: String, _ title: String, _ text: String, reply: Bool, ago: Double) -> PhoneNotification {
            PhoneNotification(key: "dbg-\(i)", app: app, title: title, text: text, replyable: reply, time: now - ago * 1000, pkg: pkg)
        }
        setNotifications([
            n(1, "Messages", "com.fake.messages", "Ada Lovelace", "Are we still on for lunch tomorrow? I found a great place near the office.", reply: true, ago: 120),
            n(2, "Paytm", "com.fake.paytm", "Payment received", "You received 10 rupees from Charles", reply: false, ago: 1500),
            n(3, "Gmail", "com.fake.gmail", "Invoice #4821", "Your monthly statement is ready to view", reply: false, ago: 7200),
            n(4, "Photos", "com.fake.photos", "New memory", "A trip from one year ago", reply: false, ago: 90000),
        ])
        var m = MediaState()
        m.active = true; m.title = "Midnight City"; m.artist = "M83"; m.app = "Spotify"; m.playing = true
        m.pos = badDuration ? 146_000 : 61_000; m.dur = badDuration ? 0 : 243_000; m.trackKey = "dbg-track"
        if !badDuration {
            let img = NSImage(size: NSSize(width: 300, height: 300), flipped: false) { r in
                NSGradient(colors: [.systemIndigo, .systemPink, .systemOrange])?.draw(in: r, angle: 45)
                return true
            }
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let jpg = rep.representation(using: .jpeg, properties: [:]) {
                m.art = jpg.base64EncodedString(); m.artKeyPresent = true
            }
        }
        applyMedia(m)
    }
    #endif

    /// `droiddock://` URL from the OS (queued until the core is up).
    func openURL(_ url: String) {
        guard coreReady else { pendingURLs.append(url); return }
        Task { try? await Core.shared.automationOpenUrl(url) }
    }

    func applyConfig(_ c: DroidConfig) { set(\.config, c) }

    func refreshPairing() async {
        if let p = try? await Core.shared.getPairingInfo() { pairing = p }
    }

    // MARK: Settings (optimistic: the new value shows at once; the core's echo confirms it)

    private let settingsLane = SerialLane()
    /// Writes submitted but not yet answered. While any are in flight, configs from the core (older than our
    /// local value) are held back so a toggle never snaps back before its own echo arrives.
    @ObservationIgnored private var settingsInFlight = 0
    @ObservationIgnored private var otpHandled = Set<String>()
    @ObservationIgnored private var otpCache: [String: (sig: String, code: String?)] = [:]
    @ObservationIgnored private var otpRecv: [Date] = []
    @ObservationIgnored private var heldConfig: DroidConfig?

    /// `config` with one key replaced, or nil if the value can't round-trip through JSON.
    private func patched(_ c: DroidConfig, key: String, value: Any) -> DroidConfig? {
        guard let data = try? JSONEncoder().encode(c),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // `raw` carries keys the typed fields don't model (notifTiers, notifAppSettings…): keep them.
        if let rawData = try? JSONEncoder().encode(c.raw), let rawDict = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] {
            for (k, v) in rawDict where dict[k] == nil { dict[k] = v }
        }
        dict[key] = value
        guard JSONSerialization.isValidJSONObject(dict), let out = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(DroidConfig.self, from: out)
    }

    /// A config from the core (event or reply): applied now, or held until our own writes have all been answered.
    private func receiveConfig(_ c: DroidConfig) {
        if settingsInFlight > 0 { heldConfig = c } else { set(\.config, c) }
    }

    func setSetting(_ key: String, _ value: Any) {
        let before = config
        if let cur = config, let p = patched(cur, key: key, value: value) { set(\.config, p) }
        settingsInFlight += 1
        // Serial: two quick toggles must apply (and echo their config) in the order they were made.
        nonisolated(unsafe) let v = value
        settingsLane.submit { [weak self] in
            guard let self else { return }
            do {
                let c = try await Core.shared.setSetting(key, v)
                await MainActor.run { self.heldConfig = c; self.settingDone() }
            } catch {
                // Roll the optimistic value back to what the core really has.
                let real = try? await Core.shared.getConfig()
                await MainActor.run {
                    // Re-fetch failed too: put back what was there before the optimistic patch.
                    if let real { self.heldConfig = real } else if self.heldConfig == nil, let before { self.heldConfig = before }
                    self.settingDone()
                    self.toast(.bad, error.localizedDescription)
                }
            }
        }
    }

    private func settingDone() {
        settingsInFlight = max(0, settingsInFlight - 1)
        if settingsInFlight == 0, let h = heldConfig { heldConfig = nil; set(\.config, h) }
    }

    // MARK: Blocked unencrypted phone
    static let allowPlainBannerID = "tls-allow-plain"
    @ObservationIgnored private var blockedSheetUp = false
    @ObservationIgnored private var blockedAnswered = false

    private func blockedPlainEvent(deviceId: String, name: String) {
        blockedPlain = BlockedPlain(deviceId: deviceId, name: name)
        blockedAnswered = false
        // Settings › Connection always shows the Allow row. In front of the app: a sheet. Otherwise a banner whose click opens the sheet.
        if NSApp.isActive, let win = NSApp.keyWindow, !blockedSheetUp {
            presentBlockedSheet(on: win, name: name)
            return
        }
        BannerCenter.shared.show(NativeNotification(
            id: Self.allowPlainBannerID,
            title: tr("Allow {name} without encryption?", ["name": name]),
            body: tr("{name} is running an older DroidDock that can't connect securely. Allow it until you update the app on the phone, or keep it blocked.", ["name": name]),
            replyKey: nil, sound: nil, hidePreview: nil))
    }

    /// Banner click (routed from `NotificationClickActions.handleBannerClick`): bring the app forward and ask once.
    func blockedPlainBannerClicked() {
        guard blockedPlain != nil else { return }   // already answered "Allow"
        WindowControl.showMain()
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))   // let the window come up
            guard let b = self.blockedPlain else { return }
            if !self.blockedAnswered, !self.blockedSheetUp, let win = NSApp.keyWindow {
                self.presentBlockedSheet(on: win, name: b.name)
            } else if !self.blockedSheetUp {
                ShellActions.showSettings()   // already answered "Keep blocked", or no window: the Allow row is in Settings
            }
        }
    }

    private func presentBlockedSheet(on win: NSWindow, name: String) {
        guard !blockedSheetUp else { return }
        blockedSheetUp = true
        let alert = NSAlert()
        alert.messageText = tr("Allow {name} without encryption?", ["name": name])
        alert.informativeText = tr("{name} is running an older DroidDock that can't connect securely. Allow it until you update the app on the phone, or keep it blocked.", ["name": name])
        alert.addButton(withTitle: tr("Allow"))
        alert.addButton(withTitle: tr("Keep blocked"))
        alert.beginSheetModal(for: win) { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.blockedSheetUp = false
                if response == .alertFirstButtonReturn { await self.allowPlain() } else { self.blockedAnswered = true }
            }
        }
    }

    func allowPlain() async {
        guard let b = blockedPlain else { return }
        do {
            try await Core.shared.tlsAllowPlain(deviceId: b.deviceId)
            blockedPlain = nil
            BannerCenter.shared.dismiss(id: Self.allowPlainBannerID)
            toast(.ok, tr("Allowed. {name} will connect without encryption until it's updated.", ["name": b.name]))
        } catch {
            toast(.bad, error.localizedDescription)
        }
    }

    // MARK: Toasts

    func toast(_ kind: Toast.Kind, _ text: String) {
        // An identical toast already on screen is one message, not two (a repeated failure shouldn't stack).
        // A repeat refreshes its dismiss timer instead of being dropped, so it stays up for a full interval.
        let t: Toast
        if let existing = toasts.first(where: { $0.kind == kind && $0.text == text }) {
            t = existing
            toastTimers[t.id]?.cancel()
        } else {
            t = Toast(kind: kind, text: text)
            toasts.append(t)
            if toasts.count > 3 { let old = toasts.removeFirst(); toastTimers[old.id]?.cancel(); toastTimers[old.id] = nil }
        }
        toastTimers[t.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .bad ? 6 : 4), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.toasts.removeAll { $0.id == t.id }
            self?.toastTimers[t.id] = nil
        }
    }
    @ObservationIgnored private var toastTimers: [UUID: Task<Void, Never>] = [:]
    func dismissToast(_ id: UUID) { toasts.removeAll { $0.id == id } }

    /// Where each Mac file was last sent on the phone (local path to remote folder), so Retry can reuse it.
    /// Several sends of one file can go to different folders, so each is kept with the time it started.
    @ObservationIgnored private var pushRecords: [String: [(ms: Double, dest: String)]] = [:]
    func notePush(path: String, dest: String) {
        var list = pushRecords[path] ?? []
        list.append((Date().timeIntervalSince1970 * 1000, dest))
        pushRecords[path] = Array(list.suffix(20))
    }
    /// The folder for the send that began at `startedMs`: the latest one recorded at or just before it.
    func pushDestination(path: String, startedMs: Double) -> String? {
        let list = pushRecords[path] ?? []
        return (list.last { $0.ms <= startedMs + 3000 } ?? list.last)?.dest
    }

    /// Run a phone action; if it throws, say so in a `.bad` toast ("label: reason") instead of failing silently.
    /// Returns true when it succeeded.
    @discardableResult
    func run(_ label: String, _ op: () async throws -> Void) async -> Bool {
        do { try await op(); return true }
        catch is CancellationError { return false }
        catch {
            toast(.bad, "\(label): \(error.localizedDescription)")
            return false
        }
    }

    /// Dismissing here also dismisses on the phone, unless "Sync notification dismissals" (global or for this app) is off.
    func dismissNotification(_ key: String) {
        let pkg = notifications.first { $0.key == key }?.pkg
        setNotifications(notifications.filter { $0.key != key })
        guard syncsDismissals(pkg: pkg) else { return }
        Task { try? await Core.shared.notifDismiss(key: key) }
    }

    /// Above this many notifications, "Clear All" asks first (every surface uses it).
    static let clearConfirmThreshold = 5

    /// The one place "Clear All" / per-app clear lives. Skips calls and live (ongoing progress / timer) items, removes the rest
    /// in a single write, drops their Notification Center copies and floating banners, and dismisses on the phone with the
    /// same "Sync notification dismissals" rule as `dismissNotification`.
    func clearNotifications(_ items: [PhoneNotification]) {
        let doomed = items.filter { $0.type != "call" && !$0.isLive }
        guard !doomed.isEmpty else { return }
        let keys = Set(doomed.map(\.key))
        setNotifications(notifications.filter { !keys.contains($0.key) })
        for n in doomed {
            NotificationService.shared.remove(id: n.key)
            BannerCenter.shared.dismiss(id: n.key)
        }
        let toPhone = doomed.filter { syncsDismissals(pkg: $0.pkg) }.map(\.key)
        guard !toPhone.isEmpty else { return }
        Task { for k in toPhone { try? await Core.shared.notifDismiss(key: k) } }
    }

    func syncsDismissals(pkg: String?) -> Bool {
        guard let c = config else { return true }
        return c.syncNotifDismissals && (pkg.map { c.appNotif($0).syncDismissals } ?? true)
    }

    /// Writes one app's notification options through the core (which echoes the new config).
    func setAppNotif(_ pkg: String, _ s: AppNotifSettings) {
        Task { [weak self] in
            do { let c = try await Core.shared.setNotifAppSettings(pkg: pkg, settings: s); self?.receiveConfig(c) }
            catch { self?.toast(.bad, error.localizedDescription) }
        }
    }

    /// Everything the Mac remembers about the phone goes with it (command-bar recents, app list, notification app names).
    func phoneForgotten() {
        CommandBarController.shared.clearRecents()
        ShellState.shared.forgetPhone()
        KnownNotifApps.clear()
    }

    func clearUpdateInfo() {
        updateInfo = nil
        resetUpdateInstall()
    }

    /// Back to a clean slate (not mid-install): no stale error or progress.
    func resetUpdateInstall() {
        guard updateInstallState != .installing else { return }
        set(\.updateInstallState, .idle)
        set(\.updateProgress, nil)
    }

    static let releasesPage = "https://github.com/himanshudev28/MacDroid/releases/latest"

    enum UpdateResult { case restarting, updatedManually, openedPage, alreadyRunning, failed(String) }

    /// Download, verify and install the pending update, then quit so the relaunch helper can start the new
    /// version. Without a signed zip (or a writable app location) the core hands back the release page instead.
    @discardableResult
    func installUpdate() async -> UpdateResult {
        if updateInstallState == .installing { return .alreadyRunning }
        set(\.updateInstallState, .installing)
        updateProgress = nil
        do {
            let out = try await Core.shared.updateInstall()
            if out.action == "restart-manually" {
                // Installed, but the relaunch helper didn't start: not a failure.
                set(\.updateInstallState, .updated)
                set(\.updateProgress, nil)
                return .updatedManually
            }
            if out.action == "restart" {
                set(\.updateProgress, UpdateProgress(phase: "restarting", percent: 100))
                AppDelegate.quitNow()
                return .restarting
            }
            if let s = out.url, let u = URL(string: s) { NSWorkspace.shared.open(u) }
            set(\.updateInstallState, .idle)
            clearUpdateInfo()
            return .openedPage
        } catch {
            set(\.updateInstallState, .failed(error.localizedDescription))
            set(\.updateProgress, nil)
            return .failed(error.localizedDescription)
        }
    }

    /// The "Open release page" fallback after a failed install.
    func openReleasePage(_ url: String? = nil) {
        if let u = URL(string: url ?? updateInfo?.htmlUrl ?? Self.releasesPage) { NSWorkspace.shared.open(u) }
        resetUpdateInstall()
    }

    /// Short status line for an install in flight.
    var updateProgressText: String {
        if updateInstallState == .updated { return tr("Updated — quit and reopen DroidDock to finish.") }
        guard let p = updateProgress else { return tr("Downloading… {p}%", ["p": "0"]) }
        if updateInstallState == .updated { return tr("Updated — quit and reopen DroidDock to finish.") }
        switch p.phase {
        case "verifying": return tr("Verifying…")
        case "installing": return tr("Installing…")
        case "restarting": return tr("Restarting…")
        default: return tr("Downloading… {p}%", ["p": String((p.percent ?? 0).clampedInt)])
        }
    }

    // MARK: Events

    private static let eventLog = Logger(subsystem: "com.droiddock.mac", category: "events")

    private func decode<T: Decodable>(_ type: T.Type, _ ev: CoreEvent) -> T? {
        do { return try decoder.decode(T.self, from: ev.payload) }
        catch {
            dlog("event \(ev.name): decode \(T.self) failed: \(error)")
            // Release builds too: the event name and the expected type only, never the payload or the decoder's message.
            Self.eventLog.error("undecodable event \(ev.name, privacy: .public) as \(String(describing: T.self), privacy: .public)")
            return nil
        }
    }

    /// `@Observable` setters fire on every write, equal or not: periodic events that rarely change go through here.
    private func set<T: Equatable>(_ kp: ReferenceWritableKeyPath<AppModel, T>, _ v: T) {
        if self[keyPath: kp] != v { self[keyPath: kp] = v }
    }

    private func setTransfers(_ t: [TransferEntry]) {
        set(\.transfers, t)
        set(\.activeTransferCount, t.reduce(0) { $0 + ($1.isActive ? 1 : 0) })
    }

    private func setNotifications(_ n: [PhoneNotification]) {
        notifications = n
        set(\.hasNotifications, !n.isEmpty)
    }

    private func dropCallCards() {
        // The core posts the call banner under the fixed id "call", whatever the card's key is.
        NotificationService.shared.remove(id: "call"); BannerCenter.shared.dismiss(id: "call")
        let calls = notifications.filter { $0.type == "call" }
        guard !calls.isEmpty else { return }
        for c in calls { NotificationService.shared.remove(id: c.key); BannerCenter.shared.dismiss(id: c.key) }
        setNotifications(notifications.filter { $0.type != "call" })
    }

    /// Apps set to "Off everywhere" leave the list (and their delivered banners) as soon as the setting lands.
    private func dropHiddenNotifications() {
        guard let config, notifications.contains(where: { $0.type != "call" && NotifTier.current(for: $0.pkg, config: config) == .hidden })
        else { return }
        var kept: [PhoneNotification] = []
        for n in notifications {
            if n.type != "call", NotifTier.current(for: n.pkg, config: config) == .hidden {
                NotificationService.shared.remove(id: n.key)
            } else { kept.append(n) }
        }
        setNotifications(kept)
    }

    private func putNotification(_ n: PhoneNotification) {
        // The core already drops these; this covers a config that lands mid-flight.
        if n.type != "call", NotifTier.current(for: n.pkg, config: config) == .hidden { return }
        if let p = n.pkg, n.type != "call" { KnownNotifApps.record(pkg: p, name: n.app) }
        var list = notifications
        list.removeAll { $0.key == n.key }
        list.insert(n, at: 0)
        if list.count > 100 { list.removeLast(list.count - 100) }
        setNotifications(list)
        autoCopyCode(n)
    }

    /// The verification code in a notification, computed once per key + text (rows ask on every render).
    /// Nil for calls and for apps whose preview the user hid, so the list matches the masked banner.
    func otpCode(for n: PhoneNotification) -> String? {
        if n.type == "call" || n.isHiddenByAndroid { return nil }
        let sig = (n.title ?? "") + "\u{1}" + (n.text ?? "")
        let code: String?
        if let c = otpCache[n.key], c.sig == sig { code = c.code }
        else {
            code = OTPDetector.extract(title: n.title, text: n.text)
            if otpCache.count > 300 { otpCache.removeAll() }
            otpCache[n.key] = (sig, code)
        }
        guard let code else { return nil }
        if let p = n.pkg, config?.appNotif(p).preview == false { return nil }
        return code
    }

    /// Verification codes: copy the code of a LIVE notification, once per key + code. "Live" is judged by when the Mac
    /// received it: a burst of notifications (the backlog replayed when the link comes up) is never auto-copied, and the
    /// phone's own timestamp only has to be roughly right (10 min), so a slightly wrong phone clock does not block it.
    private func autoCopyCode(_ n: PhoneNotification) {
        let now = Date()
        otpRecv.append(now)
        otpRecv.removeAll { now.timeIntervalSince($0) > 3 }
        guard OTPPrefs.autoCopy, otpRecv.count <= 3, OTPPrefs.isLive(n.time, window: 600), let code = otpCode(for: n) else { return }
        let id = n.key + "|" + code
        guard !otpHandled.contains(id) else { return }
        otpHandled.insert(id)
        if otpHandled.count > 200 { otpHandled.removeAll(); otpHandled.insert(id) }
        SecretPasteboard.copySecret(code)
        toast(.ok, tr("Verification code copied"))
    }

    #if DEBUG || DD_BENCH
    /// Self-test only: one core event, as if the core had sent it.
    func debugHandle(_ ev: CoreEvent) { handle(ev) }
    #endif

    private func handle(_ ev: CoreEvent) {
        #if DEBUG
        if Self.traceLink, ev.name == "wifi-status" || ev.name == "link-quality" {
            FileHandle.standardError.write(Data("[trace \(Date().timeIntervalSince1970)] \(ev.name)\n".utf8))
        }
        #endif
        switch ev.name {
        case "config":
            if let c = decode(DroidConfig.self, ev) { receiveConfig(c) }
        case "pairing-changed":
            // The Mac's LAN addresses changed: re-read them for the QR and address rows.
            // The core also sends this when a busy port came free, which withdraws the warning.
            set(\.portInUseWarning, nil)
            Task { await refreshPairing() }
        case "wifi-status":
            guard let s = decode(WifiStatus.self, ev) else { return }
            let wasConnected = wifi.connected
            if s != wifi { DiagLog.shared.add("link: \(s.connected ? "connected" : "disconnected") transport=\(s.transport ?? "-") security=\(s.security ?? "-")") }
            set(\.wifi, s)
            if !s.connected {
                if wasConnected { armReconnectGrace() }
                set(\.media, nil); set(\.mediaArt, nil); set(\.activeCall, nil); set(\.deviceInfo, nil); set(\.linkQuality, nil)
                set(\.phoneLock, nil)
                CallLogStore.shared.reset()   // the call history is the phone's: gone with the link, never kept
                // A phone that drops mid-ring must not leave its "Incoming call" card (or banner) behind.
                dropCallCards()
                VirtualDisplayBars.shared.phoneDisconnected(adbDeviceAttached: devices.contains { $0.state == "device" })
            } else if !wasConnected {
                blockedPlain = nil
                dlog("phone connected: \(s.phoneName ?? "?")")
            }
        case "ble-status":
            if let b = decode(BleStatus.self, ev) { set(\.bleStatus, b) }
        case "wifi-event":
            let wifiEvent = decode(WifiEvent.self, ev)
            set(\.lastWifiEvent, wifiEvent)
            if let e = wifiEvent { DiagLog.shared.add("event[\(e.kind)]: \(e.key ?? "(untemplated)")") }
            if let e = wifiEvent, e.action == "allow-plain", let id = e.deviceId {
                blockedPlainEvent(deviceId: id, name: e.params?["name"] ?? tr("phone"))
            }
            // Two kinds of core message must reach the user wherever they are: a toast if the window is in
            // front, a floating banner otherwise. (Untagged wifi-events are log-only, as before.)
            if let e = wifiEvent, e.action == "port-in-use" {
                set(\.portInUseWarning, e.display)
                NotificationClickActions.shared.notify(.bad, e.display)
            } else if let e = wifiEvent, e.action == "notice" {
                NotificationClickActions.shared.notify(e.kind == "bad" ? .bad : .info, e.display)
            }
        case "open-url":
            // Continue browsing: a web link the phone sent (already checked by the core). Never opened unasked
            // unless the user turned that on.
            if let link = decode(IncomingLink.self, ev) { ContinueBrowsing.shared.received(link) }
        case "device-info":
            if let i = decode(AppDeviceInfo.self, ev) { set(\.deviceInfo, i) }
        case "phone-lock":
            set(\.phoneLock, decode(PhoneLockState.self, ev))
        case "link-quality":
            if var q = decode(LinkQuality.self, ev) {
                q.rttMs = q.rttMs.map { ($0 / 5).rounded() * 5 }   // 5 ms buckets: jitter must not publish
                set(\.linkQuality, q)
            } else { set(\.linkQuality, nil) }
        case "notification":
            guard let n = decode(PhoneNotification.self, ev) else { return }
            putNotification(n)
        case "notification-removed":
            struct K: Decodable { let key: String }
            if let k = decode(K.self, ev) {
                // Phone-side dismissal: keep the Mac's copy when dismissal sync is off for that app.
                // A live card (ride, download, timer) always leaves with its notification: a stale bar is wrong.
                let gone = notifications.first { $0.key == k.key }
                if gone?.isLive != true, !syncsDismissals(pkg: gone?.pkg) { return }
                setNotifications(notifications.filter { $0.key != k.key })
                NotificationService.shared.remove(id: k.key)
            }
        case "call":
            if let c = decode(IncomingCall.self, ev) { applyCall(c) }
        case "call-state":
            guard let s = decode(CallState.self, ev) else { return }
            set(\.callState, s)
            // adb only knows "off-hook", not dialing vs answered: a Mac-dialled call that adb sees
            // off-hook is live, so the pop-up shows the timer (End/Mute/Speaker fall back to adb).
            if s.state == "ACTIVE", var cur = activeCall, cur.state == "dialing" {
                cur.state = "active"
                set(\.activeCall, cur)
            }
            if s.state == "IDLE" {
                set(\.activeCall, nil)
                NotificationService.shared.remove(id: "call")   // the "Incoming call" banner must not outlive the call
                BannerCenter.shared.dismiss(id: "call")
            }
        case "vd-window":
            if let w = decode(VDWindowInfo.self, ev) { VirtualDisplayBars.shared.add(w) }
        case "vd-window-closed":
            if let c = decode(VDWindowClosed.self, ev) { VirtualDisplayBars.shared.remove(pid: c.pid) }
        case "mac-hud":
            if let h = decode(SystemHUD.Payload.self, ev) { SystemHUD.shared.show(h) }
        case "media":
            if let m = decode(MediaState.self, ev) { applyMedia(m) }
        case "sms-changed":
            smsRevision += 1
        case "transfers":
            if let t = decode([TransferEntry].self, ev) { setTransfers(t) }
        case "transfer-progress":
            guard let p = decode(TransferProgress.self, ev) else { return }
            if p.done { transferProgress[p.transferId] = nil }
            else if transferProgress[p.transferId] != p { transferProgress[p.transferId] = p }
            if p.dir == "phone", p.done {
                if let e = p.error { toast(.bad, tr("{name}: {error}", ["name": p.name, "error": FileFormat.errorText(e)])) }
                else { toast(.ok, tr("{name} saved to Downloads", ["name": p.name])) }
            }
        case "edit-sync":
            guard let e = decode(EditSync.self, ev) else { return }
            editSync[e.phonePath] = e.status == "synced" ? nil : e
            if e.status == "synced" { toast(.ok, tr("Synced back to phone")) }
            else if e.status == "pending", let err = e.error { toast(.bad, tr("Will retry sync — {error}", ["error": err])) }
        case "photosync-progress":
            set(\.photoSync, decode(PhotoSyncProgress.self, ev))
        case "devices":
            if let d = decode([AdbDevice].self, ev) { set(\.devices, d) }
        case "tools":
            if let t = decode(ToolsStatus.self, ev) { set(\.tools, t) }
        case "adb-qr-status":
            set(\.qrPair, decode(QrPairStatus.self, ev))
        case "quickshare-request":
            guard let r = decode(QuickShareRequest.self, ev) else { return }
            if quickShare != nil || NotificationService.shared.isRepeatAfterDecline(peer: r.peer) {
                // Already prompting, or the same device was just declined: decline quietly, no notification.
                Task { try? await Core.shared.quickshareRespond(id: r.id, accept: false) }
            } else { quickShare = r; quickShareAcceptedId = nil; quickShareProgress = nil; NotificationService.shared.quickShareRequested(r) }
        case "quickshare-auto-accepted":
            // The paired phone's own transfer, taken without a prompt (Settings › Files & Sharing › Quick Share): no
            // sheet, so say that it started. "Received n files" follows from `quickshare-received`, as a banner if
            // the window is closed: nothing else would show that files arrived.
            if let id = decode(QuickShareRejected.self, ev)?.id { quickShareAutoAccepted.insert(id) }
            NotificationClickActions.shared.notify(.info, tr("Receiving…"), windowOnly: true)
        case "quickshare-rejected":
            // Consent timeout or the sender gave up: the sheet and notification are stale.
            let id = decode(QuickShareRejected.self, ev)?.id
            _ = quickShareWasAuto(id)
            if quickShare != nil, quickShareEnded(id: id) { toast(.info, tr("Quick Share request expired")) }
        case "quickshare-progress":
            // Only the transfer the sheet is about: an automatic one may be running at the same time.
            if let p = decode(QuickShareProgress.self, ev), let cur = quickShare, p.id == cur.id { set(\.quickShareProgress, p) }
        case "quickshare-received":
            if let r = decode(QuickShareReceived.self, ev) {
                quickShareReceived = r.paths
                _ = quickShareEnded(id: r.id)
                let text = tn("Received {n} file", "Received {n} files", r.paths.count)
                if quickShareWasAuto(r.id) { NotificationClickActions.shared.notify(.ok, text) } else { toast(.ok, text) }
            }
        case "quickshare-error":
            if let e = decode(ErrorPayload.self, ev) {
                _ = quickShareEnded(id: e.id)
                let text = e.error ?? tr("Quick Share failed")
                if quickShareWasAuto(e.id) { NotificationClickActions.shared.notify(.bad, text) } else { toast(.bad, text) }
            }
        case "quickshare-devices":
            if let d = decode([QuickShareDevice].self, ev) { set(\.quickShareDevices, d) }
        case "quickshare-send-pin", "quickshare-send-waiting", "quickshare-send-progress",
             "quickshare-send-done", "quickshare-send-rejected", "quickshare-send-error":
            guard let p = decode(QuickShareSendEvent.self, ev) else { return }
            var s = quickShareSends[p.transferId] ?? QuickShareSend(transferId: p.transferId)
            switch ev.name {
            case "quickshare-send-pin": s.state = .pin; s.peer = p.peer; s.pin = p.pin
            case "quickshare-send-waiting": s.state = .waiting
            case "quickshare-send-progress": s.state = .sending; s.sent = p.sent ?? s.sent; s.total = p.total ?? s.total
            case "quickshare-send-done": s.state = .done; toast(.ok, tr("Sent with Quick Share"))
            case "quickshare-send-rejected": s.state = .rejected; toast(.bad, tr("Declined on the other device"))
            default: s.state = .failed; s.error = p.error; toast(.bad, p.error ?? tr("Quick Share failed"))
            }
            quickShareSends[p.transferId] = s
        case "phone-screenshot":
            if let s = decode(PhoneScreenshot.self, ev) {
                lastScreenshot = s
                toast(.ok, tr("Screenshot saved to Downloads"))
            }
        case "mirror-started":
            if let m = decode(MirrorStarted.self, ev) { mirror = m; mirrorError = nil; onMirrorStarted?(m) }
        case "mirror-stopped":
            mirror = nil; onMirrorStopped?()
        case "mirror-error":
            mirrorError = decode(ErrorPayload.self, ev)?.error
            onMirrorError?(mirrorError)
        case "camera-photo-saved", "camera-photo-error", "camera-lens-failed", "camera-switching", "camera-orientation", "camera-zoom-state":
            if let p = decode(CameraEventPayload.self, ev) { onCameraEvent?(ev.name, p) }
        case "mirror-control":
            onMirrorControlUnavailable?()
        case "mirror-window":
            if let op = decode(MirrorWindowOp.self, ev) { onMirrorWindow?(op.op) }
        case "audio-started":
            if let a = decode(AudioStarted.self, ev) { audio = a; audioError = nil; onAudioStarted?(a) }
        case "audio-stopped":
            audio = nil; onAudioStopped?()
        case "audio-error":
            audioError = decode(ErrorPayload.self, ev)?.error
            if let e = audioError { toast(.bad, tr("Phone audio: {e}", ["e": e])) }
        case "update-available":
            updateInfo = decode(UpdateInfo.self, ev)
            resetUpdateInstall()
        case "update-progress":
            set(\.updateProgress, decode(UpdateProgress.self, ev))
        case "automation":
            if let a = decode(AutomationEvent.self, ev) {
                lastAutomation = a
                dlog("automation: \(a.action)")
                onAutomation?(a)
            }
        case "menubar-title":
            menubarTitle = decode(MenubarTitle.self, ev)?.title
        case "native-notification":
            if let n = decode(NativeNotification.self, ev) { NotificationService.shared.post(n) }
        default:
            dlog("unhandled event: \(ev.name)")
        }
    }

    /// Whether `id` was accepted without a prompt. Asked once, when the transfer ends.
    private func quickShareWasAuto(_ id: Int?) -> Bool { id.map { quickShareAutoAccepted.remove($0) != nil } ?? false }

    /// Mirrors App.tsx: ringing adds a call card, active swaps controls, idle clears.
    private func applyCall(_ c: IncomingCall) {
        if c.state != "dialing" { dialExpiry?.cancel(); dialExpiry = nil }
        switch c.state {
        case "ringing":
            let item = PhoneNotification(
                key: c.key ?? "call-incoming", app: c.app ?? "Phone",
                title: c.callerName ?? c.callerNumber ?? tr("Unknown caller"),
                text: c.app.map { tr("{app} call", ["app": $0]) }
                    ?? ((c.callerNumber != nil && c.callerName != nil) ? c.callerNumber : tr("Incoming call on your phone")),
                replyable: false, time: Date().timeIntervalSince1970 * 1000, type: "call")
            putNotification(item)
            set(\.activeCall, c)
        case "dialing":
            // The core announces a Mac-placed call at once; the phone's own events may already have
            // reported it live, which must not be rolled back to "Calling…".
            if let cur = activeCall, cur.state == "active" { return }
            dropCallCards()
            set(\.activeCall, c)
            expireUnconfirmedDial(c)
        case "active":
            // Answered: the call module/pop-up takes over, so the "Incoming call" card goes.
            dropCallCards()
            set(\.activeCall, c)
        default:
            // Ended. A call that was only ever ringing was missed: keep one card saying so; otherwise drop it.
            if let cur = activeCall, cur.state == "ringing" {
                let key = cur.key ?? "call-incoming"
                if var card = notifications.first(where: { $0.key == key && $0.type == "call" }) {
                    card.text = tr("Missed call")
                    putNotification(card)
                }
            } else {
                dropCallCards()
            }
            if let cur = activeCall, ["ringing", "dialing", "active"].contains(cur.state) { set(\.activeCall, nil) }
            CallLogStore.shared.callEnded()   // the call just finished is now the newest entry of the history
        }
    }

    /// A dial that nothing ever confirms (the phone only opened its dialer, the link dropped, an
    /// old phone app) would leave "Calling…" up forever: Android reports off-hook within a few
    /// seconds of dialling, so a call still "dialing" after 20 s never started.
    private func expireUnconfirmedDial(_ c: IncomingCall) {
        dialExpiry?.cancel()
        dialExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            // Cancelled when any later call event arrives, so an old dial's timer can never close a redial.
            guard !Task.isCancelled, let self, let cur = self.activeCall, cur.state == "dialing" else { return }
            self.set(\.activeCall, nil)
        }
    }
    @ObservationIgnored private var dialExpiry: Task<Void, Never>?

    /// `art` rides only on track changes: keep the cached image unless the payload says otherwise.
    private func applyMedia(_ m: MediaState?) {
        guard let m else { media = nil; mediaArt = nil; return }
        if m.artKeyPresent { set(\.mediaArt, m.art) }
        if !m.active { set(\.mediaArt, nil) }
        set(\.media, m)
    }
}

/// Breadcrumbs in the unified log (`log show --predicate 'subsystem == "com.droiddock.mac" AND category == "nav"'`):
/// screen changes, layout switches and window resizes, so a crash report can be matched to what the user just did.
/// Never logs content, only destination/layout names and sizes.
import OSLog
enum NavTrail {
    private static let logger = Logger(subsystem: "com.droiddock.mac", category: "nav")
    static func log(_ message: String) { logger.notice("\(message, privacy: .public)") }
}

extension AppModel {
    /// Clears the Quick Share prompt when `id` is the current request. Returns whether it cleared anything.
    /// An event for another request leaves it alone, and so does one with no id: that connection ended before it
    /// asked for anything, so it cannot be the one being asked about.
    @discardableResult
    func quickShareEnded(id: Int?) -> Bool {
        guard let cur = quickShare, id == cur.id else { return false }
        quickShare = nil; quickShareAcceptedId = nil; quickShareProgress = nil
        NotificationService.shared.quickShareResolved(id: cur.id)
        return true
    }
}
