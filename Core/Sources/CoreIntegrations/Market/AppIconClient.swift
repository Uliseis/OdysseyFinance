import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AppIconError: Error, Equatable {
    public let status: Int
}

// App icons from Apple's public App Store lookup: no key, no account. Only app ids go out.
public struct AppIconClient: Sendable {
    public let baseURL: URL
    let session: URLSession

    public init(baseURL: URL = URL(string: "https://itunes.apple.com")!, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    func makeRequest(appIds: [Int], country: String = "es") -> URLRequest {
        var comps = URLComponents(url: baseURL.appendingPathComponent("lookup"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "id", value: appIds.sorted().map(String.init).joined(separator: ",")),
            URLQueryItem(name: "country", value: country),
        ]
        return URLRequest(url: comps.url!)
    }

    // app id -> where its icon is.
    public func iconURLs(for appIds: [Int]) async throws -> [Int: URL] {
        if appIds.isEmpty { return [:] }
        return try Self.decodeIconURLs(await data(for: makeRequest(appIds: appIds)))
    }

    public func icon(at url: URL) async throws -> Data {
        try await data(for: URLRequest(url: url))
    }

    static func decodeIconURLs(_ data: Data) throws -> [Int: URL] {
        struct Response: Decodable {
            struct App: Decodable {
                let trackId: Int?
                let artworkUrl512: URL?
            }
            let results: [App]
        }
        return try JSONDecoder().decode(Response.self, from: data).results.reduce(into: [:]) { icons, app in
            if let id = app.trackId, let url = app.artworkUrl512, url.scheme == "https" { icons[id] = url }
        }
    }

    private func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AppIconError(status: status) }
        return data
    }
}
