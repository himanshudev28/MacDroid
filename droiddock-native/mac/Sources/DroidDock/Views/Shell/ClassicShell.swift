import SwiftUI

/// Classic: a Finder/Mail-style three-pane window. The sidebar holds no phone card; the phone is one device row at the
/// top (like an iPhone under Finder's Locations), followed by foldable sections with live counts. The card itself lives
/// only in the trailing inspector, which the device row and the toolbar toggle open.
/// The split view itself is `MainShell`'s; this layout supplies its columns (`ClassicSidebar`, `ClassicDetail`).
struct ClassicSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var chrome = ShellChrome.shared
    /// Folded section titles (English keys), `|`-separated. Per layout, so Grouped's folds don't leak in.
    @AppStorage("droiddock.classic.foldedSections") private var foldedRaw = ""

    private var collapsed: Bool { chrome.isCollapsed(.classic) }
    private static var titledGroups: [(title: String, items: [Destination])] { Destination.classicGroups.filter { !$0.title.isEmpty } }
    private static var untitled: [Destination] { Destination.classicGroups.filter { $0.title.isEmpty }.flatMap(\.items) }

    var body: some View {
        Group {
            if collapsed {
                SidebarRail(groups: Destination.classicGroups.map(\.items), topHeight: ClassicDeviceRow.railHeight) {
                    ClassicDeviceRow(compact: true)
                }
            } else {
                list
            }
        }
        // Ours instead (`SidebarToggleItem`), here while the list is open and in the detail's toolbar beside the rail.
        .toolbar(removing: .sidebarToggle)
        .toolbar { SidebarToggleItem(layout: .classic, host: .sidebar) }
        // ⌘-shortcuts, the Go menu and the command bar can land on a screen inside a folded section: unfold it so the
        // selection is never hidden. Unanimated for keys (withDDPointerAnimation checks the event). `initial`: a selection
        // already inside a folded section when the sidebar appears (launch, layout switch) unfolds too.
        .onChange(of: model.selection, initial: true) { _, d in
            guard let g = Self.titledGroups.first(where: { $0.items.contains(d) }), folded.contains(g.title) else { return }
            withDDPointerAnimation(Motion.expand) { setFolded(g.title, false) }
        }
        .navigationSplitViewColumnWidth(min: collapsed ? LayoutMetrics.railWidth : LayoutMetrics.listMin,
                                        ideal: collapsed ? LayoutMetrics.railWidth : LayoutMetrics.listIdeal,
                                        max: collapsed ? LayoutMetrics.railWidth : LayoutMetrics.listMax)
    }

    private var list: some View {
        @Bindable var m = model
        return List(selection: Binding(get: { m.selection },
                                       set: { v in if let v { withDDPointerAnimation(Motion.screen) { model.selection = v } } })) {
            Section { ClassicDeviceRow() }
            Section { ForEach(Self.untitled) { d in row(d) } }
            ForEach(Self.titledGroups, id: \.title) { group in
                Section(isExpanded: expanded(group.title)) {
                    ForEach(group.items) { d in row(d) }
                } header: {
                    header(group.title, items: group.items)
                }
            }
            Section { row(.settings) }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, .medium)
    }

    // MARK: Rows

    @ViewBuilder private func row(_ d: Destination) -> some View {
        switch d {
        case .transfers, .mirror, .camera:
            // Finder-style: a live mark trails the row (a progress ring while something is moving, a green dot while the
            // phone is streaming) instead of a bare count. The rail carries the same marks (`RailMark`).
            HStack(spacing: DD.Space.xs) {
                Label(d.title, systemImage: d.symbol)
                Spacer(minLength: 0)
                if d == .transfers { TransferProgressRing() } else { MirrorLiveDot(size: 7, only: d) }
            }
            .tag(d).help(d.helpText)
        default:
            Label(d.title, systemImage: d.symbol).badge(badge(d)).tag(d)
                .help(d.helpText)
        }
    }

    private func badge(_ d: Destination) -> Int {
        switch d {
        case .notifications: model.notifications.count
        case .transfers: model.activeTransferCount
        default: 0
        }
    }

    /// Section header. A folded section that hides a badge shows a small accent dot, so unread items aren't buried.
    private func header(_ title: String, items: [Destination]) -> some View {
        let hidden = folded.contains(title) && items.contains { badge($0) > 0 }
        return HStack(spacing: 6) {
            Text(tr(title))
            if hidden {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                    .ddTransition(.scale(scale: 0.5).combined(with: .opacity))
                    .accessibilityHidden(true)
            }
        }
        .ddAnimation(Motion.select, value: hidden)
    }

    // MARK: Folding

    private var folded: Set<String> { Set(foldedRaw.split(separator: "|").map(String.init)) }

    private func setFolded(_ title: String, _ on: Bool) {
        var s = folded
        if on { s.insert(title) } else { s.remove(title) }
        let raw = s.sorted().joined(separator: "|")
        if raw != foldedRaw { foldedRaw = raw }
    }

    private func expanded(_ title: String) -> Binding<Bool> {
        Binding(get: { !folded.contains(title) },
                set: { open in withDDPointerAnimation(Motion.expand) { setFolded(title, !open) } })
    }
}

