import AppKit
import Observation
import SwiftUI

/// Per-layout "collapse sidebar" / "hide phone" state, persisted as `droiddock.sidebarCollapsed.<layout>` and
/// `droiddock.phoneHidden.<layout>`. Phone tabs uses the phone as the sidebar, so there collapsing the sidebar and
/// hiding the phone are the same switch (stored under `phoneHidden`). Minimal has no sidebar (phone in a popover).
@Observable @MainActor
final class ShellChrome {
    static let shared = ShellChrome()

    /// The sub-screen last open under each phone-tabs tab, so a tab click and the Go menu land on the same screen.
    var lastSub: [PhoneTabsShell.Tab: Destination] = [:]

    private var collapsed: [String: Bool] = [:]
    private var hidden: [String: Bool] = [:]

    /// NavigationSplitView autosaves its column widths under one key; a stale value from the previous session or layout would
    /// override each layout's own ideal width, so start every launch clean (`SplitWidth` sets the width on a layout switch).
    private static let splitKey = "NSSplitView Subview Frames main, SidebarNavigationSplitView"

    private init() {
        let d = UserDefaults.standard
        d.removeObject(forKey: Self.splitKey)
        for l in AppLayout.allCases {
            collapsed[l.rawValue] = d.bool(forKey: "droiddock.sidebarCollapsed.\(l.rawValue)")
            hidden[l.rawValue] = d.bool(forKey: "droiddock.phoneHidden.\(l.rawValue)")
        }
    }

    /// Layouts whose sidebar is the phone itself.
    static func phoneIsSidebar(_ l: AppLayout) -> Bool { l == .phoneTabs }
    /// Layouts with a list sidebar that collapses to an icon rail (⌃⌘S). Minimal has no sidebar at all.
    static func hasRail(_ l: AppLayout) -> Bool { l == .classic || l == .grouped }

    /// Minimal keeps the phone card in a popover under the toolbar's device chip. Not persisted: it opens on demand
    /// (chip click, View › Show Phone, "Pair a phone").
    var minimalPhoneOpen = false

    /// When the layout last changed. Not observed by views.
    @ObservationIgnored var layoutSwitchedAt = Date.distantPast

    // MARK: Write-backs from the split view and the inspector

    /// The buttons, menus and shortcuts call `setPhoneHidden` / `toggleSidebar` directly and are never filtered. What
    /// arrives through a `NavigationSplitView` or `.inspector` binding is the framework reporting its own state, and it
    /// is the user's doing in one case only: a divider dragged shut (or open). So it counts only during a pointer event,
    /// and not while the split view re-syncs: just after a layout switch, during a window resize (that drag is a pointer
    /// event too), or just after a width breakpoint moved a column. Saving one of those would turn "hidden because the
    /// window is narrow" into "hidden for good".
    var acceptsWriteback: Bool {
        let now = Date()
        return now.timeIntervalSince(layoutSwitchedAt) > 1.0 && now.timeIntervalSince(narrowChangedAt) > 0.6
            && Motion.isPointerEvent && !(WindowControl.mainWindow?.inLiveResize ?? false)
    }

    /// The phone column's visibility as the framework reports it. A report of what is already on screen changes nothing,
    /// whatever the saved preference says: it must not save a temporary fold, nor ask the window to grow (a write-back can
    /// arrive inside a layout pass, and resizing the window from there is what crashed 3.7.0).
    func phoneWroteBack(_ l: AppLayout, hidden v: Bool) {
        guard v != effectivePhoneHidden(l), acceptsWriteback else { return }
        setPhoneHidden(l, v)
    }

    /// Classic / Grouped: the sidebar column was dragged shut. It has no hidden state there; it folds to its rail.
    func sidebarWroteBack(_ l: AppLayout, hidden v: Bool) {
        guard v, acceptsWriteback else { return }
        toggleSidebar(l)
    }

    // MARK: Width breakpoints

