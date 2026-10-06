import Foundation
import ProjectDescription
import GekoCore
import GekoGraph
import GekoSupport
import GekoCocoapods
import GekoRegistry
import ProjectDescription

enum RegistryDependenciesInstallerError: Error, FatalError {
    case missingPathFieldForLocalPackage(packageName: String, packagePath: String)
    case missingUrlFieldForRemotePackage(packageName: String, packageUrl: String)
    case invalidUrlFieldForRemotePackage(packageName: String, packageUrl: String)

    var description: String {
        switch self {
        case let .missingPathFieldForLocalPackage(packageName, packagePath):
            return "Local package \(packageName) at \(packagePath) is missing required field 'artifact.path'"
        case let .missingUrlFieldForRemotePackage(packageName, packageUrl):
            return "Remote package \(packageName) at \(packageUrl) is missing required field 'artifact.url'"
        case let .invalidUrlFieldForRemotePackage(packageName, packageUrl):
            return "Remote package \(packageName) at \(packageUrl) has invalid 'artifact.url' field"
        }
    }

    var type: ErrorType { return .abort }
}

final class RegistryDependenciesInstaller {
    let registryPathProvider: RegistryPathProvider

    let fileHandler: FileHandling
    let fileClient: FileClienting

    init(
        registryPathProvider: RegistryPathProvider,
        fileHandler: FileHandling = FileHandler.shared,
        fileClient: FileClienting = RetryingFileClient(fileClienting: FileClient())
    ) {
        self.registryPathProvider = registryPathProvider
        self.fileHandler = fileHandler
        self.fileClient = fileClient
    }

    func install(dependencies: consuming RegistryDependencyGraph) async throws -> GekoCore.DependenciesGraph {
        var result = GekoCore.DependenciesGraph.none

        for packageInfo in dependencies.packages {
            let installedPath = try await install(packageInfo: packageInfo)
            let graph = try generateGraph(for: packageInfo.package, at: installedPath)

            result = try result.merging(with: graph)
        }

        return result
    }

    func install(packageInfo: RegistryPackageInfo) async throws -> AbsolutePath {
        let spec = packageInfo.package
        let destination = registryPathProvider.packageInstallationDir(for: spec.name)

        switch packageInfo.source {
        case let .api(hostUrlStr):
            let hostUrl = URL(string: hostUrlStr)!

            guard let urlString = spec.artifact.url else {
                throw RegistryDependenciesInstallerError.missingUrlFieldForRemotePackage(
                    packageName: spec.name, packageUrl: hostUrlStr
                )
            }

            guard var url = URL(string: urlString) else {
                throw RegistryDependenciesInstallerError.invalidUrlFieldForRemotePackage(
                    packageName: spec.name, packageUrl: urlString
                )
            }
            if url.scheme == nil {
                url = URL(string: "\(hostUrl)/\(url.absoluteString)")!
            }

            let cacheDir = registryPathProvider.packageContentsCacheDir(
                for: spec.name,
                version: spec.version,
                checksum: packageInfo.packageHash
            )

            if fileHandler.exists(cacheDir) {
                // Dependency is already downloaded. Copying from cache.
                logger.debug("Copying \(spec.name) \(spec.version) from cache")

                try fileHandler.replace(destination, with: cacheDir)
                return destination
            }

            logger.info("Downloading \(spec.name) \(spec.version)")
            let archive = try await fileClient.download(url: url)
            defer { try? fileHandler.delete(archive) }

            // TODO: calculate sha256 for archive

            let unzippedDir: AbsolutePath

            do {
                unzippedDir = try FileUnarchiver(path: archive).unarchive()
            } catch {
                logger.error("Unable to unzip file from \(url.absoluteString)")
                throw error
            }

            try fileHandler.createFolder(cacheDir.parentDirectory)
            try fileHandler.move(from: unzippedDir, to: cacheDir)

            try fileHandler.createFolder(destination.removingLastComponent())
            try fileHandler.replace(destination, with: cacheDir)

            return destination

        case .git:
            fatalError("not implemented")
        case let .path(path):
            guard let pathString = spec.artifact.path else {
                throw RegistryDependenciesInstallerError.missingPathFieldForLocalPackage(
                    packageName: spec.name, packagePath: path
                )
            }

            let path = try FilePath(validatingAbsolutePath: pathString)
            fatalError(" ------ \(path)")
            return path
        case .published:
            fatalError("not implemented")
        }
    }

