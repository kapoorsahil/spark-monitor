import SwiftUI

// The Dashboard's cards and alerts come from the monitor's /api/dashboard, so stats and alert rules
// change on the DGX without an app update. The app only draws what it is sent.
struct Board: Decodable {
    let sections: [BoardSection]
    let alerts: [SparkAlert]
}

struct BoardSection: Decodable {
    let title: String
    let cards: [BoardCard]
}

struct BoardCard: Decodable {
    let icon: String                // SF Symbol name
    let label: String
    let value: String
    let unit: String?
    let accent: String?             // green, amber, red, blue, purple
    let dim: Bool?
    let bar: Double?                // 0...1

    var color: Color { paletteColor(accent) }
}

func paletteColor(_ name: String?) -> Color {
    switch name {
    case "green":  return Theme.green
    case "amber":  return Theme.amber
    case "red":    return Theme.red
    case "blue":   return Color(red: 0.55, green: 0.75, blue: 1.0)
    case "purple": return Color(red: 0.80, green: 0.55, blue: 1.0)
    default:       return Theme.textMuted
    }
}

struct SparkAlert: Decodable, Equatable {
    let text: String
    let opensControl: Bool          // Control has the switch that fixes it
}

struct BoardSectionView: View {
    let section: BoardSection
    private let columns = 4

    var body: some View {
        Text(section.title)
            .font(.system(size: 11, weight: .bold))
            .tracking(1.0)
            .foregroundColor(Theme.textMuted.opacity(0.7))
            .padding(.top, 2)
        ForEach(Array(stride(from: 0, to: section.cards.count, by: columns)), id: \.self) { start in
            HStack(spacing: 8) {
                ForEach(start..<start + columns, id: \.self) { i in
                    if i < section.cards.count {
                        let c = section.cards[i]
                        StatCard(icon: c.icon, label: c.label, value: c.value, unit: c.unit ?? "",
                                 accent: c.color, dim: c.dim ?? false, bar: c.bar, barColor: c.color)
                    } else {
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
