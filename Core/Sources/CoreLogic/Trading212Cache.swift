import Foundation
import CoreIntegrations

extension CoreLogic {
    // What the Trading 212 refresh keeps on this device only, never synced (like fund prices, D17):
    // one positions reading per UTC day for 400 days, the reading Claude's snapshot carries, where
    // each history request left off, the key scopes the last run found missing (D23), and the ECB
    // rates the last fetch brought (D26).
    public struct Trading212Cache: Codable, Equatable, Sendable {
        // The items a history request fetched before it stopped early, and the page it goes on from.
        public struct Resume<Item: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
            public var items: [Item]
            public var nextPagePath: String

            public init(items: [Item], nextPagePath: String) {
                self.items = items
                self.nextPagePath = nextPagePath
            }
        }

        public static let keptDays = 400

        // Oldest first, each the latest of its UTC day.
        public var readings: [T212Reading] = []
        // Replaced on a new UTC day or when a reading says something new, never for its time alone,
        // so a refresh that changed nothing doesn't rewrite Claude's snapshot.
        public var published: T212Reading?
        public var orders: Resume<Trading212Fill>?
        public var dividends: Resume<Trading212Dividend>?
        public var transactions: Resume<Trading212Transaction>?
        public var missingScopes: [String] = []
        public var ecbRates: ECBRates?

        public init() {}

        public var latest: T212Reading? { readings.last }

        public mutating func add(_ reading: T212Reading) {
            let day = Funds.dayStart(reading.takenAt)
            readings.removeAll { Funds.dayStart($0.takenAt) == day }
            readings.append(reading)
            readings.sort { $0.takenAt < $1.takenAt }
            let oldest = Funds.dayStart(readings.last!.takenAt).addingTimeInterval(-Double(Self.keptDays) * 86_400)
            readings.removeAll { Funds.dayStart($0.takenAt) < oldest }
            if let published, Funds.dayStart(published.takenAt) == day,
               published.summary == reading.summary, published.positions == reading.positions {
                return
            }
            published = reading
        }

        // A resume state that no longer decodes is dropped and fetched again; the rest stays.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            readings = try c.decodeIfPresent([T212Reading].self, forKey: .readings) ?? []
            published = try? c.decodeIfPresent(T212Reading.self, forKey: .published)
            orders = try? c.decodeIfPresent(Resume<Trading212Fill>.self, forKey: .orders)
            dividends = try? c.decodeIfPresent(Resume<Trading212Dividend>.self, forKey: .dividends)
            transactions = try? c.decodeIfPresent(Resume<Trading212Transaction>.self, forKey: .transactions)
            missingScopes = try c.decodeIfPresent([String].self, forKey: .missingScopes) ?? []
            ecbRates = try? c.decodeIfPresent(ECBRates.self, forKey: .ecbRates)
        }
    }
}

public protocol Trading212CacheStore {
    // nil when there is a cache that can't be read, as opposed to none at all.
    func load() -> CoreLogic.Trading212Cache?
    func save(_ cache: CoreLogic.Trading212Cache) throws
}

public struct Trading212CacheFile: Trading212CacheStore {
    public let url: URL

    public init(url: URL = .applicationSupportDirectory.appending(path: "trading212.json")) {
        self.url = url
    }

    public func load() -> CoreLogic.Trading212Cache? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return CoreLogic.Trading212Cache()
        } catch {
            return nil
        }
        return try? JSONDecoder().decode(CoreLogic.Trading212Cache.self, from: data)
    }

    public func save(_ cache: CoreLogic.Trading212Cache) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: url, options: .atomic)
    }
}
