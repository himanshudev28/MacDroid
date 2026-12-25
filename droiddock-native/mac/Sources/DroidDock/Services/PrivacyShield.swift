import AppKit
import CoreGraphics
import Observation

/// Hides what a phone notification says while other people may be able to see this Mac's screen.
///
/// Three signals, in decreasing order of how far they can be trusted:
/// - **Locked**: `CGSSessionScreenIsLocked` in the session dictionary, plus the lock / unlock distributed
///   notifications (public, reliable).
/// - **Mirrored**: a display in a mirror set (`CGDisplayIsInMirrorSet`: AirPlay mirroring, a projector that
///   duplicates the built-in display). Public and reliable. An *extended* second display is not mirroring.
/// - **Watched**: `CGSIsScreenWatcherPresent`, a private window-server call looked up by name at run time. It
///   resolves on macOS 14 and 15 and reports remote screen-sharing sessions; whether it also reports every
///   screen recorder is not documented, so this one is best effort. If the symbol is ever missing the signal
///   simply reads "no".
///
/// While any of them is true (and the setting is on) a banner for a phone notification shows the app's icon and
/// name and the word "Notification" (a call: "Incoming call"), with no reply field and no code to copy. The call
/// pop-up says "Incoming call" / "In call" and no more. The full text is still in DroidDock's own Notifications list.
/// The floating banner and the call pop-up are also excluded from screen capture as a backstop, for the recorder this
/// cannot see.
///
/// What is already up when it starts: DroidDock's own banners are taken down, the call pop-up changes its text, and
/// notifications handed to macOS (an alert that stays on screen, Notification Center) are replaced by a copy without
/// their text. That last step is for mirroring and sharing only: on the lock screen macOS has its own setting for it
/// ("Show previews"), and replacing them on every lock would empty Notification Center of its text each time.
@MainActor @Observable
final class PrivacyShield {
    static let shared = PrivacyShield()

    /// `droiddock.notif.hideWhenLockedOrShared`, on unless the user turned it off.
    nonisolated static let enabledKey = "droiddock.notif.hideWhenLockedOrShared"
    nonisolated static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    struct Reasons: OptionSet, Sendable {
        let rawValue: Int
        static let locked = Reasons(rawValue: 1)
        static let mirrored = Reasons(rawValue: 2)
        static let watched = Reasons(rawValue: 4)
    }

    /// The signals as last read (for Settings, which shows why content is hidden right now).
    private(set) var reasons: Reasons = []
    /// True while the setting is on and somebody else may be looking.
    var isSensitive: Bool { Self.enabled && !reasons.isEmpty }

    @ObservationIgnored private var started = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var poll: Task<Void, Never>?
    /// Ids of banners that went up with their content showing: the ones to take down if the screen is locked or
    /// starts being shared while they are still up.
    @ObservationIgnored private var contentBanners: [String: Date] = [:]

    private init() {}

    // MARK: Reading the signals (any thread, nothing cached)

