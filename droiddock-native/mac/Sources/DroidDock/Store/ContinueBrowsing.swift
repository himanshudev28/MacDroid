import AppKit
import Foundation

/// Continue browsing: a web page handed from the phone to the Mac, or from the Mac to the phone.
///
/// **Phone to Mac.** The core has already checked the link (http or https, a real host, no `user@` disguise, a size
/// limit, a burst limit) before `received` is called. It is still never opened unasked: a floating banner names the
/// host and offers Open for 30 seconds, then the link is forgotten. One that arrives while the Mac is locked is offered
/// when it is unlocked. Only if the user turned on "Open links from my
/// phone automatically" does it open directly, and even then never while the Mac is locked and never for an address
/// on this Mac or its local network: any app on the phone can send a link, and a page on `localhost` or a router
/// treats a visit from this Mac as trusted. Those still ask.
///
/// The host shown is always the ASCII form that is looked up (`xn--…` for other scripts), never a look-alike.
///
/// **Mac to phone.** `send` takes a typed or selected address; `sendFrontTab` reads the page in the frontmost Safari
/// or Chromium-family window. Both end in the core's `phone_open_url`, which checks the link again.
@MainActor
final class ContinueBrowsing {
    static let shared = ContinueBrowsing()

    /// Id of the "Open link from phone" banner (one at a time: a newer link replaces it).
    nonisolated static let bannerID = "dd-open-url"
    /// How long the offer stands.
    nonisolated static let offerSeconds: Double = 30

    private struct Pending {
        var url: URL
        var host: String
        /// Nil while the Mac is locked: the offer has not been made yet.
        var expires: Date?
    }
    private var pending: Pending?
    private var expiry: Task<Void, Never>?

    private init() {}

    // MARK: Phone -> Mac

    /// "Open links from my phone automatically" (off by default; kept with the other per-action allowances).
    static var opensAutomatically: Bool { ScriptGuard.allowed.contains(ScriptGuard.openLinksKey) }