    /// What the current window width takes away from the layout the user asked for. Nothing here is saved: widen the
    /// window and the column comes back. The phone panel goes first (Dashboard carries the phone while it is hidden), then
    /// the sidebar folds to its icon rail; the detail column never drops below `LayoutMetrics.detailMin`.
    struct Narrow: Equatable {
        /// The layout this was worked out for. Part of the observed value: kept beside it, unobserved, a view that asked
        /// about another layout never read `narrow` at all, and so never folded after a live layout switch.
        var layout: AppLayout
        var hidesPhone = false
        var rail = false
    }
    private var narrow = Narrow(layout: ShellChrome.currentLayout)
    @ObservationIgnored private var windowWidth: CGFloat = .infinity
    @ObservationIgnored private var narrowChangedAt = Date.distantPast

    static func narrow(_ l: AppLayout, width: CGFloat, phoneHidden: Bool, collapsed: Bool) -> Narrow {
        var n = Narrow(layout: l)
        switch l {
        case .phoneTabs:
            n.hidesPhone = !phoneHidden && width < LayoutMetrics.minWidth(l, phoneHidden: false, collapsed: false)
        case .classic:
            n.hidesPhone = !phoneHidden && width < LayoutMetrics.minWidth(l, phoneHidden: false, collapsed: collapsed)
            n.rail = !collapsed && width < LayoutMetrics.minWidth(l, phoneHidden: phoneHidden || n.hidesPhone, collapsed: false)
        case .grouped:
            n.rail = !collapsed && width < LayoutMetrics.minWidth(l, phoneHidden: true, collapsed: false)
        case .minimal:
            break
        }
        return n
    }

    /// The window's content width changed (RootView reports every change, so the common case must stay cheap). Reads the
    /// layout itself: the caller's closure is kept across a layout switch and would still name the layout it was built in.
    func windowWidthChanged(_ w: CGFloat) {
        windowWidth = w
        refreshNarrow(Self.currentLayout)
    }

    /// Re-derive the breakpoint state. A change is applied on the next main-queue turn, outside the layout pass that
    /// reported the width, and never animated: a column that folds while the window edge is being dragged must land
    /// with the edge, not chase it.
    func refreshNarrow(_ l: AppLayout) {
        let want = Self.narrow(l, width: windowWidth, phoneHidden: isPhoneHidden(l) || !phoneFits(l), collapsed: collapsed[l.rawValue] ?? false)
        guard want != narrow else { return }
        DispatchQueue.main.async { [self] in
            let now = Self.narrow(l, width: windowWidth, phoneHidden: isPhoneHidden(l) || !phoneFits(l), collapsed: collapsed[l.rawValue] ?? false)
            guard now != narrow, l == Self.currentLayout else { return }
            narrowChangedAt = Date()
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { narrow = now }
        }
    }

    func isPhoneHidden(_ l: AppLayout) -> Bool { hidden[l.rawValue] ?? false }

    /// The phone panel is shown only if the user wants it AND the screen and the window can hold the layout with it. When
    /// they can't, the panel auto-hides instead of the sidebar being clipped (the saved preference is untouched).
    func effectivePhoneHidden(_ l: AppLayout) -> Bool {
        isPhoneHidden(l) || !phoneFits(l) || (narrow.layout == l && narrow.hidesPhone)
    }

    /// Can the screen hold `l` with its phone panel shown? (Width only, ignoring the user's preference.) A "show phone"
    /// control is disabled when this is false: turning the preference on would change nothing on screen.
    func phoneFits(_ l: AppLayout) -> Bool {
        let rawCollapsed = Self.phoneIsSidebar(l) ? false : (collapsed[l.rawValue] ?? false)
        return LayoutMetrics.minWidth(l, phoneHidden: false, collapsed: rawCollapsed) <= WindowFit.availableWidth()
    }

    /// The narrowest the window can be dragged in `l`: the width at which the breakpoints have folded everything that
    /// folds (phone hidden, sidebar a rail) and the detail column still keeps its toolbar and titles unclipped.
    func floorWidth(_ l: AppLayout) -> CGFloat {
        min(LayoutMetrics.minWidth(l, phoneHidden: true, collapsed: true), WindowFit.availableWidth())
    }

