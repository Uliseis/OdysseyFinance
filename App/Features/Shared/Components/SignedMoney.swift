import SwiftUI

// A gain or loss: signed, and coloured by its sign.
struct SignedMoney: View {
    let amount: Decimal
    var font: Font = .body

    var body: some View {
        let text = Money.format(amount, currency: "EUR")
        Text(amount > 0 ? "+\(text)" : text)
            .font(font.monospacedDigit())
            .fontDesign(.rounded)
            .foregroundStyle(Theme.amountColor(amount))
    }
}
