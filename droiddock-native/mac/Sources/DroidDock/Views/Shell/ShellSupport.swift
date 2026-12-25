import AppKit
import CoreImage
import Observation
import SwiftUI

// MARK: - QR

/// Crisp pairing QR: CoreImage generator, integer nearest-neighbour upscale (no blur when the card scales it).
enum PairingQR {
    static func image(for text: String, module: CGFloat = 8) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage else { return nil }
        let scaled = out.samplingNearest().transformed(by: CGAffineTransform(scaleX: module, y: module))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

func shellDataBytes(_ s: String) -> Data? {
    guard let payload = s.split(separator: ",", maxSplits: 1).last else { return nil }
    return Data(base64Encoded: String(payload), options: .ignoreUnknownCharacters)
}

/// "2m", "3h", "Yesterday" style stamp for a millisecond epoch. One format for the whole app: Home and the menu bar
/// panel used to say "24 Dec" for the notification the Inbox called "Yesterday".
extension AppModel {
    /// The linked phone's lock screen for `PhoneLockGlyph`; nil while no phone is linked or it has not said (an older
    /// phone app), so nothing is drawn rather than a guess.
    var lockGlyph: DDPhoneLock? {
        #if DEBUG
        // QA: `DD_FAKE_LOCK=locked|off|unlocked` shows the glyph on the demo phone, which reports no lock state.
        if isConnected, let fake = ProcessInfo.processInfo.environment["DD_FAKE_LOCK"] {
            return fake == "unlocked" ? .unlocked : (fake == "off" ? .lockedScreenOff : .locked)
        }
        #endif
        guard isConnected, let lock = phoneLock else { return nil }
        if !lock.locked { return .unlocked }
        return lock.screenOn == false ? .lockedScreenOff : .locked
    }
}

func shellRelativeTime(_ ms: Double?) -> String? { InboxTime.short(ms) }

func shellBytes(_ v: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(v), countStyle: .file) }

// MARK: - Shell state (card assets, recents, call timer)

/// Everything the phone card needs that is not already in `AppModel`: wallpaper (+ tint, computed once),
/// pairing QR, album art, recent apps and their icons, the ring toggle and the call timer.
@Observable @MainActor
final class ShellState {
    static let shared = ShellState()
    static let recentsKey = "droiddock.recentApps"

    private(set) var wallpaper: NSImage?
    private(set) var tint: Color?
    private(set) var qr: NSImage?
    private(set) var artwork: NSImage?
    private(set) var recents: [String] = []
    private(set) var appNames: [String: String] = [:]
    private(set) var appIcons: [String: NSImage] = [:]
    private(set) var callStart: Date?
    var ringing = false
    /// User tapped "Pair a phone" on an offline card.
    var forcePairing = false {
        didSet {
            // "Pair a phone" must show the QR in every layout: bring the phone card back if it is hidden or collapsed.
            guard forcePairing, !oldValue else { return }
            let l = ShellChrome.currentLayout
            // Minimal: the Dashboard shows the QR (it has no card beside it); opening the popover too showed it twice.
            if l == .minimal { return }
            ShellChrome.shared.setPhoneHidden(l, false)
            if ShellChrome.hasRail(l) { ShellChrome.shared.setCollapsed(l, false) }
        }
    }

    @ObservationIgnored private var started = false
    @ObservationIgnored private var qrURL: String?
    @ObservationIgnored private var artSrc: String?
    @ObservationIgnored private var wasConnected = false
    /// The phone whose data is on screen (last connected phone's name), and a counter that bumps when it changes.
    /// Late replies and other caches (the command bar) compare against `phoneEpoch` to drop a previous phone's data.
    @ObservationIgnored private var phoneName: String?
    @ObservationIgnored private(set) var phoneEpoch = 0
    private static let legacyRecentsMovedKey = "droiddock.recentApps.moved"
    private static func recentsKeyFor(_ phone: String?) -> String { phone.map { recentsKey + "." + $0 } ?? recentsKey }

    func start() {
        guard !started else { return }
        started = true
        recents = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        track()
    }

    private func track() {
        let m = AppModel.shared
        withObservationTracking {
            _ = m.isConnected; _ = m.wifi.phoneName; _ = m.mediaArt; _ = m.activeCall?.state; _ = m.pairing?.url
        } onChange: { [weak self] in
            Task { @MainActor in self?.sync(); self?.track() }
        }
        sync()
    }