    nonisolated static var isLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? Int) == 1)
    }

    nonisolated static var isMirrored: Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsInMirrorSet($0) != 0 }
    }

    /// The private call, resolved once. Nil (and so "not watched") if this macOS does not have it.
    private nonisolated static let screenWatcherPresent: (@convention(c) () -> Bool)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSIsScreenWatcherPresent") else { return nil }   // RTLD_DEFAULT
        return unsafeBitCast(sym, to: (@convention(c) () -> Bool).self)
    }()
    /// Whether the best-effort signal exists on this Mac at all (shown in diagnostics).
    nonisolated static var canDetectWatchers: Bool { screenWatcherPresent != nil }
    nonisolated static var isWatched: Bool { screenWatcherPresent?() ?? false }

    nonisolated static func current() -> Reasons {
        var r: Reasons = []
        if isLocked { r.insert(.locked) }
        if isMirrored { r.insert(.mirrored) }
        if isWatched { r.insert(.watched) }
        #if DEBUG
        // QA: DD_PRIVACY_FORCE=locked|mirrored|watched pretends, so the redacted banner can be looked at.
        switch ProcessInfo.processInfo.environment["DD_PRIVACY_FORCE"] {
        case "locked": r.insert(.locked)
        case "mirrored": r.insert(.mirrored)
        case "watched": r.insert(.watched)
        default: break
        }
        #endif
        return r
    }

    /// True right now, read fresh. Safe from any thread.
    nonisolated static var sensitiveNow: Bool { enabled && !current().isEmpty }

    // MARK: Redaction

    /// What may be shown for `n` right now. Only notifications mirrored from the phone, and calls, are touched:
    /// the Mac's own banners (low battery, a finished transfer) carry nothing private.
    nonisolated static func redact(_ n: NativeNotification) -> NativeNotification {
        let sensitive = sensitiveNow
        // Going up with its content showing: remembered, so it can be taken down if the screen is locked or shared
        // while it is still up.
        if !sensitive, carriesPhoneContent(n) { Task { @MainActor in shared.noteContentBanner(n.id) } }
        return redact(n, sensitive: sensitive)
    }

    nonisolated static func carriesPhoneContent(_ n: NativeNotification) -> Bool { n.id == "call" || n.phoneApp != nil }

    /// The rule itself, with the state passed in.
    nonisolated static func redact(_ n: NativeNotification, sensitive: Bool) -> NativeNotification {
        let isCall = n.id == "call"
        guard sensitive, carriesPhoneContent(n) else { return n }
        var m = n
        if isCall {
            m.title = tr("Incoming call")
            m.body = ""
        } else {
            m.title = (n.phoneApp?.isEmpty == false) ? n.phoneApp! : tr("Phone")
            m.body = tr("Notification")
        }
        m.replyKey = nil      // no reply field
        m.hidePreview = nil
        m.redacted = true     // and no "Copy code": the banner and the system notification both check this
        return m
    }

    /// Screen capture of the floating banner window: excluded while the setting is on.
    nonisolated static var bannerSharingType: NSWindow.SharingType {
        #if DEBUG
        // Debug builds screenshot their own banners for QA; opt in to the backstop with DD_PRIVACY_BACKSTOP=1.
        if ProcessInfo.processInfo.environment["DD_PRIVACY_BACKSTOP"] != "1" { return .readOnly }
        #endif
        return enabled ? .none : .readOnly
    }

    // MARK: Watching for changes

    /// Idempotent; called once at launch. Event-driven: nothing here runs on a timer unless a banner or a call is up.
    func start() {
        guard !started else { return }
        started = true
        let dnc = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(dnc.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lockChanged(locked) }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        refresh()
    }

    /// Re-reads every signal. Cheap; also called when Settings shows the row.
    func refresh() {
        apply(Self.current())
    }

    private func lockChanged(_ locked: Bool) {
        // The notification is the truth here: the session dictionary can lag it by a moment.
        var r = Self.current()
        if locked { r.insert(.locked) } else { r.remove(.locked) }
        apply(r)
        if !locked { ContinueBrowsing.shared.macUnlocked() }   // a link that came in meanwhile is offered now
    }

    private func apply(_ r: Reasons) {
        let wasSensitive = isSensitive
        let wasShown = !reasons.isDisjoint(with: Self.shownToOthers)
        if reasons != r { reasons = r }
        if isSensitive, !wasSensitive { takeDownContentBanners() }
        if Self.enabled, !wasShown, !r.isDisjoint(with: Self.shownToOthers) { NotificationService.shared.redactDelivered() }
    }
    private static let shownToOthers: Reasons = [.mirrored, .watched]

    /// The last look at `n`, at the moment it goes on screen. `redact(_:)` ran when it arrived, but fetching its icon
    /// and asking macOS for permission come in between, and the Mac may have been locked or mirrored meanwhile.
    /// Never brings back what was already hidden.
    func redactForDisplay(_ n: NativeNotification) -> NativeNotification {
        // `reasons` for the lock too: its notification can arrive before the session dictionary changes.
        let sensitive = Self.sensitiveNow || (Self.enabled && reasons.contains(.locked))
        if !sensitive, Self.carriesPhoneContent(n) { noteContentBanner(n.id) }
        return Self.redact(n, sensitive: sensitive)
    }

    private func noteContentBanner(_ id: String) {
        let now = Date()
        contentBanners = contentBanners.filter { now.timeIntervalSince($0.value) < 120 }
        contentBanners[id] = now
        startPolling()
    }

    /// A banner that went up while nobody was watching must come down the moment somebody is.
    private func takeDownContentBanners() {
        guard Self.enabled else { return }
        for id in contentBanners.keys { BannerCenter.shared.dismiss(id: id, animated: false) }
        contentBanners.removeAll()
    }

    /// The call pop-up is about to show and changes its text by itself; it only needs the signals kept current.
    func watchWhileVisible() { startPolling() }

    private var bannerVisible: Bool { NSApp.windows.contains { ($0 is BannerPanel || $0 is CallPanel) && $0.isVisible } }

    /// Watchers have no notification to wait for (and mirroring is worth a second look), so they are polled, but only
    /// while a banner with content or the call pop-up is actually on screen (every 5 s; a banner is gone in a few
    /// seconds, the pop-up stays for the call).
    private func startPolling() {
        guard poll == nil, Self.enabled else { return }
        poll = Task { @MainActor [weak self] in
            // The banner is posted after a short icon fetch: give it a moment to appear before the first look.
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled, let self, self.bannerVisible {
                self.refresh()
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
            }
            self?.poll = nil
        }
    }

    /// One line for Settings: why content is hidden at this moment, or nil when it is not.
    var statusText: String? {
        guard isSensitive else { return nil }
        if reasons.contains(.locked) { return tr("Hidden now: this Mac is locked.") }
        if reasons.contains(.mirrored) { return tr("Hidden now: the screen is being mirrored.") }
        return tr("Hidden now: the screen is being shared or recorded.")
    }
}
