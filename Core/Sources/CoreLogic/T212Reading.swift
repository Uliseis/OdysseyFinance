import Foundation

extension CoreLogic {
    // Trading 212's account summary and open positions, read together. Its average price and
    // total cost are its own average-cost figures: kept as reported, never shown as P&L.
    public struct T212Reading: Codable, Equatable, Sendable {
        public struct Summary: Codable, Equatable, Sendable {
            public var total: Decimal
            public var cash: Decimal
            public var invested: Decimal?

            public init(total: Decimal, cash: Decimal, invested: Decimal?) {
                self.total = total
                self.cash = cash
                self.invested = invested
            }
        }

        public struct Position: Codable, Equatable, Sendable {
            // The API's ticker, like XYZ_US_EQ.
            public var apiTicker: String
            public var isin: String?
            public var name: String?
            // The price currency.
            public var currency: String
            public var quantity: Decimal
            public var averagePricePaid: Decimal?
            public var currentPrice: Decimal?
            public var currentValueEur: Decimal
            public var totalCostEur: Decimal?
            // A position in another wallet: its currency, and the ECB rate (units per euro) and publication day its
            // value and cost were turned into euros at, in cents (D26). nil for the euro wallet.
            public var walletCurrency: String?
            public var ecbRate: Decimal?
            public var ecbRateDay: Date?

            public init(
                apiTicker: String, isin: String?, name: String?, currency: String, quantity: Decimal,
                averagePricePaid: Decimal?, currentPrice: Decimal?, currentValueEur: Decimal, totalCostEur: Decimal?,
                walletCurrency: String? = nil, ecbRate: Decimal? = nil, ecbRateDay: Date? = nil
            ) {
                self.walletCurrency = walletCurrency
                self.ecbRate = ecbRate
                self.ecbRateDay = ecbRateDay
                self.apiTicker = apiTicker
                self.isin = isin
                self.name = name
                self.currency = currency
                self.quantity = quantity
                self.averagePricePaid = averagePricePaid
                self.currentPrice = currentPrice
                self.currentValueEur = currentValueEur
                self.totalCostEur = totalCostEur
            }
        }

        public var takenAt: Date
        public var summary: Summary
        public var positions: [Position]

        public init(takenAt: Date, summary: Summary, positions: [Position]) {
            self.takenAt = takenAt
            self.summary = summary
            self.positions = positions
        }
    }
}
