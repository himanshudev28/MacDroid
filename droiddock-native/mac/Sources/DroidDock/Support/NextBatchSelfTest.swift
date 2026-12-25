#if DEBUG || DD_BENCH
import AppKit
import Foundation
import SwiftUI

/// `DD_SELFTEST_NEXT=1 mac/.build/debug/DroidDock` checks the pure rules behind banner redaction, Continue browsing,
/// the phone status strip and the call history. Runs before the core starts (no port, no data dir), prints, exits.
enum NextBatchSelfTest {
    static func runIfRequested() -> Bool {
        #if DEBUG
        // `DD_NEXT_RENDER=<dir>` draws the phone card with a status line (tall and short) into PNG files and exits.
        if let dir = ProcessInfo.processInfo.environment["DD_NEXT_RENDER"], !dir.isEmpty {
            DispatchQueue.main.async { MainActor.assumeIsolated { renderCards(into: URL(fileURLWithPath: dir)) } }
            return true
        }
        #endif
        guard ProcessInfo.processInfo.environment["DD_SELFTEST_NEXT"] != nil else { return false }
        DispatchQueue.main.async {
            let ok = MainActor.assumeIsolated { run() }
            print(ok ? "NEXT SELFTEST PASS" : "NEXT SELFTEST FAIL"); fflush(stdout)
            exit(ok ? 0 : 1)
        }
        return true
    }

