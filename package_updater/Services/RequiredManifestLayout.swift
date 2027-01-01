import AlphaLagoonPaths
import Foundation

/// Lecture fail-closed des manifests générés. Aucun chemin `~/…` inventé.
enum RequiredManifestLayout {
    enum LoadError: Error, LocalizedError {
        case missing(String)
        case invalid(String)
        case missingKey(String)

        var errorDescription: String? {
            switch self {
            case let .missing(path): return "manifest introuvable : \(path)"
            case let .invalid(detail): return "manifest invalide : \(detail)"
            case let .missingKey(key): return "manifest : clé \(key) absente"
            }
        }
    }

    struct Loaded: Equatable {
        var layout: InstallManifestLayout
        var launcherManifestPath: String
        var installManifestPath: String
    }

    nonisolated static func load() throws -> Loaded {
        let installURL = AlphaLagoonPaths.installManifestURL()
        guard FileManager.default.fileExists(atPath: installURL.path) else {
            throw LoadError.missing(installURL.path)
        }
        let install = try readObject(installURL)
        guard let paths = install["paths"] as? [String: Any] else {
            throw LoadError.invalid("paths manquant dans \(installURL.path)")
        }
        var resolved: [String: String] = [:]
        for key in ["python_base", "rust_base", "xcode_base", "config_dir", "suite_root"] {
            guard let value = paths[key] as? String, !value.isEmpty else {
                throw LoadError.missingKey("paths.\(key)")
            }
            resolved[key] = value
        }
        let configDir = InstallManifestLayout.expandManifestPath(resolved["config_dir"]!)
        let launcherURL = AlphaLagoonPaths.launcherManifestURL(
            configDataDir: URL(fileURLWithPath: configDir, isDirectory: true)
        )
        guard FileManager.default.fileExists(atPath: launcherURL.path) else {
            throw LoadError.missing(launcherURL.path)
        }
        let launcher = try readObject(launcherURL)
        for key in ["python_base", "rust_base", "xcode_base"] {
            guard let value = launcher[key] as? String, !value.isEmpty else {
                throw LoadError.missingKey(key)
            }
            resolved[key] = value
        }
        let layout = InstallManifestLayout(
            pythonBase: InstallManifestLayout.expandManifestPath(resolved["python_base"]!),
            rustBase: InstallManifestLayout.expandManifestPath(resolved["rust_base"]!),
            xcodeBase: InstallManifestLayout.expandManifestPath(resolved["xcode_base"]!),
            configDir: InstallManifestLayout.expandManifestPath(resolved["config_dir"]!),
            suiteRoot: InstallManifestLayout.expandManifestPath(resolved["suite_root"]!)
        )
        return Loaded(
            layout: layout,
            launcherManifestPath: launcherURL.path,
            installManifestPath: installURL.path
        )
    }

    nonisolated static func loadIfAvailable() -> Loaded? {
        try? load()
    }

    nonisolated private static func readObject(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoadError.invalid(url.path)
        }
        return object
    }
}
