import Foundation

/// The calls the phone has under way, told apart only as far as its messages allow: the phone's own line, and each app
/// that makes internet calls.
///
/// The phone reports one call at a time. When a second one rings or is taken, and then ends, it announces the first
/// one again as `active`. That is the same call going on, not a new one: its timer keeps running, and if its pop-up
/// was closed it stays closed. Pure; `CallControls` owns the only copy.
struct CallLines: Equatable {
    private struct Line: Equatable {
        var state: String
        /// When it was answered or dialled. Nil while it rings.
        var since: Date?
        /// The state its pop-up was closed in. It stays closed until the call changes state or ends.
        var closedIn: String?
    }
    private var lines: [String: Line] = [:]
    private var current: String?

    static func line(of call: IncomingCall) -> String { call.voip == true ? "app:\(call.app ?? "")" : "phone" }

    /// The phone's latest word; nil when no call is left.
    mutating func note(_ call: IncomingCall?, at now: Date = Date()) {
        guard let call else { self = CallLines(); return }
        let id = Self.line(of: call)
        let live = call.state == "active" || call.state == "dialing"
        // Back to a call that was already going on: the one that came in between is over.
        if id != current, live, lines[id]?.since != nil { lines = lines.filter { $0.key == id } }
        var l = lines[id] ?? Line(state: call.state)
        if l.state != call.state { l.closedIn = nil }
        l.state = call.state
        l.since = live ? (l.since ?? now) : nil
        lines[id] = l
        current = id
    }

    private var line: Line? { current.flatMap { lines[$0] } }
    /// Start of the call reported last, for its timer.
    var since: Date? { line?.since }
    /// Its pop-up was closed by the user.
    var isClosed: Bool { line?.closedIn != nil }
    mutating func close() {
        guard let current, var l = lines[current] else { return }
        l.closedIn = l.state
        lines[current] = l
    }
}
