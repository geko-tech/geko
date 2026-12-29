import Foundation
import ProjectDescription
import PubGrub
import GekoCore
import GekoLoader
import GekoGraph
import GekoRegistry
import GekoSupport
import Yams

// TODO: move

struct RegistryPackageInfo {
    var package: RegistryPackage
    var source: RegistrySource
    var packageHash: String
}

struct RegistryDependencyGraph {
    var packages: [RegistryPackageInfo]
    var publishedSpecs: [RegistrySpec]
}

struct DependencyGraph {
    var cocoapodsGraph: CocoapodsDependencyGraph
    var registryGraph: RegistryDependencyGraph

    static let empty: DependencyGraph = .init(
        cocoapodsGraph: .init(specs: []),
        registryGraph: .init(packages: [], publishedSpecs: [])
    )
}

// TODO: move this
/// Flattens externalDependencies within graph replacing them with contents of dependency
///
/// In other words, changes `.external(dep)` to `externalDependencies[dep]`
private func flatten(
    dependencies: GekoCore.DependenciesGraph,
    fsCache: CocoapodsFSCache
) -> GekoCore.DependenciesGraph {
    let graph = dependencies.externalDependencies
    var frameworkDependencies = dependencies.externalFrameworkDependencies
    var containsExternalDeps = true

    while containsExternalDeps {
        containsExternalDeps = false

        for key in frameworkDependencies.keys {
            frameworkDependencies[key] = frameworkDependencies[key]!.flatMap { dep in
                let updatedDep: TargetDependency
                if case let .external(name, _) = dep,
                    fsCache.isLocal(name),
                    fsCache.belongsToCurrentPath(name: name) {
                    updatedDep = .local(name: name)
                } else {
                    updatedDep = dep
                }

                switch updatedDep {
                case let .external(name, _):
                    containsExternalDeps = true
                    guard let deps = graph[name] else {
                        fatalError("cannot find \(name) in external deps graph")
                    }
                    return deps
                default:
                    return [updatedDep]
                }
            }
        }
    }

    // dedup
    frameworkDependencies = frameworkDependencies.mapValues { val in
        let set: Set<TargetDependency> = .init(val)
        return Array(set)
    }

    return .init(
        externalDependencies: graph,
        externalProjects: dependencies.externalProjects,
        externalFrameworkDependencies: frameworkDependencies,
        tree: dependencies.tree
    )
}

class DependenciesInteractor {
    typealias Package = String
    typealias Version = ProjectDescription.PackageVersion

