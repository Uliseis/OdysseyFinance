import Foundation
import CoreLogic

// The device-local caches, decoded again only when their file changes: the pages that read them
// reload on every save, and most saves leave the files alone.
@MainActor
enum DeviceCaches {
    private static var trading212Memo = Memo<CoreLogic.Trading212Cache?>()
    private static var fundPricesMemo = Memo<CoreLogic.FundPriceCache>()

    // nil when the file can't be read.
    static func trading212(_ file: Trading212CacheFile = .init()) -> CoreLogic.Trading212Cache? {
        trading212Memo.value(at: file.url) { file.load() }
    }

    static func fundPrices(_ file: FundPriceCacheFile = .init()) -> CoreLogic.FundPriceCache {
        fundPricesMemo.value(at: file.url) { file.load() ?? CoreLogic.FundPriceCache() }
    }

    private struct Memo<Value> {
        private var modified: Date?
        private var decoded: Value?

        // A file that isn't there has no date, so it's read every time, which is cheap.
        mutating func value(at url: URL, decode: () -> Value) -> Value {
            let date = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.modificationDate] as? Date
            if let date, date == modified, let decoded { return decoded }
            let value = decode()
            (modified, decoded) = (date, value)
            return value
        }
    }
}
