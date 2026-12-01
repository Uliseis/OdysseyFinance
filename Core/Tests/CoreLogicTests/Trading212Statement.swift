import Foundation

// Builds Trading 212 statements in each header variant from the same rows. Invented tickers,
// ISINs, names, ids and amounts only: the repository is public, and the repo guard refuses
// tracked CSV files, so statements live here as strings.
enum Trading212Statement {
    // "Time" in UTC, with the account-currency total as "Total (CCY)".
    static let older = ["Action", "Time", "ISIN", "Ticker", "Name", "Notes", "ID", "No. of shares", "Price / share",
                        "Currency (Price / share)", "Exchange rate", "Result", "Currency (Result)", "Total", "Total (CCY)",
                        "Currency (Total)", "Withholding tax", "Currency (Withholding tax)", "Stamp duty reserve tax",
                        "Currency (Stamp duty reserve tax)", "Currency conversion from amount",
                        "Currency (Currency conversion from amount)", "Currency conversion to amount",
                        "Currency (Currency conversion to amount)", "Currency conversion fee",
                        "Currency (Currency conversion fee)", "French transaction tax", "Currency (French transaction tax)",
                        "Record Date"]
    // "Time (UTC)" with an offset, the account-currency total as "Total (Account CCY)", in another order.
    static let newer = ["Action", "Time (UTC)", "ISIN", "Ticker", "Name", "Notes", "ID", "No. of shares", "Price / share",
                        "Currency (Price / share)", "Exchange rate", "Result", "Currency (Result)", "Total", "Currency (Total)",
                        "Total (Account CCY)", "Withholding tax", "Currency (Withholding tax)", "Currency conversion from amount",
                        "Currency (Currency conversion from amount)", "Currency conversion to amount",
                        "Currency (Currency conversion to amount)", "Currency conversion fee",
                        "Currency (Currency conversion fee)", "Record Date"]
    // A year with only cash movements.
    static let cashOnly = ["Action", "Time (UTC)", "Notes", "ID", "Total", "Currency (Total)"]

    typealias Row = [String: String]

    // `time` is "yyyy-MM-dd HH:mm:ss" UTC; "accountTotal" fills whichever account-currency column
    // the header has. Missing keys are empty cells.
    static func csv(_ header: [String], _ rows: [Row]) -> String {
        let lines = rows.map { row in
            header.map { column -> String in
                let value: String
                switch column {
                case "Time": value = row["time"] ?? ""
                case "Time (UTC)": value = row["time"].map { $0 + "+00:00" } ?? ""
                case "Total (CCY)", "Total (Account CCY)": value = row["accountTotal"] ?? ""
                default: value = row[column] ?? ""
                }
                return value.contains(",") ? "\"\(value)\"" : value
            }.joined(separator: ",")
        }
        return ([header.joined(separator: ",")] + lines).joined(separator: "\n")
    }

    static let isinA = "ZZ00000000A1", isinB = "ZZ00000000B2"

