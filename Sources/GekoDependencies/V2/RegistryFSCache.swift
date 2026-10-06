import Collections
import Crypto
import Foundation
import ProjectDescription
import GekoCocoapods
import GekoCore
import GekoLoader
import GekoRegistry
import GekoSupport

fileprivate struct RegistryEntry {
    var name: String
    var version: PackageVersion
    var flavor: String?
    var source: RegistrySource
    var package: RegistryPackage
    var packageHash: String
}

struct RegistryFSCache {
    typealias Version = ProjectDescription.PackageVersion

    private var entries: [String: RegistryEntry]
    private var pathEntries: [AbsolutePath: String]
    private var generatorPaths: GeneratorPaths

    fileprivate init(
        entries: [String: RegistryEntry],
        pathEntries: [AbsolutePath: String],
        generatorPaths: GeneratorPaths
    ) {
        self.entries = entries
        self.pathEntries = pathEntries
        self.generatorPaths = generatorPaths
    }
}

func createAndInitializeRegistryFSCache(
    dependencies: RegistryDependencies,
    update: Bool,
    config: Config,
    generatorPaths: GeneratorPaths,
    fileHandler: FileHandling = FileHandler.shared
) async throws -> RegistryFSCache {
    let jsonDecoder = JSONDecoder()
    var entries: [String: RegistryEntry] = [:]
    var pathEntries: [AbsolutePath: String] = [:]

    for dependency in dependencies.dependencies {
        switch dependency {
        case let .local(path, flavor):
            let path = try generatorPaths.resolve(path: path)
            let data = try fileHandler.readFile(path)
            let package = try jsonDecoder.decode(RegistryPackage.self, from: data)
            let hash = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
            entries[package.name] = RegistryEntry(
                name: package.name,
                version: package.version,
                flavor: flavor,
                source: .path(path: path.pathString),
                package: package,
                packageHash: hash
            )
            pathEntries[path] = package.name
        case .remote:
            break
        }
    }

    return RegistryFSCache(
        entries: entries,
        pathEntries: pathEntries,
        generatorPaths: generatorPaths
    )
}

extension RegistryFSCache {
    func packageInfo(for name: String, version: Version) -> RegistryPackageInfo {
        let entry = entries[name]!

        return RegistryPackageInfo(
            package: entry.package,
            source: entry.source,
            packageHash: entry.packageHash
        )
    }

    func dependencies(for name: String, version: CocoapodsVersion) throws -> OrderedDictionary<String, CocoapodsVersionRange> {
        let package = entries[name]!.package

        return try package.dependencies.reduce(into: [:]) { acc, dep in
            acc[dep.name] = dep.requirement
        }
    }

    func nameAndVersion(at path: AbsolutePath) throws -> (String, PackageVersion)? {
        let path = try generatorPaths.resolve(path: path)
        guard let name = pathEntries[path] else { return nil }
        guard let version = entries[name]?.version else { return nil }
        return (name, version)
    }

    func version(of name: String) -> PackageVersion? {
        return entries[name]?.version
    }

    func availableVersions(of name: String) -> [PackageVersion] {
        guard let version = entries[name]?.version else { return [] }

        return [version]
    }
}