    private func sync() {
        let m = AppModel.shared
        if let url = m.pairing?.url, url != qrURL { qrURL = url; qr = PairingQR.image(for: url) }
        if m.mediaArt != artSrc {
            artSrc = m.mediaArt
            if let src = m.mediaArt {
                Task { [weak self] in
                    let img = await ImageCache.shared.image(fromDataURL: src, maxPixel: 600)
                    guard let self, self.artSrc == src else { return }
                    self.artwork = img
                }
            } else { artwork = nil }
        }
        // The timer starts when the call is answered ("active"), not while an outgoing call is still dialing.
        let live = m.activeCall?.state == "active"
        if live { if callStart == nil { callStart = Date() } } else { callStart = nil }
        if m.isConnected != wasConnected {
            wasConnected = m.isConnected
            if m.isConnected { forcePairing = false; adoptPhone(m.wifi.phoneName); loadPhoneAssets() }
            else { wallpaper = nil; tint = nil; ringing = false; appNames = [:]; appIcons = [:] }
        } else if m.isConnected, let n = m.wifi.phoneName, n != phoneName {
            // Switched straight to another phone, or the name arrived after the connect.
            let changed = phoneName != nil
            adoptPhone(n)
            if changed { loadPhoneAssets() }
        }
    }

    /// Makes `name` the phone on screen. A different phone than before drops everything that belonged to the old one.
    private func adoptPhone(_ name: String?) {
        guard let name, name != phoneName else { return }
        let previous = phoneName
        phoneName = name
        if previous != nil {
            phoneEpoch += 1
            wallpaper = nil; tint = nil; appNames = [:]; appIcons = [:]
            artSrc = nil; artwork = nil
        }
        // Recents are kept per phone. The one list from before this was per phone goes to the first phone seen.
        let d = UserDefaults.standard
        if let own = d.stringArray(forKey: Self.recentsKeyFor( name)) { recents = own }
        else if previous == nil, !d.bool(forKey: Self.legacyRecentsMovedKey) {
            d.set(true, forKey: Self.legacyRecentsMovedKey)
            recents = d.stringArray(forKey: Self.recentsKey) ?? []
            d.set(recents, forKey: Self.recentsKeyFor( name))
        } else { recents = [] }
    }

    private func loadPhoneAssets() {
        let epoch = phoneEpoch
        Task {
            if let s = try? await Core.shared.wallpaperGet(), let img = await ImageCache.shared.image(fromDataURL: s, maxPixel: 900) {
                // A late reply for the previous phone (or after a disconnect) must not land on this one.
                guard wasConnected, epoch == phoneEpoch else { return }
                wallpaper = img
                tint = img.ddAverageColor()
            }
        }
        Task {
            if let apps = try? await Core.shared.appsList(), epoch == phoneEpoch, wasConnected {
                appNames = Dictionary(apps.map { ($0.pkg, $0.label) }, uniquingKeysWith: { a, _ in a })
            }
        }
        for pkg in recents { loadIcon(pkg) }
    }

    /// The phone was forgotten (Devices / Settings): nothing about its apps or recents should linger.
    func forgetPhone() {
        let d = UserDefaults.standard
        d.removeObject(forKey: Self.recentsKey)
        d.removeObject(forKey: Self.recentsKeyFor(phoneName))
        recents = []; appNames = [:]; appIcons = [:]
        phoneName = nil
        phoneEpoch += 1
    }

    /// Main window closed to the menu bar: drop everything only the window needs (reloaded on reopen).
    func purgeWindowAssets() {
        wallpaper = nil; tint = nil; appIcons = [:]
        ImageCache.shared.purge()
    }
    /// Window shown again: bring back what `purgeWindowAssets` dropped.
    func restoreWindowAssets() {
        if wasConnected, wallpaper == nil { loadPhoneAssets() }
    }

    private func loadIcon(_ pkg: String) {
        guard appIcons[pkg] == nil else { return }
        let epoch = phoneEpoch
        Task { if let img = await PhoneIconStore.shared.load(pkg), epoch == phoneEpoch { appIcons[pkg] = img } }
    }

