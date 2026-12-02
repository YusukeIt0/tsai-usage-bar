import SwiftUI
import UsageCore

/// Horizontal bar. Nil shows an empty track (no guessed value).
struct UsageBar: View {
    let fraction: Double?
    var color: Color? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                if let fraction {
                    Capsule().fill(color.map { $0.opacity(0.85) } ?? Color.primary.opacity(0.75))
                        .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * min(1, max(0, fraction))))
                }
            }
        }
        .frame(height: 8)
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
    }
}

/// A bar with two coloured parts: free usage and budget. Usage takes the free amount first,
/// so the free part sits where the bar moves first: on the left when it fills (used),
/// on the right when it shrinks (remaining).
struct SplitUsageBar: View {
    let free: Double
    let budget: Double
    var freeOnRight = false
    static let freeColor = Color.blue
    static let budgetColor = Color.orange

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let freePart = Rectangle().fill(Self.freeColor.opacity(0.85)).frame(width: w * min(1, max(0, free)))
            let budgetPart = Rectangle().fill(Self.budgetColor.opacity(0.85)).frame(width: w * min(1, max(0, budget)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                HStack(spacing: 0) {
                    if freeOnRight {
                        budgetPart
                        freePart
                    } else {
                        freePart
                        budgetPart
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 8)
    }
}

struct LegendDot: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.85)).frame(width: 8, height: 8)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
