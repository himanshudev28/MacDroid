import SwiftUI

/// One quiet line of what the phone reports about itself: mobile signal, the network carrying data, the ringer (only
/// when it is not ringing aloud) and free storage. Draws only the parts the phone sent; a phone that sent none of them
/// gets no strip at all (`PhoneStatus.init?` returns nil). Takes its colour from the caller (`foregroundStyle`), like
/// `PhoneLockGlyph`, so it sits on the phone card, a sidebar row or a popover alike.
struct PhoneStatusStrip: View {
    var status: PhoneStatus
    /// Glyph size; the text is one point smaller.
    var size: CGFloat = 11

    var body: some View {
        HStack(spacing: 7) {
            if status.signal != nil || status.net != nil { network }
            if let ringer = status.ringer, ringer != .normal {
                Image(systemName: ringer.symbol)
                    .font(.system(size: size, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
            }
            if let text = status.storageText {
                HStack(spacing: 3) {
                    Image(systemName: "internaldrive").font(.system(size: size - 1, weight: .medium))
                    Text(text).font(.system(size: size - 0.5, weight: .medium)).monospacedDigit()
                }
                // Low storage is said in words in the tooltip; here it is the one tinted item.
                .foregroundStyle(status.storageLow ? AnyShapeStyle(DD.warnText) : AnyShapeStyle(.foreground))
            }
        }
        .lineLimit(1)
        .fixedSize()
        .symbolRenderingMode(.monochrome)
        .ddAnimation(Motion.content, value: status)
        .help(status.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("Phone status"))
        .accessibilityValue(status.summary)
    }

    /// Signal bars, then what the data is riding on: a "5G"-style badge, the Wi-Fi fan, or a struck-through globe.
    @ViewBuilder
    private var network: some View {
        HStack(spacing: 3) {
            if let bars = status.signal {
                // Variable symbol: the lit share of the four bars. 0 bars keeps the outline, dimmed by the system.
                Image(systemName: "cellularbars", variableValue: Double(bars) / 4)
                    .font(.system(size: size, weight: .semibold))
            }
            switch status.net {
            case .wifi:
                Image(systemName: "wifi").font(.system(size: size - 1, weight: .semibold))
            case .some(.none):
                Image(systemName: "network.slash").font(.system(size: size - 1, weight: .semibold))
            case .some(let n):
                if let badge = n.badge {
                    Text(verbatim: badge).font(.system(size: size - 1.5, weight: .bold, design: .rounded))
                }
            case nil:
                EmptyView()
            }
        }
    }
}
