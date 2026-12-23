import Foundation
import SwiftData
import CoreModel
import CoreIntegrations

extension CoreLogic {
    // Ports api/enablebanking/connect + callback: everything except the network calls and
    // the ASWebAuthenticationSession, which live in the App. The web's 90-day default
    // consent validity carries over.
    public enum EBConnect {
        public static let defaultValidityDays = 90

        // Which login the bank shows, in Enable Banking's own values.
        public enum PsuType: String, Sendable {
            case personal, business
        }

        public enum CallbackError: Swift.Error, Equatable {
            case bankReported(String)
            case missingCode
            case missingState
            case stateMismatch
        }

        nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

        public static func makeAuthRequest(
            aspspName: String, country: String, redirectUrl: String, state: String,
            validForDays: Int = defaultValidityDays, psuType: PsuType = .personal,
            now: Date = .now
        ) -> (request: AuthRequest, validUntil: Date) {
            let validUntil = now.addingTimeInterval(Double(validForDays) * 86_400)
            let request = AuthRequest(
                access: .init(validUntil: iso.string(from: validUntil)),
                aspsp: .init(name: aspspName, country: country),
                state: state,
                redirectUrl: redirectUrl,
                psuType: psuType.rawValue
            )
            return (request, validUntil)
        }

        // Creates (or repoints, for re-auth) the pending Connection row before the browser
        // round-trip, mirroring the web's insert/update in the connect route.
        @MainActor @discardableResult
        public static func prepareConnection(
            existing: Connection? = nil,
            aspspName: String, country: String, state: String, authorizationId: String,
            validUntil: Date, psuType: PsuType = .personal,
            in ctx: ModelContext, now: Date = .now
        ) throws -> Connection {
            let connection = existing ?? Connection(connector: .enablebanking)
            connection.institutionId = aspspName
            connection.institutionName = psuType == .business ? "\(aspspName) Business" : aspspName
            connection.status = .pending
            connection.expiresAt = validUntil
            mergeMetadata([
                "state": state,
                "authorizationId": authorizationId,
                "country": country,
                "psuType": psuType.rawValue,
            ], into: connection)
            connection.updatedAt = now
            if existing == nil { ctx.insert(connection) }
            try ctx.saveTouchingChanges()
            return connection
        }

        // A bank app that does SCA itself opens the redirect in Safari, outside the auth
        // session. It then comes back as a universal link (https) or, via the page served at
        // the redirect path, under the app's own scheme with the same host and path.
        public static func isCallback(_ url: URL, redirect: URL, appScheme: String) -> Bool {
            guard url.scheme == redirect.scheme || url.scheme == appScheme else { return false }
            return url.host() == redirect.host() && url.path() == redirect.path()
        }

        // For a callback that outlived the auth session (app relaunched meanwhile).
        @MainActor
        public static func pendingConnection(forState state: String, in ctx: ModelContext) throws -> Connection? {
            try ctx.fetch(FetchDescriptor<Connection>()).first {
                $0.connector == .enablebanking && $0.status == .pending && storedState(of: $0) == state
            }
        }

        public static func parseCallback(_ url: URL) throws -> (code: String, state: String) {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? {
                items.first { $0.name == name }?.value
            }
            if let error = value("error") { throw CallbackError.bankReported(error) }
            guard let code = value("code"), !code.isEmpty else { throw CallbackError.missingCode }
            guard let state = value("state"), !state.isEmpty else { throw CallbackError.missingState }
            return (code, state)
        }

        // Mirrors the callback route's connection update from the created session. When
        // access.valid_until is absent the expiry simply isn't updated — the web's
        // optional-chained behavior, not a guess.
        @MainActor
        // `status` is passed in because POST /sessions doesn't return one — the caller reads
        // it from GET /sessions/{id}.
        public static func applySession(
            _ session: CreateSessionResponse, status: String, to connection: Connection,
            expectedState: String, in ctx: ModelContext, now: Date = .now
        ) throws {
            guard storedState(of: connection) == expectedState else {
                throw CallbackError.stateMismatch
            }
            connection.sessionId = session.sessionId
            connection.status = status == "AUTHORIZED" ? .active : .pending
            connection.lastError = nil
            if let valid = session.access?.validUntil, let date = parseISO(valid) {
                connection.expiresAt = date
            }
            var meta: [String: Any] = ["sessionStatus": status, "sessionStartedAt": iso.string(from: now)]
            if let aspsp = session.aspsp {
                meta["aspsp"] = ["name": aspsp.name, "country": aspsp.country]
            }
            meta["accountUids"] = EBHelpers.sessionAccounts(session).compactMap(\.uid)
            if let authorized = session.authorized { meta["authorized"] = authorized }
            mergeMetadata(meta, into: connection)
            connection.updatedAt = now
            try ctx.saveTouchingChanges()
        }

        public static func storedState(of connection: Connection) -> String? {
            metadata(of: connection)["state"] as? String
        }

        public static func storedCountry(of connection: Connection) -> String? {
            metadata(of: connection)["country"] as? String
        }

        // When the bank was last signed in to; nil for a session from before this was kept.
        static func sessionStartedAt(of connection: Connection) -> Date? {
            (metadata(of: connection)["sessionStartedAt"] as? String).flatMap(parseISO)
        }

        // Connections from before the choice existed are all personal.
        public static func storedPsuType(of connection: Connection) -> PsuType {
            (metadata(of: connection)["psuType"] as? String).flatMap(PsuType.init) ?? .personal
        }

        // metadataJSON is an opaque jsonb blob (same treatment as Account.metadataJSON):
        // read-merge-write via JSONSerialization, never a Codable struct.
        private static func metadata(of connection: Connection) -> [String: Any] {
            guard let data = connection.metadataJSON,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            return object
        }

        private static func mergeMetadata(_ updates: [String: Any], into connection: Connection) {
            var meta = metadata(of: connection)
            for (key, value) in updates { meta[key] = value }
            connection.metadataJSON = try? JSONSerialization.data(withJSONObject: meta)
        }

        private static func parseISO(_ string: String) -> Date? {
            if let date = iso.date(from: string) { return date }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: string)
        }
    }
}
