#if DEBUG
import AppKit

/// QA only. `DD_TEST_TITLEBAR=1` logs the main window frame and the standard buttons (frame + hit-test), then runs the
/// sequence in `DD_TEST_SEQ` (comma list of `toggle`, `click-min`, `restore`, `wait`), logging `window.frame` after each.
@MainActor
enum DebugWindowProbe {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["DD_STALL_WATCH"] == "1" { startStallWatch() }
        guard env["DD_TEST_TITLEBAR"] == "1" else { return }
        let seq = (env["DD_TEST_SEQ"] ?? "").split(separator: ",").map(String.init)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            report("start")
            for step in seq {
                switch step {
                case let t where t.hasPrefix("go:"): AppModel.shared.selection = Destination(rawValue: String(t.dropFirst(3))) ?? .dashboard
                // Same as a pointer click: the destination change runs inside the screen animation (QA for toolbar churn).
                case "throwlayout": ThrowInLayout.show(appKitReason: true)
                case "throwother": ThrowInLayout.show(appKitReason: false)
                case let t where t.hasPrefix("goanim:"):
                    withDDAnimation(Motion.screen) { AppModel.shared.selection = Destination(rawValue: String(t.dropFirst(7))) ?? .dashboard }
                case let t where t.hasPrefix("pane:"): UserDefaults.standard.set(String(t.dropFirst(5)), forKey: SettingsPane.defaultsKey)
                case let t where t.hasPrefix("layout:"): UserDefaults.standard.set(String(t.dropFirst(7)), forKey: AppLayout.defaultsKey)
                case let t where t.hasPrefix("theme:"): AppearanceSettings.shared.theme = ThemeChoice(rawValue: String(t.dropFirst(6))) ?? .system
                case "phone:show": ShellChrome.shared.setPhoneHidden(ShellChrome.currentLayout, false)
                case "phone:hide": ShellChrome.shared.setPhoneHidden(ShellChrome.currentLayout, true)
                case "collapse": ShellChrome.shared.setCollapsed(ShellChrome.currentLayout, true)
                case "expand": ShellChrome.shared.setCollapsed(ShellChrome.currentLayout, false)
                case let t where t.hasPrefix("invoke:"):
                    let parts = t.dropFirst(7).split(separator: "|", maxSplits: 1).map(String.init)
                    let args = parts.count > 1 ? ((try? JSONSerialization.jsonObject(with: Data(parts[1].replacingOccurrences(of: "~", with: ",").utf8))) as? [String: Any] ?? [:]) : [:]
                    let cmd = parts[0]
                    Task { do { let d = try await Core.shared.raw(cmd, args, body: nil); dlog("probe invoke \(cmd) -> \(String(decoding: d.prefix(600), as: UTF8.self))") } catch { dlog("probe invoke \(cmd) failed: \(error)") } }
                case let t where t.hasPrefix("wmirror:"): let src = String(t.dropFirst(8)); Task { await MirrorSession.shared.start(source: src) }
                case let t where t.hasPrefix("mkey:"): MirrorSession.shared.input.key(String(t.dropFirst(5)))
                case let t where t.hasPrefix("mtap:"):
                    let p = t.dropFirst(5).split(separator: ";").compactMap { Double($0) }
                    if p.count == 2 { MirrorSession.shared.input.pointerDown(x: p[0], y: p[1]); try? await Task.sleep(for: .milliseconds(80)); MirrorSession.shared.input.pointerUp(x: p[0], y: p[1]) }
                case let t where t.hasPrefix("waitfile:"):
                    // QA sync point: block until the file exists (touch it from the shell), then remove it.
                    let path = String(t.dropFirst(9))
                    for _ in 0..<600 where !FileManager.default.fileExists(atPath: path) { try? await Task.sleep(for: .milliseconds(500)) }
                    try? FileManager.default.removeItem(atPath: path)
                case let t where t.hasPrefix("nclick:"):
                    // nclick:<pkg-or-app substring>[|own|banner] simulates clicking that notification's banner.
                    let a = t.dropFirst(7).split(separator: "|").map(String.init)
                    let m = a[0].lowercased()
                    let list = AppModel.shared.notifications
                    dlog("probe nclick candidates: \(Set(list.map { "\($0.pkg ?? "?")/\($0.app ?? "?")" }).sorted())")
                    if let n = list.first(where: { ($0.pkg ?? "").lowercased().contains(m) || ($0.app ?? "").lowercased().contains(m) }) {
                        dlog("probe nclick -> key=\(n.key) pkg=\(n.pkg ?? "?")")
                        if a.count > 1 && a[1] == "own" { NotificationClickActions.shared.openInOwnWindow(key: n.key) }
                        else { NotificationClickActions.shared.handleBannerClick(key: n.key) }
                    } else { dlog("probe nclick: no match for \(m)") }
                case "mhint": MirrorSession.shared.debugShowControlHint()
                case "mmute": MirrorSession.shared.toggleMute()
                case "mpin": MirrorSession.shared.onTop.toggle()
                case "mflip": MirrorSession.shared.flipCamera()
                case "mscreenshot": MirrorSession.shared.screenshot()
                case "mpop": MirrorSession.shared.setPlacement(inWindow: false)
                case "minwin": MirrorSession.shared.setPlacement(inWindow: true)
                case "banner": BannerCenter.shared.show(NativeNotification(id: "probe-\(Int.random(in: 0...9999))", title: "QA Test", body: "[DroidDock QA test]\nThis is a test banner, not a real message", replyKey: "k", sound: false))
                case let t where t.hasPrefix("bstress"): await BannerCenter.shared.debugStress(shotPrefix: t.count > 8 ? String(t.dropFirst(8)) : nil)
                case "banner:plain": BannerCenter.shared.show(NativeNotification(id: "probe-\(Int.random(in: 0...9999))", title: "Paytm", body: "Received 10 rupees", replyKey: nil, sound: false))
                case "notifdump": dlog("probe notifs total=\(AppModel.shared.notifications.count) replyable=\(AppModel.shared.notifications.filter { $0.replyable == true }.map { "\($0.app ?? "?")" })")
                case let t where t.hasPrefix("bshot:"): if let w = NSApp.windows.first(where: { $0 is BannerPanel && $0.isVisible }) { capture(w.windowNumber, String(t.dropFirst(6))); dlog("probe banner frame=\(NSStringFromRect(w.frame))") } else { dlog("probe no banner visible") }
                case let t where t.hasPrefix("ball:"):
                    let ws = NSApp.windows.filter { $0 is BannerPanel && $0.isVisible }
                    dlog("probe ball count=\(ws.count) frames=\(ws.map { NSStringFromRect($0.frame) })")
                    for (i, w) in ws.enumerated() { capture(w.windowNumber, "\(t.dropFirst(5))-\(i).png") }
                case let t where t.hasPrefix("callstate:"):
                    let st = String(t.dropFirst(10))
                    AppModel.shared.debugSetCall(st)
                case "mainhide": window?.orderOut(nil); dlog("probe main window hidden visible=\(window?.isVisible ?? false)")
                case "calldismiss": CallOverlayController.shared.dismiss()
                case let t where t.hasPrefix("callshot:"):
                    if let w = NSApp.windows.first(where: { $0.isVisible && $0.className.contains("CallPanel") }) { capture(w.windowNumber, String(t.dropFirst(9))); dlog("probe call panel frame=\(NSStringFromRect(w.frame))") } else { dlog("probe no call panel visible") }
                case "breply": if let w = NSApp.windows.first(where: { $0 is BannerPanel && $0.isVisible }) { dlog("probe banner count=\(NSApp.windows.filter { $0 is BannerPanel && $0.isVisible }.count) size=\(w.frame.size)") }
                case let t where t.hasPrefix("def:"):
                    // QA: def:key=value sets this binary's own UserDefaults (bool/number/string).
                    let kv = t.dropFirst(4).split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2 { let ud = UserDefaults.standard; if kv[1] == "true" || kv[1] == "false" { ud.set(kv[1] == "true", forKey: kv[0]) } else if let d = Double(kv[1]) { ud.set(d, forKey: kv[0]) } else { ud.set(kv[1], forKey: kv[0]) } }
                case let t where t.hasPrefix("glass:"):
                    AppearanceSettings.shared.liquidOpacity = Double(String(t.dropFirst(6))) ?? 1
                case let t where t.hasPrefix("reduce:"): AppearanceSettings.shared.reduceTransparencyPreference = t.hasSuffix("on")
                case let t where t.hasPrefix("nsearch:"): NotifSettingsDebug.shared.search = String(t.dropFirst(8))
                case let t where t.hasPrefix("gear:"): NotifSettingsDebug.shared.openPkg = String(t.dropFirst(5))
                case let t where t.hasPrefix("popshot:"):
                    // Capture the frontmost non-main visible window of ours (an open popover).
                    if let w = NSApp.windows.first(where: { $0.isVisible && $0 !== window && $0.className.contains("Popover") }) { capture(w.windowNumber, String(t.dropFirst(8))) } else { dlog("probe no popover window; mine: \(NSApp.windows.filter { $0.isVisible }.map { $0.className })") }
                case "fake:notifs": AppModel.shared.debugFakeNotifications()
                case "fake:content": AppModel.shared.debugFakeContent()
                case "fake:content-bad": AppModel.shared.debugFakeContent(badDuration: true)
                case "menubar:open": MenuBarController.shared.open()
                case "menubar:close": MenuBarController.shared.close()
                case "menubar:close-now": MenuBarController.shared.close(animated: false)
                case let t where t.hasPrefix("mbshot:"):
                    let n = MenuBarController.shared.debugWindowNumber
                    dlog("probe menubar window=\(n) frame=\(String(describing: MenuBarController.shared.debugPanelFrame))")
                    if n > 0 { capture(n, String(t.dropFirst(7))) }
                case let t where t.hasPrefix("mbseq:"):
                    // mbseq:<prefix>|<count>|<interval ms>: open the panel, then capture it <count> times without waiting on each.
                    let p = t.dropFirst(6).split(separator: "|").map(String.init)
                    let count = Int(p.count > 1 ? p[1] : "") ?? 6, gap = Int(p.count > 2 ? p[2] : "") ?? 100
                    MenuBarController.shared.open()
                    for i in 0..<count {
                        let n = MenuBarController.shared.debugWindowNumber
                        if n > 0 { captureAsync(n, "\(p[0])-\(i).png") }
                        try? await Task.sleep(for: .milliseconds(gap))
                    }
                case let t where t.hasPrefix("mbclose:"):
                    let p = t.dropFirst(8).split(separator: "|").map(String.init)
                    let count = Int(p.count > 1 ? p[1] : "") ?? 4, gap = Int(p.count > 2 ? p[2] : "") ?? 100
                    MenuBarController.shared.close()
                    for i in 0..<count {
                        let n = MenuBarController.shared.debugWindowNumber
                        if n > 0 { captureAsync(n, "\(p[0])-\(i).png") }
                        try? await Task.sleep(for: .milliseconds(gap))
                    }
                case let t where t.hasPrefix("navkick:"):
                    // navkick:<dest>|<delay ms>|<what>[|<what>…]: animated navigation, then model changes mid-transition.
                    let a = t.dropFirst(8).split(separator: "|").map(String.init)
                    withDDAnimation(Motion.screen) { AppModel.shared.selection = Destination(rawValue: a[0]) ?? .dashboard }
                    try? await Task.sleep(for: .milliseconds(Int(a[1]) ?? 50))
                    for w in a.dropFirst(2) { AppModel.shared.debugKick(w) }
                case let t where t.hasPrefix("click:"):
                    // click:<x>;<y> in window points from the top-left: a real mouse-down/up through the app's own event
                    // queue (NSApp.currentEvent is a mouse event, so pointer-only animations run as for a user's click).
                    let p = t.dropFirst(6).split(separator: ";").compactMap { Double($0) }
                    if p.count == 2, let w = window {
                        let loc = NSPoint(x: p[0], y: w.frame.height - p[1])
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                NSApp.postEvent(e, atStart: false)
                            }
                            try? await Task.sleep(for: .milliseconds(70))
                        }
                    }
                case "waitvisible":
                    // QA sync point: test copies open on an inactive Space, and an occluded window never renders animations.
                    for _ in 0..<1200 where !(window?.occlusionState.contains(.visible) ?? false) { try? await Task.sleep(for: .milliseconds(500)) }
                    dlog("probe visible now")
                case "front":
                    // On-screen (unoccluded) without activating: occluded windows skip display-link rendering entirely.
                    window?.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                    window?.level = .statusBar; window?.orderFrontRegardless()
                    dlog("probe front: windowNumber=\(window?.windowNumber ?? -1) behaviour=\(window?.collectionBehavior.rawValue ?? 0)")
                case let t where t.hasPrefix("kick:"): AppModel.shared.debugKick(String(t.dropFirst(5)))
                case "fake:on": AppModel.shared.debugFakeConnected()
                case "fake:mirror": MirrorSession.shared.debugShowSynthetic()
                case "fake:rtt": AppModel.shared.debugFakeConnected(rtt: 23)
                case "layoutlive:classic", "layoutlive:phoneTabs", "layoutlive:grouped", "layoutlive:minimal":
                    // Same path as the Settings picker: AppStorage write + WindowFit via the layout observer.
                    UserDefaults.standard.set(String(step.dropFirst(11)), forKey: AppLayout.defaultsKey)
                case let t where t.hasPrefix("lshot:"):
                    // lshot:<layout>|<prefix>: switch layout, capture the window at +60 ms and +1.5 s (the loop's own settle wait), log frames.
                    let a = t.dropFirst(6).split(separator: "|").map(String.init)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    UserDefaults.standard.set(a[0], forKey: AppLayout.defaultsKey)
                    try? await Task.sleep(for: .milliseconds(60))
                    if let w = window { dlog("probe lshot early frame=\(NSStringFromRect(w.frame)) dt=\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))"); capture(w.windowNumber, a[1] + "-early.png"); dumpStructure("early") }
                    try? await Task.sleep(for: .milliseconds(1400))
                    if let w = window { dlog("probe lshot settled frame=\(NSStringFromRect(w.frame))"); capture(w.windowNumber, a[1] + "-settled.png"); dumpStructure("settled") }
                case "dump": dumpStructure("dump")
                case "settings:open":
                    if let app = NSApp.mainMenu?.items.first?.submenu, let i = app.items.firstIndex(where: { $0.keyEquivalent == "," }) { app.performActionForItem(at: i) } else { dlog("probe: no Settings menu item") }
                    try? await Task.sleep(for: .milliseconds(800))
                    dlog("probe windows: \(NSApp.windows.map { "\($0.identifier?.rawValue ?? "-")|\($0.frameAutosaveName)|\(type(of: $0))|\(Int($0.frame.width))x\(Int($0.frame.height))|vis=\($0.isVisible)" })")
                    dlog("probe mainWindow = \(WindowControl.mainWindow.map { $0.identifier?.rawValue ?? $0.frameAutosaveName } ?? "nil")")
                case "toggle": ShellChrome.shared.toggleSidebar(ShellChrome.currentLayout)
                case let t where t.hasPrefix("edge:"):
                    // edge:<width>[|<width>…]: a live resize by the window's right edge, through each width in turn.
                    await dragEdge(t.dropFirst(5).split(separator: "|").compactMap { Double($0) })
                case "keylook":
                    // Draw as the active window (accent, coloured window buttons) without taking the focus from anyone.
                    if let w = window { drawAsKey(w) }
                case "scrollend":
                    // Scroll the detail's tallest scroll view to its end (what does a floating bar cover?).
                    if let cv = window?.contentView, let sv = scrollViews(in: cv).filter({ $0.frame.width > 300 }).max(by: { $0.frame.height < $1.frame.height }), let doc = sv.documentView {
                        let y = doc.isFlipped ? doc.frame.height + sv.contentInsets.bottom - sv.contentView.bounds.height : -sv.contentInsets.bottom
                        sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.minX, y: y)); sv.reflectScrolledClipView(sv.contentView)
                        dlog("probe scrollend \(type(of: sv)) h=\(Int(sv.frame.height)) doc=\(Int(doc.frame.height)) insets=\(sv.contentInsets)")
                    } else { dlog("probe scrollend: no scroll view") }
                case "click-min": clickButton(.miniaturizeButton)
                case "click-close-probe": hitTest(.closeButton)
                case "restore": window?.deminiaturize(nil)
                case let t where t.hasPrefix("shot:"): shot(String(t.dropFirst(5))); dumpStructure("fresh")
                case let t where t.hasPrefix("scrcpy:"):
                    let serial = String(t.dropFirst(7))
                    Task { do { try await Core.shared.scrcpyEmbeddedStart(serial: serial) } catch { dlog("probe scrcpy failed: \(error)") } }
                case let t where t.hasPrefix("mshot:"):
                    let n = MirrorSession.shared.debugWindowNumber
                    dlog("probe mirror window=\(n) phase=\(MirrorSession.shared.phase)")
                    if n > 0 { capture(n, String(t.dropFirst(6))) }
                case let t where t.hasPrefix("msize:"):
                    let p = t.dropFirst(6).split(separator: "x").compactMap { Double($0) }
                    if p.count == 2, let w = NSApp.windows.first(where: { $0.windowNumber == MirrorSession.shared.debugWindowNumber }) {
                        w.setFrame(NSRect(origin: w.frame.origin, size: w.frame.size), display: true)
                        let s = w.delegate?.windowWillResize?(w, to: NSSize(width: p[0], height: p[1])) ?? NSSize(width: p[0], height: p[1])
                        w.setFrame(NSRect(origin: w.frame.origin, size: s), display: true)
                        dlog("probe mirror frame=\(NSStringFromRect(w.frame))")
                    }
                case "mstop": MirrorSession.shared.stop()
                case let t where t.hasPrefix("size:"):
                    let p = t.dropFirst(5).split(separator: "x").compactMap { Double($0) }
                    if p.count == 2, let w = window { w.setContentSize(NSSize(width: p[0], height: p[1])) }
                default: break
                }
                try? await Task.sleep(for: .seconds(1.5))
                report(step)
            }
        }
    }

    private static func drawAsKey(_ w: NSWindow) {
        func yes(_ o: AnyObject, _ names: [String]) {
            guard let c = object_getClass(o) else { return }
            for sel in names.map(NSSelectorFromString) {
                guard let m = class_getInstanceMethod(c, sel) else { continue }
                let block: @convention(block) (AnyObject) -> Bool = { _ in true }
                class_replaceMethod(c, sel, imp_implementationWithBlock(block), method_getTypeEncoding(m))
            }
        }
        yes(NSApp, ["isActive"])
        yes(w, ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveAppearance", "_hasKeyAppearance", "_hasMainAppearance"])
        for n in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] { NotificationCenter.default.post(name: n, object: w) }
        w.contentView?.superview?.needsDisplay = true
        dlog("probe keylook key=\(w.isKeyWindow) frontmost=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier)")
    }

    private static func scrollViews(in v: NSView) -> [NSScrollView] {
        ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrollViews(in:))
    }

    /// A real live resize (AppKit's own edge-drag loop, `inLiveResize` true) driven by mouse events posted to this
    /// window only: the pointer does not move and no other app sees anything. The loop runs nested on the main thread, so
    /// the drag events come from another thread.
    private static func dragEdge(_ widths: [Double]) async {
        guard let w = window, !widths.isEmpty else { return }
        let start = w.frame, n = w.windowNumber, y = start.height / 2
        let trace = ResizeTrace()
        let tokens = [NSWindow.willStartLiveResizeNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: w, queue: nil) { _ in
                MainActor.assumeIsolated {
                    let l = ShellChrome.currentLayout, c = ShellChrome.shared
                    trace.add(name, width: w.frame.width, live: w.inLiveResize, folded: "phoneHidden=\(c.effectivePhoneHidden(l)) collapsed=\(c.isCollapsed(l))")
                }
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                func post(_ t: CGEventType, _ x: Double) {
                    // Screen coordinates, top-left origin; the event is addressed to this process and this window.
                    let h = CGDisplayBounds(CGMainDisplayID()).height
                    let p = CGPoint(x: start.minX + x, y: h - (start.minY + y))
                    guard let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left) else { return }
                    e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(n))
                    e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(n))
                    e.setIntegerValueField(.mouseEventClickState, value: 1)
                    if let ns = NSEvent(cgEvent: e),
                       let local = NSEvent.mouseEvent(with: ns.type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: n, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1) {
                        NSApp.postEvent(local, atStart: false)
                    }
                    Thread.sleep(forTimeInterval: 0.016)
                }
                var x = start.width - 1
                post(.leftMouseDown, x)
                Thread.sleep(forTimeInterval: 0.15)
                for target in widths {
                    let step = target > x ? 14.0 : -14.0
                    while abs(target - x) > 14 { x += step; post(.leftMouseDragged, x) }
                    x = target; post(.leftMouseDragged, x)
                    Thread.sleep(forTimeInterval: 0.25)
                }
                post(.leftMouseUp, x)
                Thread.sleep(forTimeInterval: 0.4)
                done.resume()
            }
        }
        tokens.forEach(NotificationCenter.default.removeObserver)
        dlog("probe edge \(widths) \(trace.summary) final=\(Int(w.frame.width))")
        dumpStructure("edge")
    }

    @MainActor private final class ResizeTrace {
        private var starts = 0, ends = 0, ticks = 0, liveTicks = 0
        private var folds: [String] = [], last = ""
        func add(_ n: Notification.Name, width: CGFloat, live: Bool, folded: String) {
            if n == NSWindow.willStartLiveResizeNotification { starts += 1 } else if n == NSWindow.didEndLiveResizeNotification { ends += 1 }
            else { ticks += 1; if live { liveTicks += 1 } }
            if folded != last { last = folded; folds.append("\(Int(width)): \(folded)") }
        }
        var summary: String { "liveResize start=\(starts) end=\(ends) ticks=\(ticks) live=\(liveTicks) folds=\(folds)" }
    }

    /// CPU time (user + system, ms) a thread has used. Nonisolated: the stall watcher calls it off the main thread.
    nonisolated private static func threadCPUms(_ port: mach_port_t) -> Double {
        var info = thread_basic_info(); var n = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &n) } }
        guard r == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
    }

    /// QA: `DD_STALL_WATCH=1` logs every main-thread stall over 60 ms (a background thread pings the main queue every 15 ms).
    private static func startStallWatch() {
        let mainPort = mach_thread_self()
        Thread.detachNewThread {
            while true {
                let sent = CFAbsoluteTimeGetCurrent(), cpu0 = Self.threadCPUms(mainPort)
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { sem.signal() }
                sem.wait()
                let ms = (CFAbsoluteTimeGetCurrent() - sent) * 1000
                if ms > 60 { dlog("STALL main thread \(Int(ms)) ms (cpu \(Int(Self.threadCPUms(mainPort) - cpu0)) ms)") }
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
    }

    /// QA: toolbar items + every NSSplitView's subview widths of the main window.
    static func dumpStructure(_ tag: String) {
        guard let w = window else { return }
        let items = w.toolbar?.items.map { $0.itemIdentifier.rawValue.split(separator: ".").last.map(String.init) ?? "?" } ?? []
        for it in w.toolbar?.items ?? [] {
            var extra = ""
            if let ts = it as? NSTrackingSeparatorToolbarItem { extra = " splitView=\(String(describing: Unmanaged.passUnretained(ts.splitView).toOpaque())) div=\(ts.dividerIndex) inWindow=\(ts.splitView.window != nil)" }
            dlog("probe   item \(it.itemIdentifier.rawValue) view=\(it.view.map { NSStringFromRect($0.frame) } ?? "-") visPri=\(it.visibilityPriority.rawValue) \(type(of: it))\(extra)")
        }
        var splits: [String] = []
        var count = 0
        func walk(_ v: NSView) {
            count += 1
            if let sv = v as? NSSplitView { splits.append("\(String(describing: Unmanaged.passUnretained(sv).toOpaque()))" + "[" + sv.arrangedSubviews.map { "\(Int($0.frame.width))" + ($0.isHidden ? "h" : "") }.joined(separator: ",") + "]") }
            v.subviews.forEach(walk)
        }
        if let cv = w.contentView?.superview { walk(cv) }
        dlog("probe struct[\(tag)] frame=\(Int(w.frame.width))x\(Int(w.frame.height)) min=\(Int(w.minSize.width))x\(Int(w.minSize.height)) toolbarItems=\(items) splits=\(splits) views=\(count) windows=\(NSApp.windows.count)")
    }

    private static func shot(_ path: String) {
        guard let w = window else { return }
        capture(w.windowNumber, path)
    }

    /// Window-only capture of one of our own windows.
    static func capture(_ windowNumber: Int, _ path: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(windowNumber), path]
        try? p.run(); p.waitUntilExit()
    }

    private static func captureAsync(_ windowNumber: Int, _ path: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(windowNumber), path]
        try? p.run()
    }

    private static var cached: NSWindow?
    private static var window: NSWindow? { if let w = WindowControl.mainWindow { cached = w }; return cached }

    private static func report(_ tag: String) {
        guard let w = window else { dlog("probe[\(tag)] no window"); return }
        dlog("probe[\(tag)] opaque=\(w.isOpaque) bgAlpha=\(w.backgroundColor.alphaComponent) glass=\(AppearanceSettings.shared.effectiveGlassOpacity)")
        dlog("probe[\(tag)] frame=\(NSStringFromRect(w.frame)) content=\(NSStringFromSize(w.contentLayoutRect.size)) mini=\(w.isMiniaturized) occl-visible=\(w.occlusionState.contains(.visible)) onActiveSpace=\(w.isOnActiveSpace) key=\(w.isKeyWindow)")
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { hitTest(b) }
    }

    private static func point(_ type: NSWindow.ButtonType) -> (NSWindow, NSButton, NSPoint)? {
        guard let w = window, let b = w.standardWindowButton(type), let sv = b.superview else { return nil }
        let inWin = sv.convert(NSPoint(x: b.frame.midX, y: b.frame.midY), to: nil)
        return (w, b, inWin)
    }

    private static func hitTest(_ type: NSWindow.ButtonType) {
        guard let (w, b, p) = point(type) else { return }
        // contentView.hitTest takes a point in its superview's coordinates.
        let cv = w.contentView
        let hit = cv?.superview.flatMap { $0.hitTest($0.convert(p, from: nil)) }
        dlog("probe  \(type.rawValue) frame=\(NSStringFromRect(b.frame)) hit=\(hit.map { String(describing: Swift.type(of: $0)) } ?? "nil") isButton=\(hit === b)")
    }

    private static func clickButton(_ type: NSWindow.ButtonType) {
        guard let (w, _, p) = point(type) else { return }
        let screen = w.convertPoint(toScreen: p)
        let h = NSScreen.screens.first?.frame.height ?? 0
        let cg = CGPoint(x: screen.x, y: h - screen.y)
        // The Mac is in use: only click when the topmost window under the point is ours.
        let me = ProcessInfo.processInfo.processIdentifier
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let top = list.first { info in
            guard let b = info[kCGWindowBounds as String] as? [String: Double], (info[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { return false }
            return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(cg)
        }
        guard (top?[kCGWindowOwnerPID as String] as? Int32) == me else {
            dlog("probe click SKIPPED: topmost window at \(cg) is \(top?[kCGWindowOwnerName as String] ?? "none"), not ours")
            return
        }
        dlog("probe click at \(cg) screens=\(NSScreen.screens.map(\.frame)) winScreen=\(String(describing: w.screen?.frame)) key=\(w.isKeyWindow) vis=\(w.isVisible)")
        // postToPid: needs no Accessibility grant (the HID tap silently drops synthetic events without it).
        CGWarpMouseCursorPosition(cg)
        for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: cg, mouseButton: .left)
            e?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w.windowNumber))
            e?.setIntegerValueField(.mouseEventClickState, value: 1)
            e?.post(tap: .cgSessionEventTap)
        }
        dlog("probe mouse now \(NSEvent.mouseLocation) trusted=\(AXIsProcessTrusted())")
    }
}