    public func install(
        path: AbsolutePath,
        dependenciesDirectory: AbsolutePath,
        generatorPaths: GeneratorPaths,
        config: Config,
        dependencies: ProjectDescription.Dependencies,
        shouldUpdate: Bool,
        repoUpdate: Bool,
        deployment: Bool
    ) async throws -> GekoCore.DependenciesGraph {
        let cocoapodsPathProvider = try CocoapodsPathProvider(dependenciesDirectory: dependenciesDirectory)
        let registryPathProvider = try RegistryPathProvider(dependenciesDirectory: dependenciesDirectory)

        let cocoapodsLockfilePath = cocoapodsPathProvider.lockfilePath
        let registryLockfilePath = registryPathProvider.lockfilePath
        var cocoapodsLockfile: CocoapodsLockfile? = nil
        var registryLockfile: RegistryLockfile? = nil
        if !shouldUpdate, FileHandler.shared.exists(cocoapodsLockfilePath) {
            do {
                cocoapodsLockfile = try CocoapodsLockfile.load(from: cocoapodsLockfilePath)
            } catch {
                logger.warning("Cocoapods.lock file is damaged")
            }
        }
        if !shouldUpdate, FileHandler.shared.exists(registryLockfilePath) {
            do {
                registryLockfile = try RegistryLockfile.load(from: registryLockfilePath)
            } catch {
                logger.warning("Registry.lock file is damaged")
            }
        }

        let dependenciesContext = try await createDependenciesContext(
            projectRootPath: path,
            for: dependencies,
            config: config,
            update: repoUpdate,
            cocoapodsLockfile: cocoapodsLockfile,
            registryLockfile: registryLockfile,
            dependenciesDirectory: dependenciesDirectory,
            cocoapodsCdnCacheDirectory: cocoapodsPathProvider.userRepoCacheDir,
            cocoapodsGitCacheDirectory: cocoapodsPathProvider.userRepoCacheDir,
            registryApiCacheDirectory: cocoapodsPathProvider.userRepoCacheDir,
            generatorPaths: generatorPaths
        )

        let dependenciesGraph = try await dependenciesContext.resolve()

        let newCocoapodsLockfile = CocoapodsLockfile.from(dependenciesGraph: dependenciesGraph.cocoapodsGraph)
        let newRegistryLockfile = RegistryLockfile.from(dependenciesGraph: dependenciesGraph.registryGraph)

        logger.info("Installing Cocoapods dependencies", metadata: .subsection)
        let cocoapodsDownloader = CocoapodsDependencyDownloader(
            pathProvider: cocoapodsPathProvider
        )

        var graph = try await installCocoapodsDependencies(
            dependenciesGraph.cocoapodsGraph,
            defaultForceLinking: dependencies.cocoapods!.defaultForceLinking,
            forceLinking: dependencies.cocoapods!.forceLinking ?? [:],
            pathProvider: cocoapodsPathProvider,
            fsCache: dependenciesContext.cocoapodsFSCache
        )

        logger.info("Installing Registry dependencies", metadata: .subsection)
        let registryGraph = try await RegistryDependenciesInstaller(
            registryPathProvider: registryPathProvider
        ).install(dependencies: dependenciesGraph.registryGraph)

        try graph = graph.merging(with: registryGraph)

        graph = try flatten(
            dependencies: graph,
            fsCache: dependenciesContext.cocoapodsFSCache
        )

        if deployment {
            guard let cocoapodsLockfile else {
                throw CocoapodsInteractorError.missingLockfileInDeployment
            }
            guard let registryLockfile else {
                throw CocoapodsInteractorError.missingLockfileInDeployment
            }

            try cocoapodsLockfile.compare(to: newCocoapodsLockfile)
            try registryLockfile.compare(to: newRegistryLockfile)
        }
        try newCocoapodsLockfile.write(to: cocoapodsLockfilePath)
        try newRegistryLockfile.write(to: registryLockfilePath)

        // TODO: cleanup
        // let cleanupService = CocoapodsCleanupService(pathProvider: cocoapodsPathProvider)
        // try cleanupService.cleanup()

        try? save(dependencies: dependencies.cocoapods!, lockfile: newCocoapodsLockfile, path: FileHandler.shared.currentPath)

        return graph
    }

    public func clean(dependenciesDirectory _: AbsolutePath) throws {
        logger.info("Cleaning up Cocoapods dependencies")
    }

    // TODO:

    public func needFetch(dependencies: CocoapodsDependencies, path: AbsolutePath) throws -> Bool {
        let clock = WallClock()
        let timer = clock.startTimer()

        let sandboxLockfileFilePath = path.appending(component: Constants.GekoUserCacheDirectory.name)
            .appending(component: Constants.DependenciesDirectory.cocoapodsSandboxName)

        guard FileHandler.shared.exists(sandboxLockfileFilePath) else {
            return true
        }

        let pathProvider = try CocoapodsPathProvider(
            dependenciesDirectory: path.appending(component: Constants.gekoDirectoryName)
                .appending(component: Constants.DependenciesDirectory.name)
        )
        let lockfilePath = pathProvider.lockfilePath
        guard let lockfile = try? CocoapodsLockfile.load(from: lockfilePath) else {
            logger.debug("CocoapodsSandbox.lock is not present. Fetching...")
            return true
        }
        let currentDependencies = CocoapodsDependenciesSandbox(dependencies: dependencies, lockfile: lockfile)

        let oldDependeciesData = try FileHandler.shared.readTextFile(sandboxLockfileFilePath)
        let oldDependecies = try YAMLDecoder().decode(CocoapodsDependenciesSandbox.self, from: oldDependeciesData)

        let result = currentDependencies != oldDependecies

        if result {
            logger.debug("CocoapodsSandbox.lock does not match requested dependencies. Fetching...")
        } else {
            logger.debug("CocoapodsSandbox.lock matches requested dependencies. Skipping fetch.")
        }

        logger.debug("Cocoapods needFetch check time: \(timer.stop())")

        return result
    }