    // Recents (Mac-side list of apps launched from here, as in the old app).
    func recordRecent(_ pkg: String) {
        recents = ([pkg] + recents.filter { $0 != pkg }).prefix(8).map { $0 }
        // No phone adopted (e.g. right after Forget phone): keep it in memory only, never under the shared legacy key.
        if phoneName != nil { UserDefaults.standard.set(recents, forKey: Self.recentsKeyFor(phoneName)) }
        loadIcon(pkg)
    }
    func removeRecent(_ pkg: String) {
        recents.removeAll { $0 == pkg }
        if phoneName != nil { UserDefaults.standard.set(recents, forKey: Self.recentsKeyFor(phoneName)) }
    }
    func recentApps() -> [DDRecentApp] {
        recents.prefix(5).map { pkg in
            DDRecentApp(id: pkg, name: appNames[pkg] ?? (pkg.split(separator: ".").last.map(String.init) ?? pkg),
                        icon: appIcons[pkg])
        }
    }

    /// When the phone last reported a media state. `positionAsOf` must be that moment, not "now": a stamp taken on every
    /// call reset the progress bar whenever any view re-evaluated, so it never advanced.
    @ObservationIgnored private var mediaStamp = (state: MediaState?.none, at: Date())

    func nowPlaying(_ m: AppModel) -> DDNowPlaying? {
        guard let md = m.media, md.active else { return nil }
        if mediaStamp.state != md { mediaStamp = (md, Date()) }
        return DDNowPlaying(title: md.title ?? tr("Unknown track"), artist: md.artist, app: md.app,
                            isPlaying: md.playing ?? false, position: max(0, (md.pos ?? 0) / 1000),
                            duration: max(0, (md.dur ?? 0) / 1000), positionAsOf: mediaStamp.at,
                            artwork: artwork, trackKey: md.trackKey)
    }
}

// MARK: - Actions shared by the card, dashboard, menu bar, Dock menu, hotkeys and the Phone menu

@MainActor
enum ShellActions {
    private static var model: AppModel { AppModel.shared }

    static func requireLink() -> Bool {
        if model.isConnected { return true }
        model.toast(.info, tr("No phone linked"))
        return false
    }

    static func pickAndSend() {
        guard requireLink() else { return }
        Task {
            let urls = await FilePicker.open(multiple: true, title: tr("Send to phone"), prompt: tr("Send"))
            sendFiles(urls)
        }
    }

    static func sendFiles(_ urls: [URL]) {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty, requireLink() else { return }
        Task {
            var sent = 0
            for u in files {
                do { try await Core.shared.fsPush(localPath: u.path, dest: "/sdcard/Download"); sent += 1 }
                catch { model.toast(.bad, tr("{name}: {error}", ["name": u.lastPathComponent, "error": FileFormat.errorText(error.localizedDescription)])) }
            }
            if sent == 1 { model.toast(.ok, tr("Sent {name} to Downloads", ["name": files[0].lastPathComponent])) }
            else if sent > 1 { model.toast(.ok, tn("Sent {n} file to Downloads", "Sent {n} files to Downloads", sent)) }
        }
    }

    static func screenshot() {
        guard requireLink() else { return }
        Task { do { _ = try await Core.shared.phoneScreenshot() } catch { model.toast(.bad, error.localizedDescription) } }
    }

    static func toggleRing() {
        guard requireLink() else { return }
        let next = !ShellState.shared.ringing
        Task {
            do {
                ShellState.shared.ringing = try await Core.shared.ringPhone(on: next)
                if ShellState.shared.ringing { model.toast(.info, tr("Ringing your phone. It stops by itself after a minute.")) }
            } catch { model.toast(.bad, error.localizedDescription) }
        }
    }

    static func pushClipboard() {
        guard requireLink() else { return }
        Task {
            do { try await Core.shared.clipboardPushNow(); model.toast(.ok, tr("Clipboard sent to phone")) }
            catch { model.toast(.bad, error.localizedDescription) }
        }
    }

    static func toggleMirror(source: String = "screen") {
        if model.mirror != nil || MirrorSession.shared.isActive { MirrorSession.shared.stop(); return }
        guard requireLink() else { return }
        Task { await MirrorSession.shared.start(source: source) }
    }

    static func togglePause() {
        let until: Double? = model.isPaused ? nil : (Date().timeIntervalSince1970 + 3600) * 1000
        Task { do { try await Core.shared.pauseSet(until: until) } catch { model.toast(.bad, error.localizedDescription) } }
    }

    static func media(_ c: DDMediaCommand) {
        Task {
            do {
                switch c {
                case .previous: try await Core.shared.mediaCmd("prev")
                case .next: try await Core.shared.mediaCmd("next")
                case .playPause: try await Core.shared.mediaCmd(model.media?.playing == true ? "pause" : "play")
                case .seek(let s): try await Core.shared.mediaCmd("seek", value: (s * 1000).rounded())
                }
            } catch { model.toast(.bad, error.localizedDescription) }
        }
    }

