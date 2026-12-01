import Foundation
import CryptoKit

extension CoreLogic {
    // A stock broker's history saved on an investment account (D20).
    public enum BrokerEvents {
        // The same row gets the same id on every device, so two devices saving it converge on
        // one CloudKit record instead of a duplicate, with no uniqueness constraint (D4). A
        // version 8 UUID from the first 16 bytes of SHA-256("BrokerEvent|<account id>|<import key>").
        public static func recordId(accountId: UUID, importKey: String) -> UUID {
            let digest = SHA256.hash(data: Data("BrokerEvent|\(accountId.uuidString)|\(importKey)".utf8))
            var b = Array(digest.prefix(16))
            b[6] = (b[6] & 0x0F) | 0x80
            b[8] = (b[8] & 0x3F) | 0x80
            return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        }
    }
}
