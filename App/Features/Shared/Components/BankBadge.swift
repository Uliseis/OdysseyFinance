import SwiftUI
import CoreModel

// An account's badge: its bank's initial on the bank's colour, so a list of accounts reads at a
// glance. A bank not listed here keeps the account type's symbol on its group's colour.
struct BankBadge: View {
    let account: Account
    var size: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var dimension: CGFloat { size * min(scale, 1.4) }

    private static let banks: [(name: String, mark: String, hex: String)] = [
        ("revolut", "R", "#191c1f"),
        ("abanca", "A", "#3f74c9"),
        ("myinvestor", "M", "#5b4bc4"),
        ("trading212", "T", "#0f7fb8"),
        ("american express", "AX", "#1f5fa8"),
        ("ing", "ING", "#d9570a"),
    ]

    private var bank: (name: String, mark: String, hex: String)? {
        let institution = account.institution.lowercased().replacingOccurrences(of: "trading 212", with: "trading212")
        return Self.banks.first { institution == $0.name || institution.hasPrefix($0.name + " ") }
    }

    var body: some View {
        if let bank {
            let shape = RoundedRectangle(cornerRadius: dimension * 0.28, style: .continuous)
            Text(bank.mark)
                .font(.system(size: dimension * (bank.mark.count > 2 ? 0.34 : 0.46), weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: dimension, height: dimension)
                .background(Color(hex: bank.hex) ?? .brand, in: shape)
                // Keeps the near-black one visible on a dark row.
                .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 1))
                .accessibilityHidden(true)
        } else {
            IconBadge(systemName: account.type.icon, tint: Color(hex: account.group?.color) ?? .brand, size: size)
        }
    }
}
