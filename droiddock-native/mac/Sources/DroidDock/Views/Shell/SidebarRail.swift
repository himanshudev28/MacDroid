import SwiftUI

/// The collapsed sidebar of Classic and Grouped (⌃⌘S, or a window too narrow for the list): the same destinations in the
/// same groups as the expanded sidebar, as icons, with Settings at the foot of the column.
///
/// One native `List`, so selection, arrow keys, VoiceOver and the sidebar material stay the system's. Every row has a
/// fixed height, which lets the spare height go into one empty row above Settings.
struct SidebarRail<Top: View>: View {
    /// Destinations by group, in the expanded sidebar's order. Settings is not one of them: it is always last.
    let groups: [[Destination]]
    /// Height of `top`, 0 for none.
    var topHeight: CGFloat = 0
    /// What sits above the first group (Classic's device chip).
    @ViewBuilder var top: Top
    @Environment(AppModel.self) private var model

    /// Height left over above Settings in a column `height` tall.
    private func spare(_ height: CGFloat) -> CGFloat {
        let icons = groups.reduce(1) { $0 + $1.count }             // + Settings
        let gaps = groups.count + (topHeight > 0 ? 1 : 0)          // above every section but the first
        return height - RailMetrics.margins - topHeight - CGFloat(icons) * RailMetrics.row - CGFloat(gaps) * RailMetrics.sectionGap
    }

    var body: some View {
        @Bindable var m = model
        GeometryReader { g in
            let spare = spare(g.size.height)
            List(selection: Binding(get: { m.selection },
                                    set: { v in if let v { withDDPointerAnimation(Motion.screen) { model.selection = v } } })) {
                if topHeight > 0 {
                    Section { top.frame(maxWidth: .infinity).frame(height: topHeight).listRowInsets(EdgeInsets()) }
                }
                // The groups are told apart by the list's own gap between sections, as in the expanded sidebar.
                ForEach(Array(groups.enumerated()), id: \.offset) { _, items in
                    Section { ForEach(items) { d in RailIcon(destination: d).tag(d) } }
                }
                Section {
                    if spare >= RailMetrics.shortestRow {
                        Color.clear.frame(height: spare).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
                            .selectionDisabled().accessibilityHidden(true)
                    }
                    RailIcon(destination: .settings).tag(Destination.settings)
                }
            }
            .listStyle(.sidebar)
            .environment(\.sidebarRowSize, .small)
            // Padding, not a safe-area inset: rows that can scroll under the title bar make AppKit draw its hard line there.
            .padding(.top, RailMetrics.topMargin)
            .scrollIndicators(.never)
        }
    }
}

enum RailMetrics {
    /// Icon pitch. 15 icons, the gaps and Classic's chip fit the shortest window (600 pt) without scrolling.
    static let row: CGFloat = 30
    /// What `List(.sidebar)` puts between two sections without headers (measured), and the least it makes a row.
    static let sectionGap: CGFloat = 13, shortestRow: CGFloat = 24
    /// Air between the title bar and the first thing in the rail; the same plus the air under Settings.
    static let topMargin: CGFloat = 8, margins: CGFloat = 20
    /// From the row's content to the edge of the system's selection highlight, so the hover wash has the same shape.
    static let washOutset: CGFloat = 6
}

/// One destination in the rail. The selected one is filled and takes the accent, on the list's own highlight; the others
/// share one outline weight. Marks on the corner are the ones the expanded row shows.
private struct RailIcon: View {
    let destination: Destination
    @Environment(AppModel.self) private var model
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.controlActiveState) private var activeState
    @State private var hovering = false

    private var selected: Bool { model.selection == destination }
    /// Not on the list's own accent highlight (keyboard focus in the rail), where the system draws the glyph white, and
    /// not in an inactive window, where it dims every glyph alike.
    private var accented: Bool { selected && prominence != .increased && activeState != .inactive }

    var body: some View {
        Image(systemName: destination.symbol)
            .symbolVariant(selected ? .fill : .none)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(accented ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .opacity(selected || hovering ? 1 : 0.78)
            .frame(width: 32, height: RailMetrics.row)
            .overlay(alignment: .topTrailing) { RailMark(destination: destination).offset(x: 5, y: 1) }
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: DD.Radius.sm, style: .continuous)
                    .fill(hovering && !selected ? DD.hover : .clear)
                    .padding(.horizontal, -RailMetrics.washOutset).padding(.vertical, 1)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .ddHover(hovering)
            .listRowInsets(EdgeInsets())
            .help(destination.helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            #if DEBUG
            // QA: `DD_RAIL_HOVER=<screen>` draws that icon as hovered, for a screenshot without moving the pointer.
            .onAppear { if ProcessInfo.processInfo.environment["DD_RAIL_HOVER"] == destination.rawValue { hovering = true } }
            #endif
    }

    private var accessibilityText: String {
        switch destination {
        case .notifications where !model.notifications.isEmpty: "\(destination.title), \(model.notifications.count)"
        case .transfers where model.activeTransferCount > 0: "\(destination.title), \(model.activeTransferCount)"
        default: destination.title
        }
    }
}

/// The live mark on a rail icon's corner: unread count, transfer progress, or the green dot while the phone's screen or
/// camera is streaming. Reads its own state, so a progress tick redraws the mark and not the rail.
private struct RailMark: View {
    let destination: Destination
    @Environment(AppModel.self) private var model

    var body: some View {
        switch destination {
        case .notifications: CornerCountBadge(count: model.notifications.count)
        case .transfers: TransferProgressRing(diameter: 11).offset(x: 1, y: 1)
        case .mirror, .camera: MirrorLiveDot(size: 7, only: destination).offset(x: -1, y: 3)
        default: EmptyView()
        }
    }
}
