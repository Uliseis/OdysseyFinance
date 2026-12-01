import Foundation
import CoreModel

extension CoreLogic {
    // Trading 212's transaction history export, one row per broker event (D21). Columns are read
    // by name: files come with "Time" or "Time (UTC)" (both UTC), the account-currency total as
    // "Total (CCY)" or "Total (Account CCY)", and tax and conversion columns only when used.
    public enum Trading212CSV {
        public struct Row: Equatable, Sendable {
            // The header is line 1.
            public let line: Int
            // As printed: "Market buy", "Dividend (Dividend)"…
            public let action: String
            public let kind: BrokerEventKind
            public let occurredAt: Date
            // Trading 212's ID; dividends and ADR fees have none.
            public let id: String?
            // t212:v1:<ID>, or for a row without one t212:v1:<kind>:<time>:<ticker>:<units>:<currency><amount>#<n>,
            // n numbering identical rows in the file.
            public let importKey: String
            public let ticker: String?
            public let isin: String?
            public let name: String?
            public let units: Decimal?
            // Signed cash into or out of the wallet in `currency`; 0 for split legs.
            public let amount: Decimal
            public let currency: String
            // A conversion's net amount received (to + fee) and its fee, both in the target currency.
            public let counterAmount: Decimal?
            public let counterCurrency: String?
            public let fee: Decimal?
            public let feeCurrency: String?
            public let withholdingTax: Decimal?
            public let withholdingCurrency: String?
        }

        // `line` counts the header as line 1.
        public enum ParseError: Error, Equatable {
            // Columns every variant has.
            case missingColumns([String])
            case unknownAction(line: Int, String)
            // Known, but not modelled: a return of capital would need to reduce cost.
            case unsupportedAction(line: Int, String)
            // The file's header lacks a column this row's action needs.
            case missingColumn(line: Int, action: String, column: String)
            case missingValue(line: Int, column: String)
            case invalidNumber(line: Int, column: String, String)
            case invalidTime(line: Int, String)
            case duplicateId(line: Int, String)
            case inconsistent(line: Int, String)
        }

        // The account-currency total has no currency column of its own: the account is in euros.
        static let accountCurrency = "EUR"

        public static func parse(_ text: String) throws -> [Row] {
            var records = StatementCSV.records(text)
            // An export of a period without activity is an empty file.
            guard !records.isEmpty else { return [] }
            let header = records.removeFirst().map(trimmed)
            let columns = Dictionary(header.enumerated().map { ($1, $0) }) { first, _ in first }
            let timeColumn = columns["Time (UTC)"] != nil ? "Time (UTC)" : "Time"
            let missing = ["Action", timeColumn, "ID", "Total", "Currency (Total)"].filter { columns[$0] == nil }
            guard missing.isEmpty else { throw ParseError.missingColumns(missing) }
            let accountTotal = ["Total (Account CCY)", "Total (CCY)"].first { columns[$0] != nil }

            var rows: [Row] = []
            var ids = Set<String>()
            var identical: [String: Int] = [:]
            for (i, record) in records.enumerated() {
                let fields = record.map(trimmed)
                if fields.allSatisfy(\.isEmpty) { continue }
                let r = Fields(line: i + 2, fields: fields, columns: columns)
                let action = try r.required("Action")
                guard let kind = kind(of: action) else { throw ParseError.unknownAction(line: r.line, action) }
                if kind == .dividend, action.lowercased().contains("return of capital") {
                    throw ParseError.unsupportedAction(line: r.line, action)
                }
                r.action = action
                let timeText = try r.required(timeColumn)
                guard let time = parseTime(timeText) else { throw ParseError.invalidTime(line: r.line, timeText) }

                var ticker = r.text("Ticker"), units: Decimal? = nil
                var amount: Decimal, currency: String
                var counter: (amount: Decimal, currency: String)? = nil
                var fee: (amount: Decimal, currency: String)? = nil
                var withholding: (amount: Decimal, currency: String)? = nil
                // Units are positive; the kind says which way they go.
                switch kind {
                case .buy, .sell:
                    ticker = try r.required("Ticker")
                    units = abs(try r.requiredNumber("No. of shares"))
                    let total = abs(try r.requiredNumber("Total"))
                    amount = kind == .buy ? -total : total
                    currency = try r.required("Currency (Total)")
                case .splitClose, .splitOpen:
                    ticker = try r.required("Ticker")
                    units = abs(try r.requiredNumber("No. of shares"))
                    // No cash moves, so no wallet and no rate: the market value in Total is ignored.
                    amount = 0
                    currency = accountCurrency
                case .dividend:
                    ticker = try r.required("Ticker")
                    units = try r.number("No. of shares")
                    amount = try r.requiredNumber("Total")
                    currency = try r.required("Currency (Total)")
                    if let tax = try r.number("Withholding tax") {
                        withholding = (tax, r.text("Currency (Withholding tax)") ?? currency)
                    }
                case .interest:
                    amount = try r.requiredNumber("Total")
                    currency = try r.required("Currency (Total)")
                case .deposit, .withdrawal:
                    let total = abs(try r.requiredNumber("Total"))
                    amount = kind == .deposit ? total : -total
                    currency = try r.required("Currency (Total)")
                case .fee:
                    // Charged to the euro wallet even when Currency (Total) says otherwise, and a
                    // charge however it is printed.
                    units = try r.number("No. of shares")
                    if let column = accountTotal, let charged = try r.number(column) {
                        amount = -abs(charged)
                        currency = accountCurrency
                    } else if r.text("Currency (Total)") == accountCurrency {
                        amount = -abs(try r.requiredNumber("Total"))
                        currency = accountCurrency
                    } else if let column = accountTotal {
                        throw ParseError.missingValue(line: r.line, column: column)
                    } else {
                        throw ParseError.missingColumn(line: r.line, action: action, column: "Total (Account CCY)")
                    }
                case .conversion:
                    let from = abs(try r.requiredNumber("Currency conversion from amount"))
                    currency = try r.required("Currency (Currency conversion from amount)")
                    let to = abs(try r.requiredNumber("Currency conversion to amount"))
                    let toCurrency = try r.required("Currency (Currency conversion to amount)")
                    let charged = -abs(try r.number("Currency conversion fee") ?? 0)
                    let feeCurrency = r.text("Currency (Currency conversion fee)") ?? toCurrency
                    guard feeCurrency == toCurrency else {
                        throw ParseError.inconsistent(
                            line: r.line, "the conversion fee is in \(feeCurrency), not in \(toCurrency), the currency received")
                    }
                    amount = -from
                    counter = (to + charged, toCurrency)
                    fee = (charged, feeCurrency)
                }

                let id = r.text("ID")
                let importKey: String
                if let id {
                    guard ids.insert(id).inserted else { throw ParseError.duplicateId(line: r.line, id) }
                    importKey = "t212:v1:\(id)"
                } else {
                    let base = "t212:v1:\(kind.rawValue):\(keyTime.string(from: time)):\(ticker ?? ""):"
                        + "\(units.map { "\($0)" } ?? ""):\(currency)\(amount)"
                    identical[base, default: 0] += 1
                    importKey = "\(base)#\(identical[base]!)"
                }
                rows.append(Row(
                    line: r.line, action: action, kind: kind, occurredAt: time, id: id, importKey: importKey, ticker: ticker,
                    isin: r.text("ISIN"), name: r.text("Name"), units: units, amount: amount, currency: currency,
                    counterAmount: counter?.amount, counterCurrency: counter?.currency, fee: fee?.amount,
                    feeCurrency: fee?.currency, withholdingTax: withholding?.amount,
                    withholdingCurrency: withholding?.currency))
            }
            return rows
        }