    static func launchApp(_ pkg: String) {
        guard requireLink() else { return }
        ShellState.shared.recordRecent(pkg)
        Task { do { try await Core.shared.appLaunch(pkg: pkg) } catch { model.toast(.bad, error.localizedDescription) } }
    }

    static func openUpdate() {
        Task {
            switch await model.installUpdate() {
            case .failed(let m): model.toast(.bad, m.isEmpty ? tr("Update failed") : m)
            case .updatedManually: model.toast(.ok, tr("Updated — quit and reopen DroidDock to finish."))
            default: break
            }
        }
    }

    static func showSettings() {
        model.selection = .settings
        WindowControl.showMain()
    }
}

extension Core {
    /// `menubar_opened`: the panel is visible, so the core can refresh the title and phone data.
    func menubarOpened() async throws { try await invoke("menubar_opened") }
}

// MARK: - Automation (`droiddock://`)

@MainActor
enum ShellRouter {
    static func install() {
        ShellState.shared.start()
        AppModel.shared.onAutomation = { handle($0) }
        #if DEBUG
        DebugPanelWindow.showIfRequested()
        if let d = ProcessInfo.processInfo.environment["DD_START_DEST"].flatMap({ Destination(rawValue: $0) }) { AppModel.shared.selection = d }
        #endif
    }

    static func handle(_ a: AutomationEvent, confirmed: Bool = false) {
        // State-changing routes (the core sets `confirm`) ask first, without blocking event handling.
        if a.confirm == true, !confirmed {
            Task { @MainActor in
                if await URLRouteGuard.confirm(action: a.action, pkg: a.pkg) { handle(a, confirmed: true) }
            }
            return
        }
        let model = AppModel.shared
        let serial = model.devices.first { $0.state == "device" }?.serial
        switch a.action {
        case "commandbar":
            CommandBarController.shared.show()
        case "open":
            WindowControl.showMain()
        case "mirror":
            // Navigate only (core/src/automation.rs): any web page can fire `droiddock://mirror`, it carries no `confirm`,
            // and the Wi-Fi capture needs a consent tap on the phone. Starting it here made a link pop a capture request
            // with no visible cause; the Mirror tab explains it and has the Start button.
            model.selection = .mirror
        case "mirror-adb":
            guard let serial else { model.toast(.info, tr("Connect the phone over ADB to mirror this way")); return }
            Task { do { try await Core.shared.adbMirror(serial: serial) } catch { model.toast(.bad, error.localizedDescription) } }
        case "desktop":
            guard let serial else { model.toast(.info, tr("Connect the phone over ADB to use desktop mode")); return }
            Task { do { try await Core.shared.adbDesktop(serial: serial) } catch { model.toast(.bad, error.localizedDescription) } }
        case "app":
            guard let pkg = a.pkg else { return }
            if model.config?.openAppsOnMac == true, let serial {
                ShellState.shared.recordRecent(pkg)
                Task { do { try await Core.shared.adbMirrorApp(serial: serial, package: pkg, newDisplay: false) }
                       catch { model.toast(.bad, error.localizedDescription) } }
            } else { ShellActions.launchApp(pkg) }
        case "clipboard-push":
            ShellActions.pushClipboard()
        default:
            dlog("automation: unhandled \(a.action)")
        }
    }
}

#if DEBUG
/// `DD_SHOW_PANEL=1`: hosts the menu-bar panel in a plain window so it can be screenshotted without the status item.
@MainActor
enum DebugPanelWindow {
    static var window: NSWindow?
    static func showIfRequested() {
        guard ProcessInfo.processInfo.environment["DD_SHOW_PANEL"] != nil else { return }
        let host = NSHostingController(rootView: MenuBarPanel().environment(AppModel.shared).ddAppearance(AppearanceSettings.shared))
        let w = NSWindow(contentViewController: host)
        w.title = "panel"; w.styleMask = [.titled, .closable]
        w.setFrameOrigin(NSPoint(x: 60, y: 200)); w.makeKeyAndOrderFront(nil)
        window = w
    }
}
#endif

// MARK: - Shared shell pieces