/// QA only: raises an ObjC exception from inside a display-cycle layout pass (the path the "Update Constraints"
/// exception takes), to check whether NSApplicationCrashOnExceptions=NO lets the app survive it.
@MainActor
enum ThrowInLayout {
    static var window: NSWindow?
    final class V: NSView {
        var fired = false
        var reason = ""
        override func layout() {
            super.layout()
            if !fired { fired = true; NSException(name: .genericException, reason: reason, userInfo: nil).raise() }
        }
    }
    static func show(appKitReason: Bool) {
        let w = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let v = V()
        v.reason = appKitReason
            ? "The window has been marked as needing another Update Constraints in Window pass, but it has already had more Update Constraints in Window passes than there are views in the window."
            : "QA: some other exception"
        w.contentView = v; w.makeKeyAndOrderFront(nil); v.needsLayout = true
        window = w
    }
}
#endif

#if DEBUG
/// QA: `DD_PASS_WATCH=1` counts `setNeedsUpdateConstraints:` on the main window's views per run-loop turn (one display
/// cycle). A settled window marks a handful; the 3.7.0 crash needed ~240 in one turn. Logs which view keeps marking.
@MainActor
enum PassWatch {
    nonisolated(unsafe) static var count = 0
    nonisolated(unsafe) static var turn = 0
    nonisolated(unsafe) static var byView: [ObjectIdentifier: (String, Int)] = [:]
    nonisolated(unsafe) static var passes = 0