    #if DEBUG
    @MainActor private static func renderCards(into dir: URL) {
        var m = DDPhoneCardModel(state: .connected, name: "Pixel 8")
        m.battery = 64; m.charging = true; m.transport = .wifi; m.lock = .locked
        m.status = PhoneStatus(signal: 3, net: .g5, ringer: .vibrate, storageFree: 41.5e9, storageTotal: 128e9)
        var low = m
        low.status = PhoneStatus(signal: 1, net: PhoneStatus.Net.none, ringer: .silent, storageFree: 1.2e9, storageTotal: 64e9)
        var wifi = m
        wifi.status = PhoneStatus(signal: 4, net: .wifi, ringer: .normal, storageFree: 90e9, storageTotal: 256e9)
        var none = m
        none.status = nil
        let shots: [(String, DDPhoneCardModel, CGFloat, ColorScheme)] = [
            ("card-status-light", m, 560, .light), ("card-status-dark", m, 560, .dark), ("card-status-low", low, 560, .dark),
            ("card-status-wifi", wifi, 560, .light), ("card-no-status", none, 560, .light), ("card-status-short", m, 300, .light),
        ]
        var windows: [NSWindow] = []
        for (i, shot) in shots.enumerated() {
            let size = NSSize(width: 320, height: shot.2)
            let view = NSHostingView(rootView: DDPhoneCard(model: shot.1).frame(width: size.width, height: size.height)
                .padding(12).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, shot.3))
            // Far off screen: nothing is shown to the user.
            let w = NSWindow(contentRect: NSRect(x: -4000 - CGFloat(i) * 400, y: -4000, width: size.width + 24, height: size.height + 24),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.appearance = NSAppearance(named: shot.3 == .dark ? .darkAqua : .aqua)
            w.contentView = view
            w.orderFrontRegardless()
            windows.append(w)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            for (w, shot) in zip(windows, shots) {
                guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(shot.0 + ".png"))
            }
            print("NEXT RENDER done"); fflush(stdout)
            exit(0)
        }
    }
    #endif

    @MainActor private static func run() -> Bool {
        var failures = 0, checks = 0
        func check(_ cond: Bool, _ what: String) {
            checks += 1
            if !cond { failures += 1; print("FAIL: \(what)") }
        }
        func decode<T: Decodable>(_ t: T.Type, _ json: String) -> T? { try? JSONDecoder().decode(T.self, from: Data(json.utf8)) }

        // MARK: Banner redaction (PrivacyShield)
        let chat = NativeNotification(id: "k1", title: "WhatsApp", body: "Ada\nYour code is 482913", replyKey: "k1", sound: true,
                                      hidePreview: false, redacted: false, phoneApp: "WhatsApp")
        let hidden = PrivacyShield.redact(chat, sensitive: true)
        check(hidden.title == "WhatsApp" && hidden.body == tr("Notification"), "redacted: app name and the word Notification")
        check(!hidden.body.contains("Ada") && !hidden.body.contains("482913") && !hidden.title.contains("Ada"), "redacted: no sender, no text")
        check(hidden.replyKey == nil, "redacted: no reply field")
        check(hidden.redacted == true, "redacted: flagged, so neither banner looks for a code")
        check(hidden.id == chat.id && hidden.sound == chat.sound, "redacted: same id and sound")
        let parts = NotificationService.split(hidden)
        check(parts.title == "WhatsApp" && parts.subtitle == nil && parts.body == tr("Notification"), "redacted: banner layout has no sender line")
        check(PrivacyShield.redact(chat, sensitive: false) == chat, "not sensitive: untouched")
        // The phone sent no app label: `title` is the sender, so it must not be shown.
        let unnamed = NativeNotification(id: "k2", title: "Ada Lovelace", body: "hi", replyKey: nil, sound: false, phoneApp: "")
        let u = PrivacyShield.redact(unnamed, sensitive: true)
        check(u.title == tr("Phone") && u.body == tr("Notification"), "redacted: a sender in the title is replaced")
        let call = NativeNotification(id: "call", title: "Incoming Call — Ada Lovelace", body: "+14155550134", replyKey: nil, sound: true)
        let c = PrivacyShield.redact(call, sensitive: true)
        check(c.title == tr("Incoming call") && c.body.isEmpty, "redacted call: no name, no number")
        // The Mac's own banners carry nothing from the phone's apps.
        let battery = NativeNotification(id: "low-battery", title: "Phone battery low", body: "15%", replyKey: nil, sound: false)
        check(PrivacyShield.redact(battery, sensitive: true) == battery, "the Mac's own banner is left alone")
        // Android-hidden content stays hidden, and masking runs first.
        let masked = NotificationService.masked(NativeNotification(id: "k3", title: "Bank", body: "OTP 123456", replyKey: nil, sound: false,
                                                                   hidePreview: true, phoneApp: "Bank"))
        check(PrivacyShield.redact(masked, sensitive: true).body == tr("Notification"), "per-app hide preview + shield")
        check(decode(NativeNotification.self, #"{"id":"a","title":"t","body":"b","replyKey":null,"sound":false,"hidePreview":false,"redacted":false}"#)?.phoneApp == nil,
              "a payload without phoneApp decodes (the Mac's own banners)")
        check(decode(NativeNotification.self, #"{"id":"a","title":"t","body":"b","phoneApp":""}"#)?.phoneApp == "", "empty phoneApp is kept apart from absent")
        check(PrivacyShield.canDetectWatchers, "the screen-watcher symbol resolves on this macOS")
        _ = PrivacyShield.current()   // must not crash, whatever it reads
        print("privacy now: locked=\(PrivacyShield.isLocked) mirrored=\(PrivacyShield.isMirrored) watched=\(PrivacyShield.isWatched)")

        // What macOS is handed, and what replaces it when the screen starts being mirrored or shared.
        let shown = NotificationService.content(for: chat, quiet: true)
        check(shown.title == "Ada" && shown.subtitle == "WhatsApp" && shown.userInfo["phoneContent"] as? String == "WhatsApp", "delivered: marked as phone content")
        check(NotificationService.content(for: hidden, quiet: true).userInfo["phoneContent"] == nil, "delivered redacted: nothing left to replace")
        check(NotificationService.content(for: battery, quiet: false).userInfo["phoneContent"] == nil, "the Mac's own notification is not phone content")
        let info: [AnyHashable: Any] = shown.userInfo.merging(["pkg": "com.whatsapp", "app": "WhatsApp"]) { a, _ in a }
        if let stand = NotificationService.redactedStandIn(id: chat.id, userInfo: info) {
            check(stand.title == "WhatsApp" && stand.subtitle.isEmpty && stand.body == tr("Notification"), "stand-in: app name and the word Notification")
            check(stand.categoryIdentifier == NotificationService.plainCategory && stand.userInfo["replyKey"] == nil && stand.userInfo["otp"] == nil,
                  "stand-in: no reply, no code")
            check(stand.interruptionLevel == .passive && stand.sound == nil, "stand-in: silent")
            check(stand.userInfo["pkg"] as? String == "com.whatsapp" && stand.userInfo["phoneContent"] == nil, "stand-in: still opens, is not replaced twice")
        } else { check(false, "a delivered phone notification has a stand-in") }
        check(NotificationService.redactedStandIn(id: "low-battery", userInfo: [:]) == nil, "nothing to replace on the Mac's own notification")
        // The last look before showing never brings hidden content back.
        check(PrivacyShield.shared.redactForDisplay(hidden) == hidden, "shown as it was redacted, even if nobody is watching any more")
        check(PrivacyShield.shared.redactForDisplay(battery) == battery, "the Mac's own banner passes the last look")

        // MARK: Call pop-up
        func popup(_ state: String, name: String? = "Ada Lovelace", number: String? = "+14155550134", app: String? = nil, voip: Bool? = nil) -> IncomingCall {
            IncomingCall(state: state, number: number, name: name, key: "k", canAnswer: true, canEnd: true, app: app, voip: voip)
        }
        for state in ["ringing", "dialing", "active"] {
            for call in [popup(state), popup(state, name: nil), popup(state, app: "WhatsApp", voip: true), popup(state, name: "", number: "")] {
                let says = CallPopupText(call, sensitive: true)
                let all = "\(says)"
                check(!all.contains("Ada") && !all.contains("4155550134") && !all.contains("WhatsApp"), "hidden pop-up (\(state)): no name, number or app in \(all)")
                check(says.avatarSymbol == "person.fill" && says.replyTo == nil, "hidden pop-up (\(state)): no initials, no reply")
            }
        }
        check(CallPopupText(popup("ringing"), sensitive: true).title == tr("Incoming call"), "hidden pop-up: Incoming call")
        check(CallPopupText(popup("dialing"), sensitive: true).title == tr("Calling…"), "hidden pop-up: Calling")
        check(CallPopupText(popup("active"), sensitive: true).title == tr("In call") && CallPopupText(popup("active"), sensitive: true).detail == .timer,
              "hidden pop-up: In call and the time")
        let open = CallPopupText(popup("ringing"), sensitive: false)
        check(open.title == "Ada Lovelace" && open.detail == .text("+14155550134") && open.avatarSymbol == nil
              && open.replyTo == MessageTarget(number: "+14155550134", name: "Ada Lovelace"), "pop-up as before when nobody is watching")
        let anon = CallPopupText(popup("ringing", name: "", number: ""), sensitive: false)
        check(anon.title == tr("Unknown caller") && anon.detail == .text(tr("Incoming call")) && anon.avatarSymbol == "person.fill" && anon.replyTo == nil, "pop-up: unknown caller")
        let voip = CallPopupText(popup("ringing", app: "WhatsApp", voip: true), sensitive: false)
        check(voip.detail == .text(tr("{app} call", ["app": "WhatsApp"])) && voip.replyTo == nil, "pop-up: an internet call names its app, no text reply")
        check(CallPopupText(popup("dialing"), sensitive: false).detail == .text(tr("Calling…")) && CallPopupText(popup("active"), sensitive: false).detail == .timer,
              "pop-up: dialing and active")

        // One call at a time is reported: after a second one ends the first is announced again.
        let t0 = Date(timeIntervalSince1970: 1_000)
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        let carrier = popup("active"), chatRings = popup("ringing", app: "WhatsApp", voip: true), chatActive = popup("active", app: "WhatsApp", voip: true)
        var lines = CallLines()
        lines.note(popup("ringing"), at: at(0)); check(lines.since == nil, "ringing: no timer")
        lines.note(carrier, at: at(5)); check(lines.since == at(5), "answered: the timer starts")
        var louder = carrier; louder.speaker = true
        lines.note(louder, at: at(60)); check(lines.since == at(5), "active again (speaker changed): same call")
        lines.note(chatRings, at: at(100)); check(lines.since == nil, "another call rings")
        lines.note(carrier, at: at(110)); check(lines.since == at(5), "it was declined: the first call's time goes on")
        lines.note(chatRings, at: at(200)); lines.note(chatActive, at: at(210)); check(lines.since == at(210), "another call taken: its own time")
        lines.note(carrier, at: at(300)); check(lines.since == at(5), "it ended: back to the first call's time")
        lines.note(chatActive, at: at(400)); check(lines.since == at(400), "a later call in the same app is a new one")
        lines.note(nil); check(lines.since == nil && lines == CallLines(), "no call left")
        lines.note(carrier, at: at(500)); check(lines.since == at(500), "the next call starts from zero")
        // Closing the pop-up.
        lines.close(); lines.note(louder, at: at(510)); check(lines.isClosed, "closed: a repeated active does not bring it back")
        lines.note(chatRings, at: at(520)); check(!lines.isClosed, "a call that rings is shown")
        lines.close(); check(lines.isClosed, "and can be closed too")
        lines.note(carrier, at: at(530)); check(lines.isClosed, "the first call stays closed when it is announced again")
        lines.note(chatRings, at: at(540)); check(!lines.isClosed, "ringing again is shown again")
        lines.note(chatActive, at: at(545)); check(!lines.isClosed, "taken")
        lines.note(nil); lines.note(popup("dialing"), at: at(600)); lines.close(); lines.note(carrier, at: at(605))
        check(!lines.isClosed && lines.since == at(600), "dialing to active is a change: shown again, same timer")

        // MARK: Numbers that do not fit
        let absurd: [Double] = [1e19, 0x1p63, 1e300, .infinity, -.infinity, .nan, -1e300, Double(Int64.max), Double(UInt64.max)]
        check(absurd.map(\.clampedInt64) == [.max, .max, .max, .max, .min, 0, .min, .max, .max], "held to the ends of the range")
        check((42.9).clampedInt == 42 && (-42.9).clampedInt == -42 && (0.0).clampedInt64 == 0 && 0x1p53.clampedInt64 == 1 << 53, "ordinary numbers as before")
        for n in absurd {
            // Each of these used to end the app.
            check(!PhoneStatus.bytes(n).isEmpty, "a size of \(n)")
            _ = PhoneStatus(storageFree: n, storageTotal: n).summary
            _ = CallLogList.subtitle(CallLogEntry(id: "x", number: "1", name: "", kind: "in", date: n, duration: n), named: true)
            _ = JSONValue.number(n).intValue
            var timer = PhoneNotification(key: "t"); timer.chrono = true; timer.chronoBase = n
            check(timer.chronoSeconds(at: Date()) >= 0, "a stopwatch from \(n)")
        }
        check(PhoneStatus(decode(AppDeviceInfo.self, #"{"storageFree":18446744073709551615,"storageTotal":18446744073709551615}"#))?.storageDetail != nil, "2^64 bytes from the wire")

        // MARK: Quick Share, two transfers at once
        let model = AppModel.shared
        let asking = QuickShareRequest(id: 7, peer: "Ada", pin: "1234", files: [])
        func event(_ name: String, _ json: String) { model.debugHandle(CoreEvent(name: name, payload: Data(json.utf8))) }
        model.quickShare = asking
        event("quickshare-error", #"{"error":"the handshake took too long","id":null}"#)
        check(model.quickShare == asking, "another connection failing before it asked leaves the prompt")
        event("quickshare-auto-accepted", #"{"id":8,"peer":"Phone","pin":"1","files":[]}"#)
        event("quickshare-progress", #"{"received":5,"total":10,"id":8}"#)
        check(model.quickShareProgress == nil, "an automatic transfer's progress is not the prompt's")
        event("quickshare-received", #"{"paths":["/tmp/a.txt"],"id":8}"#)
        check(model.quickShare == asking, "an automatic transfer finishing leaves the prompt")
        // No main window here, as in a menu-bar app: the only sign that files arrived is a banner.
        check(NSApp.windows.contains { $0 is BannerPanel && $0.isVisible }, "automatic files announce themselves with the window closed")
        BannerCenter.shared.dismiss(id: NotificationClickActions.infoPrefix + "ok-\(tn("Received {n} file", "Received {n} files", 1).hashValue)", animated: false)
        check(!NSApp.windows.contains { $0 is BannerPanel && $0.isVisible }, "one banner, now gone")
        event("quickshare-progress", #"{"received":5,"total":10,"id":7}"#)
        check(model.quickShareProgress == QuickShareProgress(received: 5, total: 10, id: 7), "its own progress is shown")
        event("quickshare-rejected", #"{"id":7}"#)
        check(model.quickShare == nil && model.quickShareProgress == nil, "its own end closes it, so the next request can be shown")

        // MARK: Continue browsing
        for local in ["localhost", "LOCALHOST", "localhost.", "app.localhost", "router", "nas.local", "x.lan", "db.internal", "a.home.arpa", "wiki.corp",
                      "127.0.0.1", "127.1", "2130706433", "0x7f000001", "0x7f.0.0.1", "0177.0.0.1", "0.0.0.0", "0", "10.1.2.3", "172.16.0.1", "172.31.255.255",
                      "192.168.0.1", "192.168.1", "169.254.169.254", "100.64.0.1", "198.18.0.1", "224.0.0.1", "255.255.255.255", "1.2.3.4.5", "999.1.1.1",
                      "[::1]", "::1", "[::]", "[fe80::1]", "fe80::1%en0", "[fd00::1]", "[ff02::1]", "[::ffff:192.168.1.1]", "[::ffff:7f00:1]", "[64:ff9b::10.0.0.1]",
                      "[2002:c0a8:0101::1]", "[2001:0:1::1]", "", ".", "bücher.example"] {
            check(ContinueBrowsing.isLocalHost(local), "asks first: \(local)")
        }
        for net in ["example.com", "Example.COM.", "www.example.co.uk", "xn--bcher-kva.example", "8.8.8.8", "1.1.1.1", "172.15.0.1", "172.32.0.1", "100.128.0.1",
                    "192.169.0.1", "134744072", "[2606:4700::1111]", "[::ffff:8.8.8.8]", "[2002:0808:0808::1]", "10.example.com", "localhost.example.com", "local.dev"] {
            check(!ContinueBrowsing.isLocalHost(net), "on the internet: \(net)")
        }
        func atOnce(_ s: String, reported: String = "", automatic: Bool = true, locked: Bool = false) -> Bool {
            ContinueBrowsing.webURL(s).map { ContinueBrowsing.opensAtOnce($0, reported: reported, automatic: automatic, locked: locked) } ?? false
        }
        check(atOnce("https://example.com/a", reported: "example.com"), "automatic: a page on the internet opens")
        check(!atOnce("https://example.com/a", automatic: false) && !atOnce("https://example.com/a", locked: true), "automatic off, or locked: never at once")
        for s in ["http://localhost:3000/x", "http://127.0.0.1/", "http://192.168.1.1/reboot", "http://router/", "http://[::1]:8080/", "http://[fe80::1]/", "http://2130706433/"] {
            check(!atOnce(s), "automatic still asks: \(s)")
        }
        check(!atOnce("https://example.com/", reported: "127.0.0.1") && !atOnce("http://127.0.0.1/", reported: "example.com"), "either reading of the host is enough to ask")
        // Sent while the Mac is locked: offered at the unlock, not before, and not opened by itself.
        let browsing = ContinueBrowsing.shared
        func linkBanner() -> Bool { NSApp.windows.contains { $0 is BannerPanel && $0.isVisible } }
        browsing.received(IncomingLink(url: "https://example.com/first", host: "example.com", title: nil), locked: true)
        browsing.received(IncomingLink(url: "https://example.org/second", host: "example.org", title: nil), locked: true)
        check(!browsing.hasPending && !linkBanner(), "locked: nothing on screen and nothing to click")
        browsing.openPending()
        browsing.macUnlocked()
        check(browsing.hasPending && linkBanner(), "unlocked: the link that waited is offered")
        check(NSApp.windows.filter { $0 is BannerPanel && $0.isVisible }.count == 1, "one offer, for the newest link")
        BannerCenter.shared.dismiss(id: ContinueBrowsing.bannerID, animated: false)
        browsing.forget()
        browsing.macUnlocked()
        check(!browsing.hasPending && !linkBanner(), "offered once: the next unlock brings nothing back")
        // Look-alikes: Cyrillic a.
        if let fake = ContinueBrowsing.webURL("https://\u{430}pple.com/") {
            check(ContinueBrowsing.shownHost(fake) == "xn--pple-43d.com", "a look-alike shows its real name, got \(ContinueBrowsing.shownHost(fake))")
            check(ContinueBrowsing.shownHost(fake, reported: "\u{430}pple.com") == "xn--pple-43d.com", "a non-ASCII host is never shown, whoever reported it")
            check(ContinueBrowsing.shownHost(fake, reported: "xn--pple-43d.com") == "xn--pple-43d.com", "the core's form is used")
        }
        check(ContinueBrowsing.typedURL("https://example.com/a?b=c") == "https://example.com/a?b=c", "full address kept")
        check(ContinueBrowsing.typedURL("  example.com/path ") == "https://example.com/path", "bare domain gets https")
        check(ContinueBrowsing.typedURL("news.example.co.uk") == "https://news.example.co.uk", "multi-label domain")
        check(ContinueBrowsing.typedURL("localhost:3000") == nil, "no dot, no scheme: not offered")
        check(ContinueBrowsing.typedURL("http://localhost:3000/x") == "http://localhost:3000/x", "explicit scheme is enough")
        for bad in ["", "ring", "text ada hi", "call mom", "12.5", "file:///etc/passwd", "javascript:alert(1)", "ftp://example.com",
                    "https://", "https://user:pw@example.com/", "example.com and more", "a.b", "+14155550134", "v1.2.3"] {
            check(ContinueBrowsing.typedURL(bad) == nil, "not a web address: \(bad)")
        }
        check(ContinueBrowsing.typedURL("https://example.com/" + String(repeating: "a", count: 2100)) == nil, "over 2048 bytes refused")
        check(ContinueBrowsing.webURL("https://bank.example@evil.example/") == nil, "credentials disguise refused")
        check(ContinueBrowsing.webURL("HTTPS://Example.com/") != nil, "scheme case does not matter")
        let link = decode(IncomingLink.self, #"{"url":"https://example.com/a","host":"example.com","title":"A page"}"#)
        check(link?.host == "example.com" && link?.title == "A page", "open-url event decodes")
        check(decode(IncomingLink.self, #"{"url":"https://example.com","host":"example.com"}"#)?.title == nil, "open-url without a title decodes")

        check(FrontBrowser.parse("https://example.com/x\nExample Domain\n") == FrontBrowser.Tab(url: "https://example.com/x", title: "Example Domain"), "tab output parses")
        check(FrontBrowser.parse("https://example.com/x\n") == FrontBrowser.Tab(url: "https://example.com/x", title: nil), "tab without a title")
        check(FrontBrowser.parse("") == nil && FrontBrowser.parse("\n") == nil, "no window: nothing")
        check(FrontBrowser.parse("chrome://settings\nSettings") == nil && FrontBrowser.parse("favorites://\n") == nil
              && FrontBrowser.parse("file:///Users/x/a.html\nA") == nil, "non-web pages are not sent")
        let safari = FrontBrowser.App(bundleID: "com.apple.Safari", name: "Safari", chromium: false)
        let chrome = FrontBrowser.App(bundleID: "com.google.Chrome", name: "Google Chrome", chromium: true)
        check(FrontBrowser.script(for: safari)?.contains("current tab of front window") == true, "Safari wording")
        check(FrontBrowser.script(for: chrome)?.contains("active tab of front window") == true, "Chromium wording")
        check(FrontBrowser.script(for: FrontBrowser.App(bundleID: "com.evil\" to do shell script \"x", name: "x", chromium: true)) == nil,
              "only a known browser id ever reaches a script")
        check(ScriptGuard.parse("ring,openurl,openonphone,bogus,sms") == ["ring", "openurl", "openonphone"], "allow list: new keys kept, unknown dropped")
        check(ScriptVerb.openOnPhone(host: "example.com").allowKey == ScriptGuard.openOnPhoneKey, "script verb has its own allow key")
        check(ScriptVerb.openOnPhone(host: "example.com").prompt.detail.contains("example.com"), "the question names the host")

        // Command bar.
        let idx = CBIndex(contacts: [], apps: [])
        var ctx = CBContext(); ctx.connected = true
        let typed = CBSearch.results(query: "example.com/page", index: idx, ctx: ctx, recents: [])
        check(typed.first?.primary == .openURLOnPhone("https://example.com/page") && typed.first?.subtitle == "example.com", "typed address: Open on phone is the first row")
        check(typed.first?.needsLink == true, "typed address needs the link")
        check(CBSearch.results(query: "open tab", index: idx, ctx: ctx, recents: []).contains { $0.primary == .openTabOnPhone }, "open tab command")
        check(CBSearch.results(query: "open tab on phone", index: idx, ctx: ctx, recents: []).first?.primary == .openTabOnPhone, "the full phrase, despite the app verb")
        check(CBSearch.results(query: "browser tab", index: idx, ctx: ctx, recents: []).first?.primary == .openTabOnPhone, "browser tab")
        check(CBSearch.results(query: "continue on phone", index: idx, ctx: ctx, recents: []).first?.primary == .openTabOnPhone, "continue on phone")
        check(!CBSearch.results(query: "ring", index: idx, ctx: ctx, recents: []).contains { $0.primary == .openTabOnPhone }, "ring is still ring")
        check(CBSearch.results(query: "", index: idx, ctx: ctx, recents: [CBRecent(kind: "openTab")]).first?.primary == .openTabOnPhone, "remembered as a kind only")

        // MARK: Phone status
        let full = decode(AppDeviceInfo.self, #"{"type":"device-info","model":"Pixel 8","android":"15","sdk":35,"battery":82,"charging":false,"signal":3,"net":"5g","storageFree":64000000000,"storageTotal":128000000000,"ringer":"vibrate"}"#)
        let st = PhoneStatus(full)
        check(full?.battery == 82, "battery still decodes beside the extras")
        check(st?.signal == 3 && st?.net == .g5 && st?.ringer == .vibrate && st?.storageFree == 64e9, "status fields")
        check(st?.storageUsed == 0.5 && st?.storageLow == false, "storage share")
        check(st?.summary.contains("5G") == true, "summary names the network")
        let old = decode(AppDeviceInfo.self, #"{"type":"device-info","model":"Pixel 8","android":"15","sdk":35,"battery":82,"charging":false}"#)
        check(old != nil && PhoneStatus(old) == nil, "an older phone: no strip at all")
        check(PhoneStatus(nil) == nil, "no device info: no strip")
        let partial = PhoneStatus(decode(AppDeviceInfo.self, #"{"battery":50,"net":"wifi"}"#))
        check(partial?.net == .wifi && partial?.signal == nil && partial?.storageText == nil, "only what was sent is shown")
        let noNet = PhoneStatus(decode(AppDeviceInfo.self, #"{"net":"none","signal":0}"#))
        check(noNet?.net == PhoneStatus.Net.none && noNet?.signal == 0, "no internet is a value, not an absence")
        check(PhoneStatus(decode(AppDeviceInfo.self, #"{"net":"6g","ringer":"loud","signal":9}"#)) == nil, "unknown words are not shown")
        check(PhoneStatus(storageFree: 1e9, storageTotal: 128e9).storageLow && PhoneStatus(storageFree: 5e9, storageTotal: 32e9).storageLow == false
              && PhoneStatus(storageFree: 2.5e9, storageTotal: 128e9).storageLow, "low storage: under 2 GB or under a tenth")

        // MARK: Call history
        let page = decode(CallLogPage.self, #"{"items":[{"id":"41","number":"+14155550134","name":"Ada","kind":"missed","date":1700000300000,"duration":0},{"id":"40","number":"","name":"","kind":"out","date":1700000200000,"duration":65}],"more":true}"#)
        check(page?.items.count == 2 && page?.more == true, "page decodes")
        check(page?.items[0].callKind == .missed && page?.items[0].callKind.isMissed == true && page?.items[0].canCallBack == true, "missed call")
        check(page?.items[1].canCallBack == false, "a private number cannot be called back")
        if let items = page?.items {
            check(CallLogList.subtitle(items[0], named: true) == "\(tr("Missed")) · +14155550134", "missed subtitle")
            check(CallLogList.subtitle(items[1], named: false) == "\(tr("Outgoing")) · 01:05", "duration shown for a connected call")
        }
        func e(_ id: String, _ date: Double) -> CallLogEntry { CallLogEntry(id: id, number: "1", name: "", kind: "in", date: date, duration: 0) }
        let loaded = [e("5", 500), e("4", 400), e("3", 300), e("2", 200), e("1", 100)]
        // A refresh brought one new call; entry 4 was deleted on the phone; the older page already loaded stays.
        let merged = CallLogStore.merge(newest: [e("6", 600), e("5", 500), e("3", 300)], into: loaded)
        check(merged.map(\.id) == ["6", "5", "3", "2", "1"], "refresh: new on top, deleted gone, older kept")
        check(CallLogStore.merge(newest: [], into: loaded).isEmpty, "an empty first page is an empty history")
        check(CallLogStore.merge(newest: loaded, into: []).map(\.id) == ["5", "4", "3", "2", "1"], "first load")
        check(CallLogEntry(id: "x", number: "1", name: "", kind: "weird", date: 1, duration: 0).callKind == .incoming, "unknown kind reads as incoming")

        check(CallLogStore.defaultTab(supported: true, phase: .idle) == "recents" && CallLogStore.defaultTab(supported: true, phase: .loaded) == "recents",
              "Calls opens on Recents when the phone can provide them")
        check(CallLogStore.defaultTab(supported: true, phase: .needsPermission) == "contacts", "no permission: Calls opens on Contacts, not on the explainer")
        check(CallLogStore.defaultTab(supported: false, phase: .idle) == "contacts", "an older phone app: Contacts, as before")

        print("NEXT SELFTEST: \(checks) checks, \(failures) failed")
        return failures == 0
    }
}
#endif
