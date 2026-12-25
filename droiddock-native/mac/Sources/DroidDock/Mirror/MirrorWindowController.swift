import AppKit
import SwiftUI

/// The pop-out: the window is the phone. A thin bezel around the picture, a slim top strip for the window buttons (they and
/// the title fade in only while the pointer is over the window), and the controls in a floating capsule panel attached
/// under it. An `NSPanel` so `WindowControl.mainWindow` (which skips panels) never mistakes it for the main window.
final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A left press that began in this window (title strip, bezel or picture): the controller watches it to learn when
    /// a window drag ends.
    var onLeftMouseDown: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { onLeftMouseDown?() }
        super.sendEvent(event)
    }

    /// The mirror's shortcuts (`MirrorCommand`): ⌘+ / ⌘− / ⌘0 (iPhone Mirroring's Larger / Smaller / Actual Size), the
    /// phone's Back / Home / Recents, stills, docking. Handled here, so they win only while this window is key (⌘0 is
    /// Go › Dashboard elsewhere) and never reach the phone: command keys are not forwarded as text. A command that does
    /// not apply right now (full screen, camera) is not consumed: the key falls through to the menus.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if let c = MirrorCommand.match(e) {
            // Keyboard route to end the session even with the capsule hidden (closing the window stops the stream).
            if c == .stop { performClose(nil); return true }
            // A held key repeats only where that is meant (⌘+ / ⌘− keep stepping); elsewhere it would save a burst of
            // stills or flip a toggle back and forth.
            let held = e.isARepeat && c != .larger && c != .smaller
            let acted = MainActor.assumeIsolated { () -> Bool in
                let s = MirrorSession.shared
                if held { return s.isAvailable(c) }
                switch c {
                // On a camera with a zoom range ⌘+ / ⌘− zoom the picture; otherwise they size the window.
                case .larger: return s.zoomKey(1) || s.run(c)
                case .smaller: return s.zoomKey(-1) || s.run(c)
                // ⌘R is Recents on the screen; on the camera, where there are none, it rotates (as plain R does).
                case .recents: return s.run(c) || s.run(.rotate)
                default: return s.run(c)
                }
            }
            if acted { return true }
        }
        return super.performKeyEquivalent(with: e)
    }
}

/// Screen edges the pop-out is docked to. A docked window stays flush with its edges when its size changes (⌘+ / ⌘−,
/// rotation) and when the screen does; dragging it away undocks it.
struct MirrorDock: OptionSet {
    let rawValue: Int
    static let left = MirrorDock(rawValue: 1)
    static let right = MirrorDock(rawValue: 2)
    static let top = MirrorDock(rawValue: 4)
    static let bottom = MirrorDock(rawValue: 8)
    static let sides: MirrorDock = [.left, .right]
}

/// The pop-out's frame around the phone screen. Nothing is drawn over the picture: the window buttons and the phone name
/// sit in the top strip, the controls float in their own panel under the window.
enum MirrorFrame {
    static let side: CGFloat = 6
    /// Title-bar strip: the traffic lights live here, and it keeps Android's swipe-down-from-the-top out of the title bar.
    static let top: CGFloat = 28
    static let bottom: CGFloat = 6
    static let background = Color(white: 0.075)

    /// Screen corner radius for a picture `width` points wide: phone-like, proportional, within sensible bounds.
    static func radius(forWidth width: CGFloat) -> CGFloat { min(22, max(8, (width * 0.055).rounded())) }

    /// Window content size for a screen of `video` size.
    static func content(forVideo video: CGSize) -> CGSize {
        CGSize(width: video.width + side * 2, height: video.height + top + bottom)
    }
}

@MainActor
final class MirrorWindowController: NSObject, NSWindowDelegate {
    enum SizeStep { case larger, smaller, actual }

    private weak var session: MirrorSession?
    private var panel: MirrorPanel?
    private var bar: MirrorBarPanel?
    let chrome = MirrorChrome()
    private var closing = false
    /// Phone screen aspect (width:height) the window keeps while resizing.
    private var aspect = CGSize(width: 9, height: 19.5)
    private static let autosaveName = "DroidDockMirror"
    private static let dockKey = "droiddock.mirrorDock"
    /// Edges the window is docked to; remembered with the window's frame.
    private(set) var dock = MirrorDock(rawValue: UserDefaults.standard.integer(forKey: MirrorWindowController.dockKey)) {
        didSet { if dock != oldValue { UserDefaults.standard.set(dock.rawValue, forKey: Self.dockKey) } }
    }
    private var dragWatch: Task<Void, Never>?
    /// The window moved while a press that began in it was still down: the user is dragging it.
    private var movedWhilePressed = false
    private var screenObserver: NSObjectProtocol?