    static let deposit: Row = ["Action": "Deposit", "time": "2030-01-02 09:00:00", "Notes": "Bank Transfer",
                               "ID": "00000000-aaaa-4000-8000-000000000001", "Total": "1000.00", "Currency (Total)": "EUR"]
    static let buyEur: Row = ["Action": "Market buy", "time": "2030-01-03 14:30:15", "ISIN": isinA, "Ticker": "ZZA",
                              "Name": "Example A Corp", "ID": "EOF0000000001", "No. of shares": "2.5000000000",
                              "Price / share": "40.00", "Currency (Price / share)": "EUR", "Exchange rate": "1.00",
                              "Total": "100.00", "Currency (Total)": "EUR"]
    static let toUsd: Row = ["Action": "Currency conversion", "time": "2030-01-04 10:00:00",
                             "Notes": "200.00 EUR -> 216.00 USD", "ID": "AB12CD3", "Total": "-0.32", "Currency (Total)": "USD",
                             "Currency conversion from amount": "200.00", "Currency (Currency conversion from amount)": "EUR",
                             "Currency conversion to amount": "216.00", "Currency (Currency conversion to amount)": "USD",
                             "Currency conversion fee": "-0.32", "Currency (Currency conversion fee)": "USD"]
    static let buyUsd: Row = ["Action": "Limit buy", "time": "2030-01-04 15:00:00", "ISIN": isinB, "Ticker": "ZZB",
                              "Name": "Example B Holdings", "ID": "EOF0000000002", "No. of shares": "1.0000000000",
                              "Price / share": "100.00", "Currency (Price / share)": "USD", "Exchange rate": "1.0",
                              "Total": "100.00", "Currency (Total)": "USD"]
    static let interestUsd: Row = ["Action": "Interest on cash", "time": "2030-01-05 03:00:00", "Notes": "Interest on cash",
                                   "ID": "00000000-bbbb-4000-8000-000000000002", "Total": "0.05", "Currency (Total)": "USD"]
    static let dividend: Row = ["Action": "Dividend (Dividend)", "time": "2030-01-20 10:00:00", "ISIN": isinA, "Ticker": "ZZA",
                                "Name": "Example A Corp", "No. of shares": "2.5000000000", "Price / share": "0.40",
                                "Currency (Price / share)": "USD", "Exchange rate": "0.92", "Total": "0.85",
                                "Currency (Total)": "EUR", "Withholding tax": "0.15", "Currency (Withholding tax)": "USD"]
    // An empty ISIN and a company name as the ticker, as older files print them: the fee is
    // the account-currency column, whatever Total says.
    static let adrFee: Row = ["Action": "ADR Fee", "time": "2030-01-21 12:00:00", "Ticker": "Example B Holdings",
                              "No. of shares": "1.0000000000", "Price / share": "0.03", "Currency (Price / share)": "USD",
                              "Exchange rate": "0.92", "Total": "-0.03", "Currency (Total)": "USD", "accountTotal": "-0.02"]
    static let splitClose: Row = ["Action": "Stock split close", "time": "2030-02-01 06:00:00", "ISIN": isinA, "Ticker": "ZZA",
                                  "Name": "Example A Corp", "ID": "EOF0000000003", "No. of shares": "2.5000000000",
                                  "Price / share": "48.00", "Currency (Price / share)": "EUR", "Exchange rate": "1.00",
                                  "Result": "0.00", "Currency (Result)": "EUR", "Total": "120.00", "Currency (Total)": "EUR"]
    static let splitOpen: Row = ["Action": "Stock split open", "time": "2030-02-01 06:00:00", "ISIN": isinA, "Ticker": "ZZA",
                                 "Name": "Example A Corp", "ID": "EOF0000000004", "No. of shares": "25.0000000000",
                                 "Price / share": "4.80", "Currency (Price / share)": "EUR", "Exchange rate": "1.00",
                                 "Total": "120.00", "Currency (Total)": "EUR"]
    static let sellEur: Row = ["Action": "Market sell", "time": "2030-02-10 11:00:00", "ISIN": isinA, "Ticker": "ZZA",
                               "Name": "Example A Corp", "ID": "EOF0000000005", "No. of shares": "10.0000000000",
                               "Price / share": "5.00", "Currency (Price / share)": "EUR", "Exchange rate": "1.00",
                               "Result": "2.00", "Currency (Result)": "EUR", "Total": "50.00", "Currency (Total)": "EUR"]
    // Brings the USD wallet back to exactly zero: 215.68 received − 100 spent + 0.05 interest.
    static let toEur: Row = ["Action": "Currency conversion", "time": "2030-02-11 10:00:00",
                             "Notes": "115.73 USD -> 106.10 EUR", "ID": "EF45GH6", "Total": "-0.16", "Currency (Total)": "EUR",
                             "Currency conversion from amount": "115.73", "Currency (Currency conversion from amount)": "USD",
                             "Currency conversion to amount": "106.10", "Currency (Currency conversion to amount)": "EUR",
                             "Currency conversion fee": "-0.16", "Currency (Currency conversion fee)": "EUR"]
    static let withdrawal: Row = ["Action": "Withdrawal", "time": "2030-02-12 08:00:00",
                                  "ID": "00000000-cccc-4000-8000-000000000003", "Total": "-50.00", "Currency (Total)": "EUR"]

    // Every kind once, in time order.
    static let all = [deposit, buyEur, toUsd, buyUsd, interestUsd, dividend, adrFee, splitClose, splitOpen, sellEur, toEur,
                      withdrawal]
    static let cash = [deposit, interestUsd, withdrawal]
}