// MARK: - Device row

/// The phone as one sidebar row: glyph with a status dot, name, and a status line (transport and battery when linked).
/// Click toggles the phone inspector; drop files on it to send them (like dropping on a device in Finder).
struct ClassicDeviceRow: View {
    @Environment(AppModel.self) private var model
    @State private var chrome = ShellChrome.shared
    @State private var hovering = false
    @State private var dropTargeted = false
    /// Icon-rail form: only the glyph and its status dot.
    var compact = false
    static let railGlyph: CGFloat = 36, railHeight: CGFloat = 40

    private enum Phase: Equatable { case connected, reconnecting, offline, unpaired }

    private var isPaired: Bool {
        (model.config?.deviceName?.isEmpty == false) || model.config?.deviceGuid != nil
    }
    private var phase: Phase {
        if model.isConnected { return .connected }
        if !isPaired { return .unpaired }
        return model.isReconnecting ? .reconnecting : .offline
    }
    private var panelOpen: Bool { !chrome.effectivePhoneHidden(.classic) }
    /// The screen is too narrow for list + detail + inspector, so the panel stays auto-hidden whatever is clicked.
    private var panelFits: Bool {
        LayoutMetrics.minWidth(.classic, phoneHidden: false, collapsed: chrome.isCollapsed(.classic)) <= WindowFit.availableWidth()
    }

    private var name: String {
        switch phase {
        case .unpaired: tr("Pair your phone")
        default: model.wifi.phoneName.flatMap { $0.isEmpty ? nil : $0 } ?? tr("Phone")
        }
    }
    private var status: String {
        switch phase {
        case .connected: model.pillTransport.title
        case .reconnecting: tr("Reconnecting…")
        case .offline: tr("Not connected")
        case .unpaired: tr("Waiting for phone")
        }
    }
    private var dotColor: Color {
        switch phase {
        case .connected: DD.ok
        case .reconnecting: DD.warn
        case .offline, .unpaired: DD.faint
        }
    }

    var body: some View {
        Button(action: activate) {
            if compact { railBody } else { fullBody }
        }
            .buttonStyle(PressableButtonStyle())
            .onHover { h in withDDHover(entering: h) { hovering = h } }
            .dropDestination(for: URL.self) { urls, _ in
                guard model.isConnected else { model.toast(.info, tr("Link your phone to send files")); return false }
                ShellActions.sendFiles(urls)
                Haptics.generic()
                return true
            } isTargeted: { t in withDDHover(entering: t) { dropTargeted = t } }
            .contextMenu {
                Button(panelOpen ? tr("Hide phone") : tr("Show phone")) { activate() }.disabled(!panelFits)
                if model.isConnected {
                    Divider()
                    Button(tr("Send File…")) { ShellActions.pickAndSend() }
                    Button(tr("Ring Phone")) { ShellActions.toggleRing() }
                    Button(tr("Take Screenshot")) { ShellActions.screenshot() }
                }
            }
            .ddAnimation(Motion.state, value: phase)
            .ddAnimation(Motion.hover, value: panelOpen)
            .help(dropTargeted ? tr("Drop to send to phone") : "\(tr("Phone panel"))  ⌥⌘S")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(panelOpen ? [.isButton, .isSelected] : .isButton)
            .listRowInsets(compact ? EdgeInsets() : nil)
    }