    func generateGraph(
        for package: RegistryPackage,
        at path: AbsolutePath
    ) throws -> GekoCore.DependenciesGraph {
        var targets: [String: Target] = [:]
        var targetDependencies: [String: TargetDependency] = [:]
        var frameworkDependencies: [AbsolutePath: [TargetDependency]] = [:]
        var localDependencies: [String: TargetDependency] = [:]

        // TODO: check for duplicated modules

        for module in package.modules {
            if module.precompiledArtifactPath != nil {
                let (target, path) = try precompiledTarget(from: module, at: path)

                targetDependencies[module.name] = target
                localDependencies[module.name] = target

                continue
            }

            guard let product = convertProduct(module.product) else {
                fatalError("invalid module \(module.name) in package \(package.name)")
            }

            let target = ProjectDescription.Target(
                name: module.name,
                destinations: Destinations.iOS,
                product: product,
                sources: SourceFilesList(globs: module.sources ?? []),
                resources: ResourceFileElements(resources: module.resources ?? []),
                dependencies: [],
                settings: module.settings
            )

            targets[module.name] = target
            targetDependencies[module.name] = .project(target: target.name, path: path)
            localDependencies[module.name] = .target(name: target.name)
        }

        for module in package.modules {
            var dependencies: [TargetDependency] = []
            for dep in (module.dependencies ?? []) {
                switch dep.type {
                case .external:
                    dependencies.append(.external(name: dep.name))
                case .local:
                    guard let localDep = localDependencies[dep.name] else {
                        fatalError()
                    }
                    dependencies.append(localDep)
                }
            }

            guard let dep = localDependencies[module.name] else {
                fatalError()
            }

            switch dep {
                case let .target(name, _, _):
                    targets[name]!.dependencies = dependencies
                case let .framework(path, _, _),
                     let .library(path, _, _, _),
                     let .xcframework(path, _, _):
                    frameworkDependencies[path] = dependencies
                case .macro, .xctest, .external, .local, .sdk,
                     .local, .project, .bundle:
                    break
            }
        }

        let project = Project(
            name: package.name,
            targets: targets.values.sorted(by: { $0.name < $1.name })
        )

        let treeDependency = DependenciesGraph.TreeDependency(
            version: package.version.value,
            dependencies: package.dependencies.map { $0.name }
        )


        return .init(
            externalDependencies: [package.name: Array(targetDependencies.values)],
            externalProjects: project.targets.isEmpty ? [:] : [path: project],
            externalFrameworkDependencies: frameworkDependencies,
            // TODO: geko tree command support
            tree: [package.name: treeDependency]
        )
    }

    func precompiledTarget(
        from module: RegistryPackage.Module,
        at path: AbsolutePath
    ) throws -> (target: TargetDependency, path: AbsolutePath) {
        assert(module.precompiledArtifactPath != nil)

        let precompiledArtifactPath = module.precompiledArtifactPath!

        var artifactPath = try FilePath(validating: precompiledArtifactPath)
        if artifactPath.isRelative {
            artifactPath = path.appending(artifactPath)
        }

        switch module.product {
        case .xcframework:
            return (.xcframework(path: artifactPath), artifactPath)
        case .macro:
            return (.macro(path: artifactPath), artifactPath)
        case .framework, .staticFramework:
            return (.framework(path: artifactPath), artifactPath)
        case .bundle:
            return (.bundle(path: artifactPath), artifactPath)
        }
    }
}

private func convertProduct(_ product: RegistryPackage.Module.Product) -> ProjectDescription.Product? {
    switch product {
    case .xcframework:
        return nil
    case .macro:
        return .macro
    case .framework:
        return .framework
    case .staticFramework:
        return .staticFramework
    case .bundle:
        return .bundle
    }
}
