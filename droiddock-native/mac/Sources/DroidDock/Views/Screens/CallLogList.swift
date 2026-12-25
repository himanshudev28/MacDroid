import AppKit
import SwiftUI

/// The right-hand column of the Calls screen: recent calls from the phone, or the contact list that was always there.
/// Typing a number or a search switches to the contact matches, as before. Shell-agnostic.
struct CallsSideColumn<Contacts: View>: View {
    /// The dialer or the search field has text: show contact matches whatever the tab.
    var searching: Bool
    var onCall: (_ number: String, _ name: String) -> Void
    var onUseNumber: (String) -> Void
    @ViewBuilder var contacts: Contacts

    @Environment(AppModel.self) private var model
    /// "" until the user picks: then Recents when the phone can provide them, Contacts otherwise (an older phone app,
    /// or one that may not read its call log).
    @AppStorage("droiddock.calls.tab") private var storedTab = ""

    private var supported: Bool { model.wifi.supports(CallLogStore.cap) }

    private var tab: String {
        if searching { return "contacts" }
        return storedTab.isEmpty ? CallLogStore.defaultTab(supported: supported, phase: CallLogStore.shared.phase) : storedTab
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: Binding(get: { tab }, set: { storedTab = $0 })) {
                Text(tr("Recents")).tag("recents")
                Text(tr("Contacts")).tag("contacts")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(searching)
            .padding(.top, DD.Space.sm)
            .padding(.bottom, DD.Space.xs)
            .accessibilityLabel(tr("Show"))

            if tab == "recents" {
                CallLogList(onCall: onCall, onUseNumber: onUseNumber)
            } else {
                contacts
            }
        }
        // Asked each time the screen opens, whichever tab is up: the answer decides the default one, and the
        // permission may have been given on the phone since last time.
        .task(id: supported) { if supported { await CallLogStore.shared.loadFirstPage() } }
    }
}

/// Recent calls, newest first, loaded a page at a time as the list is scrolled. Nothing is stored on the Mac.
struct CallLogList: View {
    var onCall: (_ number: String, _ name: String) -> Void
    var onUseNumber: (String) -> Void

    @Environment(AppModel.self) private var model
    @State private var store = CallLogStore.shared
    @State private var contacts = ContactsStore.shared

    private var supported: Bool { model.wifi.supports(CallLogStore.cap) }

    var body: some View {
        Group {
            if !supported || store.phase == .needsPermission {
                // An older phone app, or one that may not read its call log.
                EmptyState(systemImage: "clock.arrow.circlepath", title: tr("Call history is off"),
                           message: tr("To see recent calls here, open DroidDock on your phone and allow it to read the call log. If that option is missing, update DroidDock on the phone."))
            } else {
                switch store.phase {
                case .idle, .loading:
                    if store.entries.isEmpty { LoadingState(rows: 6) } else { list }
                case .failed(let message):
                    EmptyState.failed(message) { Task { await store.loadFirstPage(force: true) } }
                case .loaded, .needsPermission:
                    if store.entries.isEmpty {
                        EmptyState(systemImage: "phone", title: tr("No recent calls"),
                                   message: tr("Calls made and received on your phone appear here."))
                    } else { list }
                }
            }
        }
        // Loads when this tab opens, and again when the phone (re)gains the capability.
        .task(id: supported) { if supported { await store.loadFirstPage() } }
    }

    private var list: some View {
        List {
            SwiftUI.Section {
                ForEach(store.entries) { e in
                    row(e)
                        // The last row coming into view asks for the next page.
                        .onAppear { if e.id == store.entries.last?.id { Task { await store.loadMore() } } }
                }
                if store.loadingMore {
                    HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                        .padding(.vertical, DD.Space.xs)
                        .accessibilityLabel(tr("Loading"))
                }
            } header: {
                HStack {
                    Text(tr("Recents")).font(DD.Font.headline).foregroundStyle(DD.fg).textCase(nil)
                    Spacer()
                    IconButton(systemImage: "arrow.clockwise", label: tr("Refresh")) {
                        Task { await store.loadFirstPage(force: true) }
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func row(_ e: CallLogEntry) -> some View {
        let kind = e.callKind
        // The phone's own name for the number first, then the Mac's copy of the contacts, then the number.
        let name = !e.name.isEmpty ? e.name : (contacts.name(forNumber: e.number) ?? "")
        let title = !name.isEmpty ? name : (e.number.isEmpty ? tr("Private number") : e.number)
        let call = { if e.canCallBack { onCall(e.number, title) } }
        ListRow(title: title, subtitle: Self.subtitle(e, named: !name.isEmpty), meta: InboxTime.short(e.date)) {
            SymbolTile(systemImage: kind.symbol, tint: kind.isMissed ? DD.bad : DD.dim)
        } trailing: {
            if e.canCallBack {
                IconButton(systemImage: "phone.fill", label: tr("Call back"), action: call)
            }
        }
        .persistentActions()
        .onTapGesture(count: 2, perform: call)
        .accessibilityAction(named: tr("Call back"), call)
        .contextMenu {
            if e.canCallBack {
                Button(tr("Call back"), action: call)
                Button(tr("Message")) { InboxRouter.shared.openMessages(to: MessageTarget(number: e.number, name: title)) }
                Button(tr("Use Number")) { onUseNumber(e.number) }
                Button(tr("Copy Number")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(e.number, forType: .string)
                }
            }
        }
    }

    /// "Missed", "Outgoing · 2:05", and the number when the title is a name.
    static func subtitle(_ e: CallLogEntry, named: Bool) -> String {
        var parts = [e.callKind.title]
        if e.duration > 0, e.callKind == .incoming || e.callKind == .outgoing { parts.append(InboxTime.clock(e.duration.clampedInt)) }
        if named, !e.number.isEmpty { parts.append(e.number) }
        return parts.joined(separator: " · ")
    }
}