    /// A link the phone sent.
    func received(_ link: IncomingLink, locked: Bool = PrivacyShield.isLocked) {
        // Checked again here: this is the last stop before a browser.
        guard let url = Self.webURL(link.url) else { dlog("open-url: refused"); return }
        let host = Self.shownHost(url, reported: link.host)
        if Self.opensAtOnce(url, reported: link.host, automatic: Self.opensAutomatically, locked: locked) {
            NSWorkspace.shared.open(url)
            DiagLog.shared.add("open-url: opened a link from the phone (automatic)")
            return
        }
        // A newer link takes the place of the last one, waiting or offered.
        expiry?.cancel(); expiry = nil
        pending = Pending(url: url, host: host, expires: nil)
        guard locked else { offer(hideHost: PrivacyShield.sensitiveNow); return }
        BannerCenter.shared.dismiss(id: Self.bannerID, animated: false)
        // Nobody can see a banner now: the 30 seconds start at the unlock. The unlock may also have just happened,
        // with the session not saying so yet, and then no notification follows: look once more.
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !PrivacyShield.isLocked else { return }
            self?.macUnlocked()
        }
    }

    /// The Mac was unlocked: a link that came in meanwhile is offered now. It is never opened by itself here, whatever
    /// the setting: the person at the keyboard may not be expecting it.
    func macUnlocked() {
        guard let p = pending, p.expires == nil else { return }
        offer(hideHost: PrivacyShield.shared.isSensitive)
    }

    /// The banner, and the 30 seconds it stands.
    private func offer(hideHost: Bool) {
        guard let host = pending?.host else { return }
        pending?.expires = Date().addingTimeInterval(Self.offerSeconds)
        // With the screen mirrored or shared the banner does not say where the link goes.
        let body = hideHost ? "" : host
        BannerCenter.shared.show(NativeNotification(id: Self.bannerID, title: tr("Open link from phone"), body: body,
                                                    replyKey: nil, sound: false, holdSeconds: Self.offerSeconds))
        expiry?.cancel()
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.offerSeconds))
            guard !Task.isCancelled else { return }
            self?.forget()
        }
    }

    /// The host to name in a prompt: ASCII only. The core sends that form already; this is the last stop.
    nonisolated static func shownHost(_ url: URL, reported: String = "") -> String {
        if !reported.isEmpty, reported.allSatisfy(\.isASCII) { return reported }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost ?? ""
    }

    /// Whether a link opens without asking: the setting is on, the Mac is unlocked and the host is on the internet.
    /// Both readings of the address have to agree on the last part, the core's and this Mac's own.
    nonisolated static func opensAtOnce(_ url: URL, reported: String = "", automatic: Bool, locked: Bool) -> Bool {
        automatic && !locked && !isLocalHost(shownHost(url)) && (reported.isEmpty || !isLocalHost(reported))
    }

    /// Names that only mean something on this Mac or its network.
    private nonisolated static let localSuffixes: Set<String> = [
        "localhost", "local", "localdomain", "internal", "intranet", "private", "corp", "home", "lan",
    ]

    /// This Mac, its local network, or anything that cannot be told apart from them. Judged by the address as written:
    /// a public name that resolves to a private address is not caught (that would need a lookup, which could answer
    /// differently the next time anyway).
    nonisolated static func isLocalHost(_ raw: String) -> Bool {
        var h = raw.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.contains(":") { return isLocalV6(h) }
        if h.hasSuffix(".") { h.removeLast() }   // fully qualified: the same name
        guard h.allSatisfy(\.isASCII) else { return true }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = labels.last, !last.isEmpty else { return true }
        // A browser reads any host that ends in a number as an IPv4 address: 127.1, 2130706433, 0x7f.0.0.1, 0177.0.0.1.
        if last.allSatisfy(\.isNumber) || last.hasPrefix("0x") {
            var a = in_addr()
            guard inet_aton(h, &a) != 0 else { return true }
            return isLocalV4(UInt32(bigEndian: a.s_addr))
        }
        return labels.count == 1 || localSuffixes.contains(String(last)) || h == "home.arpa" || h.hasSuffix(".home.arpa")
    }

    /// Loopback, private, link-local, carrier-grade NAT, benchmarking, multicast and reserved ranges.
    private nonisolated static func isLocalV4(_ ip: UInt32) -> Bool {
        let ranges: [(UInt32, UInt32)] = [
            (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16),
            (0xAC10_0000, 12), (0xC000_0000, 24), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xE000_0000, 3),
        ]
        return ranges.contains { net, bits in ip >> (32 - bits) == net >> (32 - bits) }
    }

    /// Only global unicast (2000::/3) is the internet. Forms that carry an IPv4 address are judged by that address.
    private nonisolated static func isLocalV6(_ s: String) -> Bool {
        var a = in6_addr()
        guard inet_pton(AF_INET6, s, &a) == 1 else { return true }   // also a zone id (fe80::1%en0)
        let b = withUnsafeBytes(of: &a) { Array($0) }
        func v4(at i: Int) -> UInt32 { b[i..<(i + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        let mapped = b[..<10].allSatisfy { $0 == 0 } && b[10] == 0xFF && b[11] == 0xFF       // ::ffff:a.b.c.d
        let nat64 = Array(b[..<12]) == [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]       // 64:ff9b::a.b.c.d
        if mapped || nat64 { return isLocalV4(v4(at: 12)) }
        if b[0] == 0x20, b[1] == 0x02 { return isLocalV4(v4(at: 2)) }                        // 6to4
        if b[0] == 0x20, b[1] == 0x01, b[2] == 0, b[3] == 0 { return true }                  // Teredo: an address inside
        return b[0] & 0xE0 != 0x20
    }

    /// The offer is still open (drives the banner's Open button).
    var hasPending: Bool { (pending?.expires).map { $0 > Date() } ?? false }

    /// Open button or a click on the banner.
    func openPending() {
        guard let p = pending, let until = p.expires else { return }
        guard until > Date() else { forget(); return }
        // A locked Mac cannot be clicked, but a script or an accessibility client could still reach the button.
        guard !PrivacyShield.isLocked else { return }
        forget()
        NSWorkspace.shared.open(p.url)
        DiagLog.shared.add("open-url: opened a link from the phone")
    }

    func forget() {
        expiry?.cancel(); expiry = nil
        pending = nil
        BannerCenter.shared.dismiss(id: Self.bannerID)
    }

    // MARK: Mac -> phone

    /// What the user typed or selected, as a web address: `example.com/x` becomes `https://example.com/x`.
    /// Nil if it is not one. The core applies the real rules; this only decides whether to offer the action.
    nonisolated static func typedURL(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Cheap rejections first: this runs on every command bar keystroke.
        guard !s.isEmpty, s.utf8.count <= 2048, s.contains(".") || s.contains("://"),
              !s.contains(where: { $0.isWhitespace }) else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return webURL(s) != nil ? s : nil
        }
        // A bare domain: labels, a dot, a letters-only top level, then an optional port and path.
        guard s.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,24}(:[0-9]{1,5})?([/?#]\S*)?$"#, options: .regularExpression) != nil
        else { return nil }
        let full = "https://" + s
        return webURL(full) != nil ? full : nil
    }

    /// An http(s) URL with a host and no credentials, or nil.
    nonisolated static func webURL(_ s: String) -> URL? {
        guard s.utf8.count <= 2048, let c = URLComponents(string: s), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
              let url = c.url else { return nil }
        return url
    }

    /// Whether the linked phone can take a link (it advertised `openurl`).
    var phoneCanOpenLinks: Bool { AppModel.shared.wifi.connected && AppModel.shared.wifi.supports("openurl") }

    /// Opens `raw` on the phone and reports the outcome where the user will see it. Returns the error text on failure.
    @discardableResult
    func send(_ raw: String, title: String? = nil) async -> String? {
        guard let url = Self.typedURL(raw) else {
            return report(failure: tr("That is not a web link"))
        }
        guard AppModel.shared.wifi.connected else { return report(failure: tr("No phone linked")) }
        do {
            try await Core.shared.phoneOpenUrl(url, title: title)
            let host = Self.webURL(url).map { Self.shownHost($0) } ?? ""
            NotificationClickActions.shared.notify(.ok, tr("Opened on your phone: {host}", ["host": host]))
            return nil
        } catch {
            return report(failure: FileFormat.errorText(error.localizedDescription))
        }
    }

    /// Opens the page of the frontmost browser window on the phone.
    @discardableResult
    func sendFrontTab() async -> String? {
        guard AppModel.shared.wifi.connected else { return report(failure: tr("No phone linked")) }
        guard let browser = FrontBrowser.topmost() else {
            return report(failure: tr("No Safari or Chrome window is open"))
        }
        switch await FrontBrowser.currentTab(of: browser) {
        case .success(let tab): return await send(tab.url, title: tab.title)
        case .failure(let why):
            switch why {
            case .notAllowed:
                return report(failure: tr("Allow DroidDock to control {app} in System Settings > Privacy & Security > Automation.", ["app": browser.name]))
            case .noPage:
                return report(failure: tr("The front {app} window has no web page", ["app": browser.name]))
            }
        }
    }

    private func report(failure text: String) -> String {
        NotificationClickActions.shared.notify(.bad, text)
        return text
    }
}

/// Reads the current tab of the frontmost browser. Safari and the Chromium family are scriptable; Firefox is not.
enum FrontBrowser {
    struct App: Sendable, Equatable {
        var bundleID: String
        var name: String
        var chromium: Bool
    }
    struct Tab: Sendable, Equatable {
        var url: String
        var title: String?
    }
    enum Failure: Error, Sendable { case notAllowed, noPage }

    /// Bundle id -> is it Chromium-flavoured (`active tab` / `title`) rather than Safari (`current tab` / `name`).
    /// The script below only ever names an id from this list.
    static let known: [String: Bool] = [
        "com.apple.Safari": false, "com.apple.SafariTechnologyPreview": false,
        "com.google.Chrome": true, "com.google.Chrome.beta": true, "com.google.Chrome.canary": true,
        "org.chromium.Chromium": true, "com.brave.Browser": true, "com.microsoft.edgemac": true,
        "com.vivaldi.Vivaldi": true, "company.thebrowser.Browser": true, "com.operasoftware.Opera": true,
    ]

    /// The browser whose window is highest in the window order (so the one the user was just looking at, even though
    /// the command bar is in front of it now). Needs no Screen Recording permission: only owner pids are read.
    @MainActor
    static func topmost() -> App? {
        let me = ProcessInfo.processInfo.processIdentifier
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var seen = Set<pid_t>()
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  pid != me, seen.insert(pid).inserted,
                  let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier,
                  let chromium = known[id] else { continue }
            return App(bundleID: id, name: app.localizedName ?? id, chromium: chromium)
        }
        return nil
    }

    static func script(for app: App) -> String? {
        guard known[app.bundleID] != nil else { return nil }
        let tab = app.chromium ? "active tab" : "current tab"
        let title = app.chromium ? "title" : "name"
        return """
        tell application id "\(app.bundleID)"
            if (count of windows) is 0 then return ""
            set t to \(tab) of front window
            set u to URL of t
            if u is missing value then return ""
            set n to ""
            try
                set n to \(title) of t
            end try
            return u & linefeed & n
        end tell
        """
    }

    /// Runs off the main thread with an 8 s limit. The first use makes macOS ask whether DroidDock may control the browser.
    static func currentTab(of app: App) async -> Result<Tab, Failure> {
        guard let source = script(for: app) else { return .failure(.noPage) }
        return await withCheckedContinuation { (k: CheckedContinuation<Result<Tab, Failure>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", source]
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err
                do { try p.run() } catch { k.resume(returning: .failure(.noPage)); return }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                killer.cancel()
                guard p.terminationStatus == 0 else {
                    // -1743: the user (or a profile) has not allowed Automation for this browser.
                    k.resume(returning: .failure(errText.contains("-1743") ? .notAllowed : .noPage))
                    return
                }
                if let tab = parse(String(decoding: data, as: UTF8.self)) { k.resume(returning: .success(tab)) }
                else { k.resume(returning: .failure(.noPage)) }
            }
        }
    }

    /// `url\ntitle` as osascript printed it.
    static func parse(_ output: String) -> Tab? {
        let lines = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = lines.first, ContinueBrowsing.webURL(url) != nil else { return nil }
        let title = lines.count > 1 && !lines[1].isEmpty ? lines[1] : nil
        return Tab(url: url, title: title)
    }
}