        static func kind(of action: String) -> BrokerEventKind? {
            switch action {
            case "Market buy", "Limit buy", "Stop buy", "Stop limit buy": .buy
            case "Market sell", "Limit sell", "Stop sell", "Stop limit sell": .sell
            case "Stock split close": .splitClose
            case "Stock split open": .splitOpen
            case "Interest on cash", "Lending interest": .interest
            case "Deposit": .deposit
            case "Withdrawal": .withdrawal
            case "Currency conversion": .conversion
            case "ADR Fee": .fee
            default: action.hasPrefix("Dividend (") && action.hasSuffix(")") ? .dividend : nil
            }
        }

        // One record's cells by column name, for one row's errors.
        private final class Fields {
            let line: Int
            let fields: [String]
            let columns: [String: Int]
            var action = ""

            init(line: Int, fields: [String], columns: [String: Int]) {
                self.line = line
                self.fields = fields
                self.columns = columns
            }

            // nil when the column is missing or the cell empty.
            func text(_ column: String) -> String? {
                guard let i = columns[column], i < fields.count, !fields[i].isEmpty else { return nil }
                return fields[i]
            }

            func required(_ column: String) throws -> String {
                guard columns[column] != nil else { throw ParseError.missingColumn(line: line, action: action, column: column) }
                guard let value = text(column) else { throw ParseError.missingValue(line: line, column: column) }
                return value
            }

            func number(_ column: String) throws -> Decimal? {
                guard let value = text(column) else { return nil }
                return try parsed(value, column)
            }

            func requiredNumber(_ column: String) throws -> Decimal {
                try parsed(try required(column), column)
            }

            // '.' decimals and no grouping, as every export writes them; anything else is refused, not guessed.
            private func parsed(_ value: String, _ column: String) throws -> Decimal {
                guard value.wholeMatch(of: /-?\d+(\.\d+)?/) != nil, let number = Decimal(string: value) else {
                    throw ParseError.invalidNumber(line: line, column: column, value)
                }
                return number
            }
        }

        private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

        // "2030-05-06 14:30:15" (Time, UTC) or "2030-05-06 14:30:15+00:00" (Time (UTC)).
        static func parseTime(_ text: String) -> Date? {
            guard text.wholeMatch(of: /\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}([+-]\d{2}:\d{2}|Z)?/) != nil else { return nil }
            return (text.count == 19 ? plainTime : offsetTime).date(from: text)
        }

        private static let plainTime = StatementCSV.formatter("yyyy-MM-dd HH:mm:ss", tz: "UTC")
        private static let offsetTime = StatementCSV.formatter("yyyy-MM-dd HH:mm:ssXXXXX", tz: "UTC")
        static let keyTime = StatementCSV.formatter("yyyy-MM-dd'T'HH:mm:ss", tz: "UTC")
    }
}