    private func save(dependencies: CocoapodsDependencies, lockfile: CocoapodsLockfile, path: AbsolutePath) throws {
        let currentDependencies = try sandboxData(from: dependencies, lockfile: lockfile)

        let sandboxLockfileFilePath = path.appending(component: Constants.GekoUserCacheDirectory.name)
            .appending(component: Constants.DependenciesDirectory.cocoapodsSandboxName)

        try FileHandler.shared.write(currentDependencies, path: sandboxLockfileFilePath, atomically: true)
    }

    private func sandboxData(
        from dependencies: CocoapodsDependencies,
        lockfile: CocoapodsLockfile
    ) throws -> String {
        let model = CocoapodsDependenciesSandbox(dependencies: dependencies, lockfile: lockfile)

        let encoder = YAMLEncoder()
        encoder.options.sortKeys = true

        return try encoder.encode(model)
    }
}

// MARK: - Repo

extension DependenciesInteractor {
    private func createRepos(
        for deps: CocoapodsDependencies,
        repoUpdate: Bool,
        pathProvider: CocoapodsPathProviding
    ) throws -> (cdnRepos: [String: CocoapodsRepo], gitRepos: [String: CocoapodsRepo]) {
        var cdnRepos: [String: CocoapodsRepo] = [:]
        var gitRepos: [String: CocoapodsRepo] = [:]

        let cdnRepoFactory: (String) throws -> CocoapodsRepo = { source in
            guard let url = URL(string: source) else {
                throw CocoapodsInteractorError.invalidRepoUrl(source)
            }
            return CocoapodsRepo(
                source: url,
                repoUpdate: repoUpdate,
                pathProvider: pathProvider,
                cocoapodsRepoDataProvider: CocoapodsRepoDataProviderCdn()
            )
        }
        let gitRepoFactory: (String) throws -> CocoapodsRepo = { source in
            guard let url = URL(string: source) else {
                throw CocoapodsInteractorError.invalidRepoUrl(source)
            }
            return CocoapodsRepo(
                source: url,
                repoUpdate: repoUpdate,
                pathProvider: pathProvider,
                cocoapodsRepoDataProvider: CocoapodsRepoDataProviderGit()
            )
        }

        for repo in deps.repos {
            guard cdnRepos[repo] == nil else { continue }
            cdnRepos[repo] = try cdnRepoFactory(repo)
        }

        for gitRepo in deps.gitRepos {
            guard gitRepos[gitRepo] == nil else { continue }
            gitRepos[gitRepo] = try gitRepoFactory(gitRepo)
        }

        for dependency in deps.dependencies {
            switch dependency {
            case let .cdn(_, _, source):
                guard let source, cdnRepos[source] == nil else { break }
                cdnRepos[source] = try cdnRepoFactory(source)
            case let .gitRepo(_, _, source):
                guard let source, gitRepos[source] == nil else { break }
                gitRepos[source] = try gitRepoFactory(source)
            default:
                break
            }
        }

        return (cdnRepos, gitRepos)
    }

    private func createGitSources(
        for deps: CocoapodsDependencies
    ) -> [CocoapodsGitInteractor.Source] {
        var sources: [CocoapodsGitInteractor.Source] = []

        for dependency in deps.dependencies {
            switch dependency {
            case let .git(name, source, ref):
                sources.append(.init(source: source, name: name, ref: ref))
            default:
                break
            }
        }

        return sources
    }

    private func createPathConfigs(for deps: CocoapodsDependencies) -> [CocoapodsPathInteractor.PathConfig] {
        return deps.dependencies.compactMap { dependency in
            if case let .path(name, path) = dependency {
                return .init(name: name, path: path)
            }
            return nil
        }
    }

    private func downloadGitRepos(
        gitRepos: [String],
        config: Config,
        pathProvider: CocoapodsPathProvider,
        repoUpdate: Bool
    ) async throws {
        for source in gitRepos {
            let downloader = CocoapodsRepoGitSourceUpdater(
                config: config,
                source: source,
                repoUpdate: repoUpdate,
                pathProvider: pathProvider
            )

            try await downloader.download()
        }
    }
}
