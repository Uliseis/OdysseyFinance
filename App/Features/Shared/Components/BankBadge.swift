import SwiftUI
import CoreModel

// A bank's app icon, so a list of accounts reads at a glance. Until the icon has been fetched
// it's the bank's initial on its colour; a bank not in `Bank.all` shows the fallback symbol.
struct BankBadge: View {
    let institution: String
    var fallbackSymbol = "building.columns.fill"
    var fallbackTint: Color = .brand
    var size: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var dimension: CGFloat { size * min(scale, 1.4) }

    var body: some View {
        if let bank = Bank.named(institution) {
            let shape = RoundedRectangle(cornerRadius: dimension * 0.28, style: .continuous)
            Group {
                if let icon = BankIcons.shared.images[bank.appId] {
                    Image(uiImage: icon).resizable().scaledToFill()
                } else {
                    Text(bank.mark)
                        .font(.system(size: dimension * (bank.mark.count > 2 ? 0.34 : 0.46), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: dimension, height: dimension)
                        .background(Color(hex: bank.hex) ?? .brand)
                }
            }
            .frame(width: dimension, height: dimension)
            .clipShape(shape)
            // Keeps a white icon visible on a light row and a black one on a dark row.
            .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1))
            .accessibilityHidden(true)
        } else {
            IconBadge(systemName: fallbackSymbol, tint: fallbackTint, size: size)
        }
    }
}

extension BankBadge {
    init(account: Account, size: CGFloat = 36) {
        self.init(institution: account.institution, fallbackSymbol: account.type.icon,
                  fallbackTint: Color(hex: account.group?.color) ?? .brand, size: size)
    }
}