    private var fullBody: some View {
        HStack(spacing: 10) {
            glyph(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: DD.Space.xs) {
                    Text(name).font(DD.Font.body).fontWeight(.semibold).foregroundStyle(DD.fg).lineLimit(1)
                        .contentTransition(.opacity)
                    PhoneLockGlyph(lock: model.lockGlyph, size: 9).foregroundStyle(DD.dim)
                }
                statusLine
            }
            Spacer(minLength: 0)
            // Panel affordance: shows on hover, and stays (accent) while the panel is open.
            Image(systemName: "sidebar.trailing")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(panelOpen ? Color.accentColor : DD.dim)
                .opacity(panelOpen || hovering ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(rowBackground(radius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// The chip itself lights up under the pointer (a halo around a filled tile reads as a second tile).
    private var railBody: some View {
        glyph(size: Self.railGlyph)
            .overlay {
                RoundedRectangle(cornerRadius: DD.Radius.md, style: .continuous)
                    .strokeBorder(dropTargeted ? Color.accentColor : .clear, lineWidth: 2)
            }
            .frame(maxWidth: .infinity, minHeight: Self.railHeight)
            .contentShape(Rectangle())
    }

    private var statusLine: some View {
        HStack(spacing: 4) {
            if phase == .connected {
                Image(systemName: model.pillTransport.symbol).font(.system(size: 9, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
            }
            Text(status).contentTransition(.opacity)
            if phase == .connected, let b = model.batteryPercent {
                Text(verbatim: "·").foregroundStyle(DD.faint)
                if model.isCharging {
                    Image(systemName: "bolt.fill").font(.system(size: 8)).foregroundStyle(DD.okText)
                        .ddTransition(.scale(scale: 0.6).combined(with: .opacity))
                }
                Text(verbatim: "\(b)%").monospacedDigit()
                    .foregroundStyle(b <= 20 && !model.isCharging ? DD.badText : DD.dim)
                    .contentTransition(.numericText(value: Double(b)))
                    .ddAnimation(Motion.select, value: b)
            }
        }
        .font(DD.Font.caption).foregroundStyle(DD.dim).lineLimit(1)
        .ddAnimation(Motion.select, value: model.isCharging)
    }

    private func glyph(size: CGFloat) -> some View {
        let tile = RoundedRectangle(cornerRadius: DD.Radius.md, style: .continuous)
        return Image(systemName: phase == .unpaired ? "qrcode" : "iphone")
            .font(.system(size: size * 0.55, weight: .regular))
            .symbolRenderingMode(.monochrome)
            // In the rail the glyph also says "panel open", as the expanded row's trailing mark does.
            .foregroundStyle(compact && panelOpen ? Color.accentColor : (phase == .connected ? DD.fg : DD.dim))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
            .background(tile.fill(compact && (hovering || dropTargeted) ? DD.panel3 : DD.panel2))
            .overlay(tile.strokeBorder(DD.containerEdge, lineWidth: DD.Size.hairline))
            .overlay(alignment: .bottomTrailing) {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
                    .accessibilityHidden(true)
            }
    }

    private func rowBackground(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.fill(dropTargeted ? Color.accentColor.opacity(0.14) : (hovering ? DD.hover : .clear))
            .overlay(shape.strokeBorder(dropTargeted ? Color.accentColor : .clear, lineWidth: 2))
    }

    private var accessibilityText: String {
        var s = "\(name), \(status)"
        if phase == .connected, let b = model.batteryPercent {
            s += ", " + tr("Battery {n} percent", ["n": b]) + (model.isCharging ? ", " + tr("charging") : "")
        }
        if let lock = model.lockGlyph { s += ", " + lock.title }
        return s
    }

    private func activate() {
        // A screen too narrow for the inspector keeps it auto-hidden; Dashboard then carries the phone instead.
        guard panelFits else { withDDPointerAnimation(Motion.screen) { model.selection = .dashboard }; return }
        chrome.setPhoneHidden(.classic, panelOpen)
    }
}

// MARK: - Detail

struct ClassicDetail: View {
    @Environment(AppModel.self) private var model
    @State private var chrome = ShellChrome.shared

    private var phonePanel: Binding<Bool> {
        // Only the inspector itself writes here (its buttons call ShellChrome directly), mostly to echo what it was told.
        Binding(get: { !chrome.effectivePhoneHidden(.classic) },
                set: { chrome.phoneWroteBack(.classic, hidden: !$0) })
    }

    var body: some View {
        ScreenView(destination: model.selection)
            .trailingToolbarItem { PhonePanelToggle(layout: .classic) }
            .inlineTitle(model.selection.title, subtitle: model.shellSubtitle)
            .toolbar {
                SidebarToggleItem(layout: .classic, host: .detail)
            }
            .inspector(isPresented: phonePanel) {
                CardColumn(inInspector: true) { PhoneCard() }
                    .inspectorColumnWidth(min: LayoutMetrics.phoneMin, ideal: LayoutMetrics.phoneIdeal, max: LayoutMetrics.phoneMax)
            }
    }
}