extension View {
    /// Keeps the window title set (Mission Control, Window menu and VoiceOver read it) but draws no title text, for layouts
    /// whose toolbar tabs are the title. macOS 15 can remove the title item; macOS 14 falls back to an empty visible title.
    @ViewBuilder func hidesWindowTitle(_ title: String) -> some View {
        if #available(macOS 15, *) {
            self.navigationTitle(title).toolbar(removing: .title)
        } else {
            self.navigationTitle("")
        }
    }

    /// Visible, inline, left-aligned title (like Finder and Mail) with the phone's name as the subtitle.
    func inlineTitle(_ title: String, subtitle: String) -> some View {
        self.navigationTitle(title).navigationSubtitle(subtitle).toolbarTitleDisplayMode(.inline)
    }
}

/// Trailing "More" menu: every destination a layout's tabs or footer don't show, so nothing is out of reach (also when the
/// phone panel is hidden). The glyph turns into the open destination's icon, tinted, while one of them is open.
struct ShellMoreMenu: View {
    let destinations: [Destination]
    @Environment(AppModel.self) private var model

    private var inMenu: Bool { destinations.contains(model.selection) }

    var body: some View {
        Menu {
            ForEach(destinations) { d in
                Button { withDDPointerAnimation(Motion.screen) { model.selection = d } } label: {
                    if let k = d.shortcutKey { Label("\(d.title)  ⌘\(k)", systemImage: d.symbol) }
                    else { Label(d.title, systemImage: d.symbol) }
                }
            }
        } label: {
            let label = Label(tr("More"), systemImage: inMenu ? model.selection.symbol : "ellipsis.circle")
                .symbolRenderingMode(.monochrome)
            // Untinted unless it stands for the open screen, so the toolbar draws it like the buttons beside it.
            if inMenu { label.foregroundStyle(Color.accentColor) } else { label }
        }
        .menuIndicator(.hidden)
        .help(inMenu ? model.selection.title : tr("More"))
    }
}

/// Toolbar toggle for the phone panel (Classic's inspector, Grouped's header row). Same switch as View › Hide Phone (⌥⌘S).
struct PhonePanelToggle: View {
    let layout: AppLayout
    /// Classic shows the *effective* state: when the window is too narrow the panel auto-hides, and a toggle still showing
    /// "on" made the first click do nothing. While it can't fit, the toggle is disabled instead. Grouped's header has no
    /// width of its own, so there it is simply the preference.
    var effective = true
    @State private var chrome = ShellChrome.shared

    var body: some View {
        Toggle(isOn: Binding(get: { effective ? !chrome.effectivePhoneHidden(layout) : !chrome.isPhoneHidden(layout) },
                             set: { chrome.setPhoneHidden(layout, !$0) })) {
            // Monochrome: a toolbar draws `iphone` with a filled screen by default, beside outline icons.
            Label(tr("Phone panel"), systemImage: "iphone").symbolRenderingMode(.monochrome)
        }
        .toggleStyle(.button)
        .disabled(effective && !chrome.phoneFits(layout))
        .help("\(tr("Phone panel"))  ⌥⌘S")
    }
}

extension View {
    /// A shell's own toolbar button, placed after the screen's: always the last one (before search), so it stays put from
    /// screen to screen. In an overlay because toolbar items collect in view order: declared on the screen's ancestors, or
    /// behind it, they come *before* the screen's own.
    func trailingToolbarItem<V: View>(shown: Bool = true, @ViewBuilder _ item: @escaping () -> V) -> some View {
        overlay(alignment: .topLeading) {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                .toolbar { if shown { ToolbarItem(placement: .automatic, content: item) } }
        }
    }
}

extension AppModel {
    /// Window subtitle: the phone's name, or "Not connected". Never the app name.
    var shellSubtitle: String { isConnected ? (phoneName ?? "") : tr("Not connected") }
}

// MARK: - Bars over split panes

extension EnvironmentValues {
    /// Height of a bar floating over the bottom of the screen (Minimal's dock), 0 in the other layouts. `HSplitView`
    /// hosts its panes apart and drops the safe area, so they have to be told.
    var splitPaneBottomInset: CGFloat {
        get { self[SplitPaneBottomInsetKey.self] }
        set { self[SplitPaneBottomInsetKey.self] = newValue }
    }
}

private struct SplitPaneBottomInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension View {
    /// For a pane of an `HSplitView`: keeps its last rows (and a composer) clear of the shell's bottom bar.
    func splitPaneInset() -> some View { modifier(SplitPaneInset()) }
}

private struct SplitPaneInset: ViewModifier {
    @Environment(\.splitPaneBottomInset) private var inset
    func body(content: Content) -> some View { content.safeAreaPadding(.bottom, inset) }
}
