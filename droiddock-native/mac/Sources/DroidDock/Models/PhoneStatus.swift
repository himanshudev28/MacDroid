import Foundation

/// What the phone says about itself beyond the battery: mobile signal, the network carrying data, the ringer and
/// free storage. Built from `device-info`; every field is optional and only the ones the phone sent are shown.
struct PhoneStatus: Equatable, Sendable {
    enum Net: String, Sendable {
        case wifi, g5 = "5g", g4 = "4g", g3 = "3g", g2 = "2g", none

        /// Short label for the strip; nil for Wi-Fi (drawn as a glyph) and for no network.
        var badge: String? {
            switch self {
            case .g5: "5G"
            case .g4: "4G"
            case .g3: "3G"
            case .g2: "2G"
            case .wifi, .none: nil
            }
        }
        var title: String {
            switch self {
            case .wifi: tr("On Wi-Fi")
            case .none: tr("No internet")
            default: tr("On mobile data ({type})", ["type": badge ?? ""])
            }
        }
    }

    enum Ringer: String, Sendable {
        case normal, vibrate, silent

        var symbol: String {
            switch self {
            case .normal: "bell.fill"
            case .vibrate: "iphone.radiowaves.left.and.right"
            case .silent: "bell.slash.fill"
            }
        }
        var title: String {
            switch self {
            case .normal: tr("Ringer on")
            case .vibrate: tr("Vibrate only")
            case .silent: tr("Silent")
            }
        }
    }

    /// 0-4 bars.
    var signal: Int?
    var net: Net?
    var ringer: Ringer?
    /// Bytes.
    var storageFree: Double?
    var storageTotal: Double?

    init(signal: Int? = nil, net: Net? = nil, ringer: Ringer? = nil, storageFree: Double? = nil, storageTotal: Double? = nil) {
        self.signal = signal; self.net = net; self.ringer = ringer
        self.storageFree = storageFree; self.storageTotal = storageTotal
    }

    /// Nil when the phone reported none of it (an older phone app): the strip is then not drawn at all.
    init?(_ info: AppDeviceInfo?) {
        guard let info else { return nil }
        signal = info.signal.flatMap { (0...4).contains($0) ? $0 : nil }
        net = info.net.flatMap(Net.init(rawValue:))
        ringer = info.ringer.flatMap(Ringer.init(rawValue:))
        storageFree = info.storageFree.flatMap { $0 >= 0 ? $0 : nil }
        storageTotal = info.storageTotal.flatMap { $0 > 0 ? $0 : nil }
        if signal == nil, net == nil, ringer == nil, storageFree == nil { return nil }
    }

    /// Share of storage in use, 0...1; nil unless both numbers are known.
    var storageUsed: Double? {
        guard let free = storageFree, let total = storageTotal, total > 0 else { return nil }
        return min(1, max(0, 1 - free / total))
    }
    /// Less than a tenth (or 2 GB) left.
    var storageLow: Bool {
        guard let free = storageFree else { return false }
        if let total = storageTotal, total > 0, free / total < 0.1 { return true }
        return free < 2_000_000_000
    }

    static func bytes(_ n: Double) -> String {
        ByteCountFormatter.string(fromByteCount: n.clampedInt64, countStyle: .file)
    }
    var storageText: String? { storageFree.map { tr("{size} free", ["size": Self.bytes($0)]) } }
    var storageDetail: String? {
        guard let free = storageFree else { return nil }
        guard let total = storageTotal else { return tr("{size} free", ["size": Self.bytes(free)]) }
        return tr("{free} free of {total}", ["free": Self.bytes(free), "total": Self.bytes(total)])
    }
    var signalTitle: String? { signal.map { tn("Mobile signal: {n} bar of 4", "Mobile signal: {n} bars of 4", $0) } }

    /// One sentence for VoiceOver and the tooltip.
    var summary: String {
        [signalTitle, net?.title, ringer?.title, storageDetail].compactMap { $0 }.joined(separator: ", ")
    }
}
