import Collections
import Foundation
import GekoCocoapods
import GekoGraph
import GekoLoader
import GekoRegistry
import GekoSupport
import ProjectDescription
import PubGrub

struct RegistryPublishedCache {
    var specs: [String: RegistrySpec]
}

func initializeRegistryPublishedCache(
    projectRootPath: AbsolutePath,
    fileHandler: FileHandling = FileHandler.shared
) throws -> RegistryPublishedCache {
    // TODO: check for spec duplication both in here and between published, cocoapods, and remote registry

    var specs: [String: RegistrySpec] = [:]

    let specsDirectory = projectRootPath.appending(components: [
        Constants.gekoDirectoryName,
        Constants.DependenciesDirectory.publishedDirectoryName
    ])
    let specsGlob = specsDirectory.appending(component: "*.{yml,yaml}")

    let specFiles = try fileHandler.glob([specsGlob], excluding: [])

    for filePath in specFiles {
        let name = filePath.basenameWithoutExt
        let data = try fileHandler.readFile(filePath)
        let spec: RegistrySpec = try parseYaml(data, context: .file(path: filePath))
        specs[name] = spec
    }

    return RegistryPublishedCache(specs: specs)
}

extension RegistryPublishedCache {
    func allPublishedPackages() -> [String] {
        return Array(specs.keys)
    }

    func package(for name: String) -> RegistrySpec {
        return specs[name]!
    }

    func dependencies(for name: String, version: PackageVersion) -> OrderedDictionary<String, CocoapodsVersionRange> {
        let spec = specs[name]!

        return try spec.dependencies.reduce(into: [:]) { acc, kv in
            acc[kv.key] = kv.value
        }
    }

    func availableVersions(of name: String) -> [PackageVersion] {
        guard let version = specs[name]?.version else { return [] }

        return [version]
    }
}
