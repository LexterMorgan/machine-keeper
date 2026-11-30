import Foundation

/// Reads the data-only rule catalogue shipped in the app bundle. The app never
/// defines cache paths itself; this only lets the scan measure the same paths
/// the CLI reports and keeps personal-file overlap checks honest.
enum ScanRuleCatalog {
    private struct Catalog: Decodable {
        struct Rule: Decodable {
            let id: String
            let paths: [String]
        }

        let rules: [Rule]
    }

    static func cleanupTargets(bundle: Bundle = .main) -> [String: [String]] {
        let candidates = [
            bundle.url(forResource: "rules.default.json", withExtension: nil),
            bundle.url(
                forResource: "rules.default",
                withExtension: "json",
                subdirectory: "cli"
            ),
        ].compactMap { $0 }
        guard let url = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }),
            let data = try? Data(contentsOf: url),
            let catalog = try? JSONDecoder().decode(Catalog.self, from: data)
        else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: catalog.rules.map { ($0.id, $0.paths) })
    }
}