    static func installIfRequested() {
        guard ProcessInfo.processInfo.environment["DD_PASS_WATCH"] == "1" else { return }
        let sel = NSSelectorFromString("setNeedsUpdateConstraints:")
        guard let m = class_getInstanceMethod(NSView.self, sel) else { return }
        typealias Orig = @convention(c) (NSView, Selector, Bool) -> Void
        let orig = unsafeBitCast(method_getImplementation(m), to: Orig.self)
        let block: @convention(block) (NSView, Bool) -> Void = { v, flag in
            orig(v, sel, flag)
            guard flag, let w = v.window, w === WindowControl.mainWindow else { return }
            PassWatch.count += 1
            let k = ObjectIdentifier(v)
            let name = PassWatch.byView[k]?.0 ?? MainActor.assumeIsolated { PassWatch.describe(v) }
            PassWatch.byView[k] = (name, (PassWatch.byView[k]?.1 ?? 0) + 1)
            if PassWatch.passes == 120, PassWatch.byView[k]?.1 == 100 {
                dlog("PASSWATCH turn \(PassWatch.turn): runaway marker=\(name)")
                dlog("PASSWATCH stack:\n" + Thread.callStackSymbols.prefix(60).joined(separator: "\n"))
            }
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
        // Window "Update Constraints" passes: what AppKit's per-cycle limit counts.
        let wsel = NSSelectorFromString("updateConstraintsIfNeeded")
        if let wm = class_getInstanceMethod(NSWindow.self, wsel) {
            typealias WOrig = @convention(c) (NSWindow, Selector) -> Void
            let worig = unsafeBitCast(method_getImplementation(wm), to: WOrig.self)
            let wblock: @convention(block) (NSWindow) -> Void = { w in
                if w === WindowControl.mainWindow {
                    PassWatch.passes += 1
                    if PassWatch.passes == 100 { dlog("PASSWATCH turn \(PassWatch.turn): 100 window passes in one turn") }
                }
                worig(w, wsel)
            }
            method_setImplementation(wm, imp_implementationWithBlock(wblock))
        }
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in
            if PassWatch.passes >= 15 {
                let top = PassWatch.byView.values.sorted { $0.1 > $1.1 }.prefix(4).map { "\($0.1)x \($0.0)" }
                dlog("PASSWATCH turn \(PassWatch.turn) passes=\(PassWatch.passes) marks=\(PassWatch.count) top=\(top)")
            }
            PassWatch.count = 0; PassWatch.passes = 0; PassWatch.byView.removeAll(keepingCapacity: true); PassWatch.turn += 1
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        dlog("PASSWATCH installed")
    }

    static func describe(_ v: NSView) -> String {
        var t = String(describing: type(of: v))
        if t.count > 260 { t = String(t.prefix(260)) + "…" }
        var chain: [String] = []
        var s = v.superview
        while let x = s, chain.count < 8 { chain.append(String(String(describing: type(of: x)).prefix(40))); s = x.superview }
        return "\(t) w=\(Int(v.frame.width))x\(Int(v.frame.height)) in \(chain.joined(separator: "<"))"
    }
}
#endif
