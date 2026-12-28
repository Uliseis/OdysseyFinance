import SwiftUI
import UIKit
import CoreIntegrations

struct Bank: Identifiable {
    // As in the institution's name, lowercased.
    let name: String
    let appId: Int
    let mark: String
    let hex: String
    var id: Int { appId }

    // A business name comes before the bank it belongs to: the first match wins.
    static let all = [
        Bank(name: "revolut business", appId: 1_436_969_262, mark: "R", hex: "#191c1f"),
        Bank(name: "revolut", appId: 932_493_382, mark: "R", hex: "#191c1f"),
        Bank(name: "abanca business", appId: 1_118_374_698, mark: "A", hex: "#3f74c9"),
        Bank(name: "abanca", appId: 1_542_078_962, mark: "A", hex: "#3f74c9"),
        Bank(name: "myinvestor", appId: 1_587_906_669, mark: "M", hex: "#5b4bc4"),
        Bank(name: "trading212", appId: 566_325_832, mark: "T", hex: "#0f7fb8"),
        Bank(name: "american express", appId: 551_787_530, mark: "AX", hex: "#1f5fa8"),
        Bank(name: "ing", appId: 774_858_627, mark: "ING", hex: "#d9570a"),
    ]

    static func named(_ institution: String) -> Bank? {
        let institution = institution.lowercased().replacingOccurrences(of: "trading 212", with: "trading212")
        return all.first { institution == $0.name || institution.hasPrefix($0.name + " ") }
    }
}

// The banks' real app icons, fetched from the App Store and kept in Caches. They are the banks'
// artwork, so they never go in this public repo. Every bank is asked for, not only the ones
// in use, so the request says nothing about the user.
@MainActor
@Observable
final class BankIcons {
    static let shared = BankIcons()

    private(set) var images: [Int: UIImage] = [:]

    private static let folder = URL.cachesDirectory.appending(path: "BankIcons", directoryHint: .isDirectory)
    private static func file(_ appId: Int) -> URL { folder.appending(path: "\(appId).jpg") }
    private static let maxAge: TimeInterval = 30 * 86_400

    private init() {
        for bank in Bank.all {
            if let data = try? Data(contentsOf: Self.file(bank.appId)) { images[bank.appId] = Self.image(data) }
        }
    }

    // A failure keeps what there is; the next launch tries again.
    func refresh() async {
        let due = Bank.all.contains { bank in
            let saved = try? Self.file(bank.appId).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return images[bank.appId] == nil || (saved ?? .distantPast).timeIntervalSinceNow < -Self.maxAge
        }
        let client = AppIconClient()
        guard due, let urls = try? await client.iconURLs(for: Bank.all.map(\.appId)) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        await withTaskGroup(of: (Int, Data?).self) { group in
            for (id, url) in urls { group.addTask { (id, try? await client.icon(at: url)) } }
            for await (id, data) in group {
                guard let data, let image = Self.image(data) else { continue }
                images[id] = image
                try? data.write(to: Self.file(id), options: .atomic)
            }
        }
    }

    // Sized for the largest badge at 3x.
    private static func image(_ data: Data) -> UIImage? {
        UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 168, height: 168))
    }
}
