import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ECBError: Error, Equatable {
    public let status: Int
}

// How far back one file of the ECB's reference rates reaches.
public enum ECBSpan: Sendable {
    case ninetyDays
    case all
}

// Callers inject fakes through this.
public protocol ECBRateSource: Sendable {
    // The file as the ECB publishes it: XML, newest day first.
    func referenceRates(_ span: ECBSpan) async throws -> String
}

// The ECB's euro foreign-exchange reference rates (D26): public files, no key and no account. Only which
// file goes out, nothing about the user or the account.
public struct ECBClient: ECBRateSource, Sendable {
    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func url(_ span: ECBSpan) -> URL {
        switch span {
        case .ninetyDays: URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-hist-90d.xml")!
        case .all: URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-hist.xml")!
        }
    }

    func makeRequest(_ span: ECBSpan) -> URLRequest {
        var request = URLRequest(url: Self.url(span))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    public func referenceRates(_ span: ECBSpan) async throws -> String {
        let (data, response) = try await session.data(for: makeRequest(span))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ECBError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }
}
