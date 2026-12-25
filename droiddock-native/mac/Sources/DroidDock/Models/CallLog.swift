import Foundation

/// One row of the phone's call history (`phone_call_log`). Held in memory only, never written to disk.
struct CallLogEntry: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Sendable {
        case incoming = "in", outgoing = "out", missed, rejected, blocked, voicemail

        var symbol: String {
            switch self {
            case .incoming: "phone.arrow.down.left"
            case .outgoing: "phone.arrow.up.right"
            case .missed: "phone.arrow.down.left"
            case .rejected: "phone.down"
            case .blocked: "nosign"
            case .voicemail: "recordingtape"
            }
        }
        var title: String {
            switch self {
            case .incoming: tr("Incoming")
            case .outgoing: tr("Outgoing")
            case .missed: tr("Missed")
            case .rejected: tr("Declined")
            case .blocked: tr("Blocked")
            case .voicemail: tr("Voicemail")
            }
        }
        /// Shown in red, like the Phone app.
        var isMissed: Bool { self == .missed }
    }

    var id: String
    var number: String
    var name: String
    /// in | out | missed | rejected | blocked | voicemail (the core maps anything else to "in").
    var kind: String
    /// Epoch milliseconds.
    var date: Double
    /// Seconds.
    var duration: Double

    var callKind: Kind { Kind(rawValue: kind) ?? .incoming }
    /// A private or withheld number cannot be called back.
    var canCallBack: Bool { number.filter(\.isNumber).count >= 3 }
}

struct CallLogPage: Codable, Sendable, Equatable {
    var items: [CallLogEntry]
    var more: Bool
}
