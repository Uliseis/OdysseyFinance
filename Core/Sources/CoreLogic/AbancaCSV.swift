import Foundation

extension CoreLogic {
    // Abanca's account export ("MOVIMIENTOS_<IBAN>.csv"): the IBAN on the first line, a few lines
    // about the search, then the rows, oldest first, each with the balance after it.
    public enum AbancaCSV {
        static let requiredColumns = ["F. VALOR", "F. CONTABLE", "DESCRIPCIÓN", "IMPORTE", "SALDO", "DIVISA"]
        static let prefix = "abancacsv:v1:"

        static func headerIndex(_ records: [[String]]) -> Int? {
            records.prefix(20).firstIndex { $0.contains("F. CONTABLE") }
        }

        // All or nothing: a row that can't be read, or a balance that doesn't follow from the row
        // before, would leave a hole in the history.
        static func parse(_ records: [[String]], headerAt: Int) throws -> StatementCSV.Parsed {
            let header = records[headerAt].map { $0.trimmingCharacters(in: .whitespaces) }
            let missing = requiredColumns.filter { !header.contains($0) }
            guard missing.isEmpty else { throw StatementCSV.ParseError.missingColumns(missing) }
            func field(_ record: [String], _ name: String) -> String {
                guard let i = header.firstIndex(of: name), i < record.count else { return "" }
                return record[i].trimmingCharacters(in: .whitespacesAndNewlines)
            }

            var rows: [StatementCSV.Row] = []
            var seen: [String: Int] = [:]
            var last: Decimal?
            for (i, record) in records.enumerated().dropFirst(headerAt + 1) {
                if record.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { continue }
                let day = field(record, "F. CONTABLE")
                guard let booked = utcDay.date(from: day), field(record, "DIVISA") == "EUR",
                      let amount = Transactions.parseSignedAmount(field(record, "IMPORTE")),
                      let balance = Transactions.parseSignedAmount(field(record, "SALDO")) else {
                    throw StatementCSV.ParseError.unreadableRow(i + 1)
                }
                if let last, last + amount != balance { throw StatementCSV.ParseError.brokenBalance(row: i + 1) }
                last = balance
                if amount == 0 { continue }
                // The balance tells equal charges of a day apart, unless a refund came in between.
                let key = "\(prefix)\(day):\(amount):\(balance)"
                let count = seen[key, default: 0]
                seen[key] = count + 1
                let text = field(record, "DESCRIPCIÓN")
                rows.append(StatementCSV.Row(
                    externalId: "\(key):\(count)", startedAt: booked, completedAt: utcDay.date(from: field(record, "F. VALOR")),
                    amount: amount, description: text.isEmpty ? nil : text, dateOnly: true))
            }
            let iban = records.first?.first?.trimmingCharacters(in: .whitespaces)
            return StatementCSV.Parsed(format: .abanca, rows: rows, skippedTransfers: 0, errors: [], iban: iban)
        }

        // The bank's own feed books a row at midnight UTC of its accounting day.
        private static let utcDay = StatementCSV.formatter("yyyy-MM-dd", tz: "UTC")
    }
}