    /// The width at which `l` shows everything the user has turned on (phone panel, full sidebar). Asking for a column
    /// (show phone, expand sidebar, switching to the layout) grows the window to this; dragging it narrower folds columns.
    func preferredWidth(_ l: AppLayout) -> CGFloat {
        let raw = Self.phoneIsSidebar(l) ? false : (collapsed[l.rawValue] ?? false)
        return min(LayoutMetrics.minWidth(l, phoneHidden: isPhoneHidden(l) || !phoneFits(l), collapsed: raw), WindowFit.availableWidth())
    }

    /// As shown: the user's choice, or a sidebar the window is too narrow to show in full.
    func isCollapsed(_ l: AppLayout) -> Bool {
        if Self.phoneIsSidebar(l) { return effectivePhoneHidden(l) }
        return (collapsed[l.rawValue] ?? false) || (narrow.layout == l && narrow.rail)
    }

    func setPhoneHidden(_ l: AppLayout, _ v: Bool) {
        if hidden[l.rawValue] != v {
            withDDPointerAnimation(Motion.expand) { hidden[l.rawValue] = v }
            UserDefaults.standard.set(v, forKey: "droiddock.phoneHidden.\(l.rawValue)")
        }
        // "Show" always makes room, also when the phone is on but folded away by a narrow window.
        if !v { makeRoom(l) }
        if l == Self.currentLayout { refreshNarrow(l) }
    }

    /// Grow the window for a column that was just asked for. On the next main-queue turn, never in the caller: the caller
    /// is a binding setter (a toolbar toggle, the inspector, the split view), and SwiftUI may run those inside a view
    /// update or a layout pass, where `setFrame` re-enters sizing. Queued ahead of `refreshNarrow`'s own turn, so the
    /// breakpoints are worked out for the grown window.
    private func makeRoom(_ l: AppLayout) {
        guard l == Self.currentLayout else { return }
        DispatchQueue.main.async { [self] in
            if l == Self.currentLayout { WindowFit.grow(to: preferredWidth(l)) }
        }
    }

    func setCollapsed(_ l: AppLayout, _ v: Bool) {
        if Self.phoneIsSidebar(l) { setPhoneHidden(l, v); return }
        let before = WindowControl.mainWindow
        let frame = before?.frame
        if collapsed[l.rawValue] != v {
            withDDPointerAnimation(Motion.expand) { collapsed[l.rawValue] = v }
            UserDefaults.standard.set(v, forKey: "droiddock.sidebarCollapsed.\(l.rawValue)")
        }
        if !v { makeRoom(l) }
        if l == Self.currentLayout { refreshNarrow(l) }
        keepWindowSize(before, frame)
    }

    /// Collapsing only moves the sidebar divider: the window must keep its frame. SwiftUI re-derives the split view's
    /// minimum size when the column widths change, and (seen live) can pull the window with it, so put it back.
    private func keepWindowSize(_ w: NSWindow?, _ frame: NSRect?) {
        guard let w, let frame, !w.isMiniaturized, !w.styleMask.contains(.fullScreen) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            if WindowFit.recentlyFitted { return }
            if w.frame != frame, !w.inLiveResize, !w.isZoomed { dlog("window frame drifted \(w.frame) -> restoring \(frame)"); w.setFrame(frame, display: true) }
        }
    }

    func toggleSidebar(_ l: AppLayout) { setCollapsed(l, !isCollapsed(l)) }
    /// Toggles what is on screen: a phone folded away by a narrow window is "hidden", so the toggle shows it (and grows the window).
    func togglePhone(_ l: AppLayout) { setPhoneHidden(l, !effectivePhoneHidden(l)) }

    static var currentLayout: AppLayout {
        AppLayout(rawValue: UserDefaults.standard.string(forKey: AppLayout.defaultsKey) ?? "") ?? .phoneTabs
    }
}

/// The toolbar's sidebar button, in the system's place: over the sidebar while it is open, at the start of the detail's
/// toolbar while it is hidden or a rail (which is too narrow to hold it). It replaces the system toggle, whose click
/// arrives as a split-view write-back and so cannot be told from the framework re-syncing: that one ignored a click just
/// after a resize, and never answered VoiceOver or the keyboard. This one calls `ShellChrome` directly.
struct SidebarToggleItem: ToolbarContent {
    enum Host { case sidebar, detail }
    let layout: AppLayout
    let host: Host
    @State private var chrome = ShellChrome.shared