    init(session: MirrorSession) { self.session = session }

    func show(aspect: CGSize?) {
        guard let session else { return }
        if panel != nil { bringToFront(); return }
        let a = aspect ?? CGSize(width: 9, height: 19.5)
        self.aspect = a
        let p = MirrorPanel(contentRect: Self.contentRect(for: a), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        p.title = Self.title(for: session)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.appearance = NSAppearance(named: .darkAqua)
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.animationBehavior = .documentWindow          // the system's open/close animation (Reduce Motion aware)
        p.backgroundColor = NSColor(white: 0.075, alpha: 1)
        p.contentMinSize = Self.minContent(for: a)
        p.delegate = self
        p.onLeftMouseDown = { [weak self] in self?.watchPress() }
        let root = MirrorStage(inWindow: false, chrome: chrome)
            .environment(AppModel.shared)
            .ddAppearance(AppearanceSettings.shared)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        p.contentView = host
        panel = p
        // Size and position come back from last time; the aspect is re-fitted to this stream's, and the frame is pulled
        // back onto a screen (it may have been saved on a display that is gone) and within the minimum size.
        if p.setFrameUsingName(Self.autosaveName) {
            refit(p, to: a)
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(p.frame) }) { p.center() }
            setVideoSize(videoSize(ofContent: p.contentRect(forFrameRect: p.frame).size), animate: false)
        } else { dock = []; p.center() }
        p.setFrameAutosaveName(Self.autosaveName)
        // The Dock or the menu bar changed size, or a display came or went: a docked window follows its edge.
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.redock() }
        }

        let b = MirrorBarPanel(chrome: chrome)
        b.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        bar = b
        chrome.window = p
        chrome.barPanel = b

        setOnTop(session.onTop)
        NSApp.activate()
        p.makeKeyAndOrderFront(nil)
        attachBar()
        chrome.start()
        chrome.apply()
    }

    private static func title(for session: MirrorSession) -> String {
        session.isCamera ? tr("Phone camera") : (AppModel.shared.phoneName ?? tr("Phone screen"))
    }

    private static func minContent(for a: CGSize) -> CGSize {
        let ratio = a.width / max(a.height, 1)
        let minVideoW: CGFloat = ratio >= 1 ? 260 : 180
        return MirrorFrame.content(forVideo: CGSize(width: minVideoW, height: minVideoW / ratio))
    }

    /// Initial window content rect: the screen as large as fits, plus the frame.
    static func contentRect(for a: CGSize) -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxH = screen.height * 0.82 - MirrorFrame.top - MirrorFrame.bottom - MirrorBarPanel.reserve
        let maxW = screen.width * 0.7 - MirrorFrame.side * 2
        let ratio = a.width / max(a.height, 1)
        var h = maxH, w = h * ratio
        if w > maxW { w = maxW; h = w / ratio }
        let c = MirrorFrame.content(forVideo: CGSize(width: w.rounded(), height: h.rounded()))
        return NSRect(origin: .zero, size: c)
    }

    func bringToFront() {
        guard let panel else { return }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        attachBar()
    }

    var windowNumber: Int { panel?.windowNumber ?? 0 }

    func setOnTop(_ on: Bool) {
        panel?.level = on ? .floating : .normal
        bar?.level = panel?.level ?? .normal
    }

    // MARK: Control capsule

    /// (Re)attach the capsule panel as a child, so it moves, changes Space and enters full screen with the window.
    private func attachBar() {
        guard let panel, let bar, panel.isVisible, !panel.isMiniaturized else { return }
        if bar.parent !== panel { panel.addChildWindow(bar, ordered: .above) }
        bar.level = panel.level
        bar.place(under: panel)
        bar.orderFront(nil)
    }

    private func detachBar() {
        guard let panel, let bar else { return }
        if bar.parent === panel { panel.removeChildWindow(bar) }
        bar.orderOut(nil)
    }

    func windowDidResize(_ notification: Notification) { if let panel { bar?.place(under: panel) } }
    /// The capsule follows the window as its child; re-place only when a screen-edge fallback flips (no per-tick jitter).
    func windowDidMove(_ notification: Notification) {
        if let panel, let bar, bar.needsPlacing(under: panel) { bar.place(under: panel) }
        // Our own frame changes (`pendingVideo`) are not the user's drag, even with the button down.
        if dragWatch != nil, pendingVideo == nil { movedWhilePressed = true }
    }

    // MARK: Docking to a screen edge

    /// AppKit has no "drag ended" for a window, and the mouse-up of a window drag never reaches the app. So: a press
    /// that begins in this window is followed until the button comes up; if the window moved meanwhile, that was a drag,
    /// and it ends in a snap to a close screen edge, or in letting go of the dock. Only presses that began here count:
    /// the button state is global, and the user may be clicking in another app while this window re-fits itself.
    private func watchPress() {
        guard dragWatch == nil else { return }
        movedWhilePressed = false
        dragWatch = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: .milliseconds(40))
                if Task.isCancelled { return }
            } while NSEvent.pressedMouseButtons & 1 != 0
            guard let self else { return }
            self.dragWatch = nil
            if self.movedWhilePressed { self.dragEnded() }
        }
    }

    private func dragEnded() {
        guard let panel, canResize, let vis = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = panel.frame
        let reach = Motion.MirrorWindow.snapDistance
        var edges: MirrorDock = []
        if abs(f.minX - vis.minX) <= reach { edges.insert(.left) } else if abs(f.maxX - vis.maxX) <= reach { edges.insert(.right) }
        if abs(f.maxY - vis.maxY) <= reach { edges.insert(.top) }
        else if abs(f.minY - (vis.minY + MirrorBarPanel.reserve)) <= reach { edges.insert(.bottom) }
        dock = edges
        guard !edges.isEmpty else { return }
        f.origin = anchored(f, in: vis)
        move(to: f, video: nil, animate: true)
    }

    /// `f` moved flush against the docked edges of `vis` (the other axis is left alone).
    private func anchored(_ f: NSRect, in vis: NSRect) -> NSPoint {
        var o = f.origin
        if dock.contains(.left) { o.x = vis.minX } else if dock.contains(.right) { o.x = vis.maxX - f.width }
        // Bottom: room is left under the window for the capsule, so it never has to tuck over the picture's gesture edge.
        if dock.contains(.top) { o.y = vis.maxY - f.height } else if dock.contains(.bottom) { o.y = vis.minY + MirrorBarPanel.reserve }
        return NSPoint(x: o.x.rounded(), y: o.y.rounded())
    }

    /// ⌃⌘← / ⌃⌘→ and the More menu: dock to that side; again on the same side lets go and centres the window.
    func toggleDock(_ side: MirrorDock) {
        guard let panel, canResize, let vis = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = panel.frame
        let release = dock.contains(side)
        dock.subtract(.sides)
        if release { f.origin.x = (vis.midX - f.width / 2).rounded() } else { dock.formUnion(side.intersection(.sides)) }
        f.origin.y = min(max(f.origin.y, vis.minY + MirrorBarPanel.reserve), vis.maxY - f.height)
        f.origin = anchored(f, in: vis)
        move(to: f, video: nil, animate: true)
    }

    /// The screen changed under a docked window: back to its edges, without animation. The new screen can also be
    /// smaller than the window (the Dock moved from the side to the bottom, a lower resolution): anchoring alone would
    /// then push the far side, title bar included, off screen. So a window that no longer fits is re-fitted first
    /// (same aspect, same clamps as every other resize), and the axis no edge holds is kept on screen.
    private func redock() {
        guard let panel, canResize, !dock.isEmpty, pendingVideo == nil,
              let vis = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = panel.frame
        if f.width > vis.width || f.height > vis.height - MirrorBarPanel.reserve {
            setVideoSize(videoSize(ofContent: panel.contentLayoutRect.size), animate: false)
            return
        }
        f.origin.x = min(max(f.origin.x, vis.minX), vis.maxX - f.width)
        f.origin.y = min(max(f.origin.y, vis.minY + MirrorBarPanel.reserve), vis.maxY - f.height)
        f.origin = anchored(f, in: vis)
        move(to: f, video: nil, animate: false)
    }

    /// False in full screen, where the system owns the frame.
    var canResize: Bool { panel.map { !$0.styleMask.contains(.fullScreen) } ?? false }
    func windowDidChangeScreen(_ notification: Notification) { if let panel { bar?.place(under: panel) } }
    func windowWillMiniaturize(_ notification: Notification) { detachBar() }
    func windowDidDeminiaturize(_ notification: Notification) { attachBar() }
    func windowDidEnterFullScreen(_ notification: Notification) { attachBar() }
    func windowDidExitFullScreen(_ notification: Notification) { attachBar() }

    // MARK: Size

    /// Keep the window's long edge, re-fit to the new aspect (rotation / camera flip).
    func videoSizeChanged(width: Int, height: Int) {
        guard let panel, width > 0, height > 0 else { return }
        if let session { panel.title = Self.title(for: session) }
        let a = CGSize(width: width, height: height)
        guard a.width / a.height != aspect.width / aspect.height else { return }
        aspect = a
        panel.contentMinSize = Self.minContent(for: a)
        guard !panel.styleMask.contains(.fullScreen) else { return }
        let cur = videoSize(ofContent: panel.contentLayoutRect.size)
        let long = max(cur.width, cur.height)
        let ratio = a.width / a.height
        let video = ratio >= 1 ? CGSize(width: long, height: long / ratio) : CGSize(width: long * ratio, height: long)
        setVideoSize(video, animate: true)
    }

    @discardableResult
    func step(_ s: SizeStep) -> Bool {
        guard let panel, !panel.styleMask.contains(.fullScreen) else { return false }
        // Held ⌘± repeats while the frame is still animating: step from where it is going, not from the in-flight frame.
        let cur = pendingVideo ?? videoSize(ofContent: panel.contentLayoutRect.size)
        let target: CGSize
        switch s {
        case .larger: target = CGSize(width: cur.width * Motion.MirrorWindow.sizeStep, height: cur.height * Motion.MirrorWindow.sizeStep)
        case .smaller: target = CGSize(width: cur.width / Motion.MirrorWindow.sizeStep, height: cur.height / Motion.MirrorWindow.sizeStep)
        case .actual:
            // Actual size: one phone pixel per display pixel, as long as it fits; otherwise the default fit.
            let scale = panel.backingScaleFactor
            if let i = session?.info, i.width > 0, i.height > 0 {
                target = CGSize(width: CGFloat(i.width) / scale, height: CGFloat(i.height) / scale)
            } else {
                target = videoSize(ofContent: Self.contentRect(for: aspect).size)
            }
        }
        setVideoSize(target, animate: true)
        return true
    }

    /// Video size the running frame animation is heading to (nil when settled), and a counter so an interrupted
    /// animation's completion doesn't clear a newer target.
    private var pendingVideo: CGSize?
    private var animationGeneration = 0

    /// Clamp to the screen and the minimum, keep the window centred where it is, then resize. Animated through the
    /// window's animator: asynchronous (never `setFrame(animate: true)`, which runs a blocking loop on the main thread
    /// and stalls input). Reduce Motion: instant.
    private func setVideoSize(_ want: CGSize, animate: Bool) {
        guard let panel else { return }
        let ratio = aspect.width / max(aspect.height, 1)
        let vis = (panel.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let maxW = vis.width * 0.95 - MirrorFrame.side * 2
        let maxH = vis.height * 0.95 - MirrorFrame.top - MirrorFrame.bottom - MirrorBarPanel.reserve
        let minW = videoSize(ofContent: panel.contentMinSize).width
        var w = max(minW, min(want.width, maxW, maxH * ratio))
        var h = w / ratio
        if h > maxH { h = maxH; w = h * ratio }
        let content = MirrorFrame.content(forVideo: CGSize(width: w.rounded(), height: h.rounded()))
        var f = panel.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        f.origin = NSPoint(x: (panel.frame.midX - f.width / 2).rounded(), y: (panel.frame.midY - f.height / 2).rounded())
        if let screen = (panel.screen ?? NSScreen.main)?.visibleFrame {
            f.origin.x = min(max(f.origin.x, screen.minX), screen.maxX - f.width)
            // Leave room under the window for the capsule, so it never has to tuck over the picture's gesture edge.
            f.origin.y = min(max(f.origin.y, screen.minY + MirrorBarPanel.reserve), screen.maxY - f.height)
            // Docked: the window grows and shrinks from its edge, not from its centre.
            f.origin = anchored(f, in: screen)
        }
        move(to: f, video: CGSize(width: w.rounded(), height: h.rounded()), animate: animate)
    }

    /// Moves / resizes the window. Animated through the window's animator: asynchronous (never
    /// `setFrame(animate: true)`, which runs a blocking loop on the main thread and stalls input). Reduce Motion:
    /// instant. `video`: the picture size a resize is heading to; a plain move (docking) keeps the size and passes nil.
    private func move(to f: NSRect, video: CGSize?, animate: Bool) {
        guard let panel else { return }
        guard f != panel.frame else { pendingVideo = nil; return }
        if !animate || Motion.systemReduceMotion {
            pendingVideo = nil
            panel.setFrame(f, display: true)
            bar?.place(under: panel)
            return
        }
        pendingVideo = video ?? videoSize(ofContent: panel.contentRect(forFrameRect: f).size)
        animationGeneration += 1
        let gen = animationGeneration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.MirrorWindow.frameDuration
            ctx.timingFunction = Motion.MirrorWindow.frameTiming
            panel.animator().setFrame(f, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.animationGeneration else { return }
                self.pendingVideo = nil
                if let p = self.panel { self.bar?.place(under: p) }
            }
        }
    }

    /// A restored frame from another stream: keep its height (and centre), fit the width to this aspect.
    private func refit(_ p: NSWindow, to a: CGSize) {
        let v = videoSize(ofContent: p.contentRect(forFrameRect: p.frame).size)
        let ratio = a.width / max(a.height, 1)
        let content = MirrorFrame.content(forVideo: CGSize(width: (v.height * ratio).rounded(), height: v.height.rounded()))
        var f = p.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        f.origin = NSPoint(x: (p.frame.midX - f.width / 2).rounded(), y: p.frame.minY)
        p.setFrame(f, display: false)
    }

    /// Zoom (the green button / double-click): the largest phone-shaped frame that fits, not a letterboxed full screen.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        let ratio = aspect.width / max(aspect.height, 1)
        let avail = videoSize(ofContent: window.contentRect(forFrameRect: newFrame).size)
        var h = avail.height - MirrorBarPanel.reserve, w = h * ratio
        if w > avail.width { w = avail.width; h = w / ratio }
        let content = MirrorFrame.content(forVideo: CGSize(width: w.rounded(), height: h.rounded()))
        var f = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        f.origin = NSPoint(x: (newFrame.midX - f.width / 2).rounded(), y: newFrame.maxY - f.height)
        return f
    }

    private func videoSize(ofContent c: CGSize) -> CGSize {
        CGSize(width: max(1, c.width - MirrorFrame.side * 2), height: max(1, c.height - MirrorFrame.top - MirrorFrame.bottom))
    }

    /// Keep the screen's aspect while resizing, with the frame added on (a plain `contentAspectRatio` would
    /// stretch the frame along with the picture).
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let ratio = aspect.width / max(aspect.height, 1)
        let proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let current = sender.contentRect(forFrameRect: sender.frame).size
        let v = videoSize(ofContent: proposed)
        let heightDriven = abs(proposed.height - current.height) > abs(proposed.width - current.width)
        let video = heightDriven ? CGSize(width: v.height * ratio, height: v.height)
                                 : CGSize(width: v.width, height: v.width / ratio)
        let content = MirrorFrame.content(forVideo: CGSize(width: video.width.rounded(), height: video.height.rounded()))
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }

    // MARK: Close

    func close(notify: Bool) {
        guard let panel else { return }
        closing = !notify
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        let notify = !closing
        chrome.stop()
        dragWatch?.cancel(); dragWatch = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        detachBar()
        bar?.close()
        bar = nil
        panel?.delegate = nil
        panel?.onLeftMouseDown = nil
        panel?.contentView = nil
        panel = nil
        session?.popoutClosed(notify: notify)
    }
}