    private var label: String {
        if ShellChrome.phoneIsSidebar(layout) { return chrome.effectivePhoneHidden(layout) ? tr("Show phone") : tr("Hide phone") }
        return chrome.isCollapsed(layout) ? tr("Expand sidebar") : tr("Collapse sidebar")
    }
    private var shortcut: String { ShellChrome.phoneIsSidebar(layout) ? "⌥⌘S" : "⌃⌘S" }

    var body: some ToolbarContent {
        if chrome.isCollapsed(layout) == (host == .detail) {
            ToolbarItem(placement: host == .detail ? .navigation : .automatic) {
                Button { chrome.toggleSidebar(layout) } label: { Label(label, systemImage: "sidebar.leading") }
                    .disabled(ShellChrome.phoneIsSidebar(layout) && !chrome.phoneFits(layout))
                    .help("\(label)  \(shortcut)")
            }
        }
    }
}

/// Per-layout widths: the sum of the columns that are on screen plus the narrowest detail that keeps toolbars
/// and titles unclipped. These are the shell's breakpoints (see `ShellChrome.Narrow`): Phone tabs shows the phone from
/// 1000 pt; Classic shows list + phone from 1160, list alone from 860 (rail + phone from 1024); Grouped shows its full
/// sidebar from 940; below those the column folds, down to the floor (700 / 724 / 724 / 680). Settings' inner sidebar collapses to a menu below `SettingsScreen.compactBelow`, so the
/// detail minimum does not have to include it.
enum LayoutMetrics {
    static let detailMin: CGFloat = 640
    /// The phone-card column is the same width in every layout (phone-tabs/minimal/grouped sidebar, classic inspector).
    static let phoneMin: CGFloat = 300, phoneIdeal: CGFloat = 320, phoneMax: CGFloat = 360
    /// Classic's list-only sidebar.
    static let listMin: CGFloat = 220, listIdeal: CGFloat = 240, listMax: CGFloat = 280
    /// Collapsed icon rail (`SidebarRail`). The window buttons end at 73 pt: any narrower and they touch the divider.
    static let railWidth: CGFloat = 84
    /// Card margin from every column edge, in every host.
    static let cardInset: CGFloat = 12
    static let inspectorMin = phoneMin

    static func minWidth(_ l: AppLayout, phoneHidden: Bool, collapsed: Bool) -> CGFloat {
        switch l {
        case .phoneTabs: return phoneHidden ? 700 : phoneMin + 700
        case .classic: return (collapsed ? railWidth : listMin) + detailMin + (phoneHidden ? 0 : phoneMin)
        case .grouped: return (collapsed ? railWidth : phoneMin) + detailMin
        case .minimal: return 680   // one full-width column; the dock (~9 icons + More) needs ~460
        }
    }
}

/// Grows (never shrinks, never animates) the main window to a width, clamped to the screen's visible frame and kept on-screen.
@MainActor
enum WindowFit {
    private static var lastFit = Date.distantPast
    static var recentlyFitted: Bool { Date().timeIntervalSince(lastFit) < 1.2 }

    static func availableWidth() -> CGFloat {
        (WindowControl.mainWindow?.screen ?? NSScreen.main)?.visibleFrame.width ?? 1440
    }

    static func grow(to want: CGFloat) {
        guard let w = WindowControl.mainWindow, !w.styleMask.contains(.fullScreen), !w.isMiniaturized,
              let vis = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = w.frame
        let target = min(want, vis.width)
        guard f.width < target - 0.5 else { return }
        f.size.width = target
        f.size.height = min(f.height, vis.height)
        if f.maxX > vis.maxX { f.origin.x = vis.maxX - f.width }
        if f.minX < vis.minX { f.origin.x = vis.minX }
        if f.minY < vis.minY { f.origin.y = vis.minY }
        if f.maxY > vis.maxY { f.origin.y = vis.maxY - f.height }
        lastFit = Date()
        // Never `animate: true`: that runs a synchronous nested animation loop on the main thread (see RootView).
        w.setFrame(f, display: true)
    }
}
