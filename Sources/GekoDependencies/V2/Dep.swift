import Collections
import Foundation
import GekoCocoapods
import GekoGraph
import GekoLoader
import GekoRegistry
import GekoSupport
import ProjectDescription
import PubGrub

private let rootName = "root"

struct SpecAndVersion: Hashable, Equatable {
    var name: String
    var version: PackageVersion
}

private struct UrlAndRef: Hashable {
    var url: String
    var ref: String
}

enum DependencySource: Hashable {
    case cocoapodsCdn(url: String)
    case cocoapodsGit(url: String)
    case cocoapodsFS
    case registryApi(url: String)
    case registryGit(url: String)
    case registryFS
    case registryPublished
}

enum DependencySourceSpecifier {
    case anyCocoapodsCdn
    case anyCocoapodsGit
    case cocoapodsCdn(url: String)
    case cocoapodsGit(url: String)
    case cocoapodsFS
    case anyRegistry
    case registryApi(url: String)
    case registryGit(url: String)
    case registryFS
    case registryPublished
}

class DependenciesContext {
    typealias Package = String
    typealias Version = CocoapodsVersion

    let projectDependencies: ProjectDescription.Dependencies

    let defaultSources: [DependencySource]
    let cocoapodsLockfile: CocoapodsLockfile?
    let registryLockfile: RegistryLockfile?

    var cocoapodsRepoCaches: [String: CocoapodsRepoCache]
    var cocoapodsFSCache: CocoapodsFSCache

    var registryRepoCaches: [String: RegistryRepoCache]
    var registryFSCache: RegistryFSCache
    var registryPublishedCache: RegistryPublishedCache

    var packageDecisions: [String: DependencySourceSpecifier]
    var packageVersionDecisions: [SpecAndVersion: DependencySource]

    var availableVersionsCache: [String: [PackageVersion]]

    init(
        defaultSources: [DependencySource],
        rootDependencies: ProjectDescription.Dependencies,
        cocoapodsLockfile: CocoapodsLockfile?,
        registryLockfile: RegistryLockfile?,
        packageDecisions: [String: DependencySourceSpecifier],
        cocoapodsRepoCaches: [String: CocoapodsRepoCache],
        cocoapodsFSCache: CocoapodsFSCache,
        registryRepoCaches: [String: RegistryRepoCache],
        registryFSCache: RegistryFSCache,
        registryPublishedCache: RegistryPublishedCache
    ) {
        self.projectDependencies = rootDependencies
        self.cocoapodsLockfile = cocoapodsLockfile
        self.registryLockfile = registryLockfile
        self.defaultSources = defaultSources
        self.packageDecisions = packageDecisions
        self.cocoapodsRepoCaches = cocoapodsRepoCaches
        self.cocoapodsFSCache = cocoapodsFSCache
        self.registryRepoCaches = registryRepoCaches
        self.registryFSCache = registryFSCache
        self.registryPublishedCache = registryPublishedCache

        // source of each version is determined during version resolution
        self.packageVersionDecisions = [:]
        self.availableVersionsCache = [:]
    }

    func resolve() async throws -> DependencyGraph {
        let resolver = PubGrubSolver(dependencyProvider: self)

        let resolvedPackages: [Package: Version]
        do {
            resolvedPackages = try await resolver.resolve(package: rootName, version: Version(1, 0, 0))
        } catch let PubGrubError<Package, Version>.noSolution(derivationTree) {
            throw CocoapodsDependenciesResolverError.noSolution(
                DefaultStringReporter.report(derivationTree: derivationTree, colored: Environment.shared.shouldOutputBeColoured)
            )
        }

        typealias SpecsMap = [String: (
            spec: CocoapodsSpec,
            version: CocoapodsVersion,
            subspecs: Set<String>,
            source: CocoapodsSource
        )]
        var specs: SpecsMap = [:]

        var packages: [RegistryPackageInfo] = []
        var publishedPackages: [RegistrySpec] = []

        for (package, version) in resolvedPackages {
            guard package != "root" else { continue }

            guard let source = packageVersionDecisions[SpecAndVersion(name: package, version: version)] else {
                // TODO:
                fatalError()
            }

            let components = package.components(separatedBy: "/")
            let name = components[0]

            if specs[name] == nil {
                switch source {
                case let .cocoapodsCdn(url), let .cocoapodsGit(url):
                    let spec = try await cocoapodsRepoCaches[url]!.spec(for: name, version: version)
                    let specSource = if case .cocoapodsCdn = source {
                        CocoapodsSource.cdn(url: url)
                    } else {
                        CocoapodsSource.gitRepo(url: url)
                    }

                    specs[name] = (spec, version, [], specSource)
                case .cocoapodsFS:
                    let (spec, source) = try cocoapodsFSCache.specAndSource(for: name, version: version)

                    specs[name] = (spec, version, [], source)
                case let .registryApi(url):
                    let (package, hash) = try await registryRepoCaches[url]!.specWithHash(for: name, version: version)
                    packages.append(RegistryPackageInfo(
                        package: package,
                        source: RegistrySource.api(url: url),
                        packageHash: hash
                    ))
                case let .registryGit(url):
                    continue
                case .registryFS:
                    let packageInfo = try registryFSCache.packageInfo(for: name, version: version)

                    packages.append(packageInfo)
                case .registryPublished:
                    let package = registryPublishedCache.package(for: name)
                    publishedPackages.append(package)
                }
            }

            if components.count > 1 {
                let subspec = components[1...].joined(separator: "/")
                specs[name]!.subspecs.insert(subspec)
            }
        }

        return DependencyGraph(
            cocoapodsGraph: CocoapodsDependencyGraph(specs: Array(specs.values)),
            registryGraph: RegistryDependencyGraph(
                packages: packages,
                publishedSpecs: publishedPackages
            )
        )
    }
}

func createDependenciesContext(
    projectRootPath: AbsolutePath,
    for dependencies: ProjectDescription.Dependencies,
    config: Config,
    update: Bool,
    cocoapodsLockfile: CocoapodsLockfile?,
    registryLockfile: RegistryLockfile?,
    dependenciesDirectory: AbsolutePath,
    cocoapodsCdnCacheDirectory: AbsolutePath,
    cocoapodsGitCacheDirectory: AbsolutePath,
    registryApiCacheDirectory: AbsolutePath,
    generatorPaths: GeneratorPaths
) async throws -> DependenciesContext {
    var seenDefaultSources: Set<DependencySource> = []
    var defaultSources: [DependencySource] = []

    var seenSources: Set<DependencySource> = []
    var sources: [DependencySource] = []

    var cocoapodsRepoCaches: [String: CocoapodsRepoCache] = [:]
    var registryRepoCaches: [String: RegistryRepoCache] = [:]

    // TODO: duplicate dependencies check

    if let registry = dependencies.registry {
        depLoop: for dep in registry.dependencies {
            let depSource: DependencySource

            switch dep {
            case let .remote(_name, _requirement, registry, _flavor):
                guard let registry else { continue depLoop }
                switch registry {
                case let RegistryDependencies.Registry.remote(url):
                    depSource = .registryApi(url: url)
                case let RegistryDependencies.Registry.git(url):
                    depSource = .registryGit(url: url)
                }
            case .local:
                depSource = .registryFS
            }

            if seenSources.insert(depSource).inserted {
                sources.append(depSource)
            }
        }
    }

    var localPodspecs: [(name: String, path: AbsolutePath)] = []
    var remoteGitPodspecs: [(name: String, url: String, ref: CocoapodsDependencies.GitRef)] = []

    if let cocoapods = dependencies.cocoapods {
        depLoop: for dep in cocoapods.dependencies {
            let depSource: DependencySource

            switch dep {
            case let .git(name, source, ref):
                remoteGitPodspecs.append((name: name, url: source, ref: ref))
                depSource = .cocoapodsFS
            case let .path(name, path):
                localPodspecs.append((name: name, path: path))
                depSource = DependencySource.cocoapodsFS
            case let .cdn(_name, _requirement, source):
                guard let source else { continue depLoop }
                depSource = DependencySource.cocoapodsCdn(url: source)
            case let .gitRepo(_name, _requirement, source):
                guard let source else { continue depLoop }
                depSource = DependencySource.cocoapodsGit(url: source)
            }

            if seenSources.insert(depSource).inserted {
                sources.append(depSource)
            }
        }
    }

    if let registry = dependencies.registry {
        for registry in registry.registries {
            switch registry {
            case let .remote(url):
                let defaultSource = DependencySource.registryApi(url: url)
                if seenDefaultSources.insert(defaultSource).inserted {
                    defaultSources.append(defaultSource)
                }
                if seenSources.insert(defaultSource).inserted {
                    sources.append(defaultSource)
                }

            case let .git(url):
                let defaultSource = DependencySource.registryGit(url: url)
                if seenDefaultSources.insert(defaultSource).inserted {
                    defaultSources.append(defaultSource)
                }
                if seenSources.insert(defaultSource).inserted {
                    sources.append(defaultSource)
                }
            }
        }
    }

    if let cocoapods = dependencies.cocoapods {
        for url in cocoapods.repos {
            let defaultSource = DependencySource.cocoapodsCdn(url: url)
            if seenDefaultSources.insert(defaultSource).inserted {
                defaultSources.append(defaultSource)
            }
            if seenSources.insert(defaultSource).inserted {
                sources.append(defaultSource)
            }
        }

        for url in cocoapods.gitRepos {
            let defaultSource = DependencySource.cocoapodsGit(url: url)
            if seenDefaultSources.insert(defaultSource).inserted {
                defaultSources.append(defaultSource)
            }
            if seenSources.insert(defaultSource).inserted {
                sources.append(defaultSource)
            }
        }
    }

    let cocoapodsFSCache = try await createAndInitializeCocoapodsFSCache(
        projectRootPath: projectRootPath,
        localPodspecs: localPodspecs,
        remoteGitPodspecs: remoteGitPodspecs,
        update: update,
        config: config,
        generatorPaths: generatorPaths,
        cocoapodsPathProvider: CocoapodsPathProvider(
            dependenciesDirectory: dependenciesDirectory
        )
    )

    let registryFSCache = try await createAndInitializeRegistryFSCache(
        dependencies: dependencies.registry!,
        update: update,
        config: config,
        generatorPaths: generatorPaths
    )

    for source in sources {
        switch source {
        case let .cocoapodsCdn(urlStr):
            let cacheDir = cocoapodsCdnCacheDirectory.appending(component: reponame(for: urlStr))
            guard let url = URL(string: urlStr) else { fatalError() }
            cocoapodsRepoCaches[urlStr] = try await CocoapodsRepoCache.createAndInitializeCdnCache(
                url: url,
                cacheDir: cacheDir,
                repoUpdate: update
            )
        case let .cocoapodsGit(urlStr):
            let cacheDir = cocoapodsGitCacheDirectory.appending(component: reponame(for: urlStr))
            guard let url = URL(string: urlStr) else { fatalError() }
            cocoapodsRepoCaches[urlStr] = try await CocoapodsRepoCache.createAndInitializeGitCache(
                url: url,
                cacheDir: cacheDir,
                repoUpdate: update
            )
        case let .registryApi(urlStr):
            let cacheDir = registryApiCacheDirectory.appending(component: reponame(for: urlStr))
            guard let url = URL(string: urlStr) else { fatalError() }
            registryRepoCaches[urlStr] = try await RegistryRepoCache.createAndInitializeApiCache(
                url: url,
                cacheDir: cacheDir,
                repoUpdate: update
            )
        case .cocoapodsFS, .registryGit, .registryFS, .registryPublished:
            break
        }
    }

    let registryPublishedCache = try initializeRegistryPublishedCache(
        projectRootPath: projectRootPath
    )

    let packageDecisions = constructSpecifiers(
        for: dependencies,
        registryPublishedCache: registryPublishedCache
    )

    return DependenciesContext(
        defaultSources: defaultSources,
        rootDependencies: dependencies,
        cocoapodsLockfile: cocoapodsLockfile,
        registryLockfile: registryLockfile,
        packageDecisions: packageDecisions,
        cocoapodsRepoCaches: cocoapodsRepoCaches,
        cocoapodsFSCache: cocoapodsFSCache,
        registryRepoCaches: registryRepoCaches,
        registryFSCache: registryFSCache,
        registryPublishedCache: registryPublishedCache
    )
}

func constructSpecifiers(
    for dependencies: ProjectDescription.Dependencies,
    registryPublishedCache: RegistryPublishedCache
) -> [String: DependencySourceSpecifier] {
    var result: [String: DependencySourceSpecifier] = [:]

    // TODO: Throw error when duplicates

    for dep in dependencies.cocoapods?.dependencies ?? [] {
        switch dep {
        case let .cdn(name, _, url):
            if let url {
                result[name] = .cocoapodsCdn(url: url)
            } else {
                result[name] = .anyCocoapodsCdn
            }
        case let .gitRepo(name, _, url):
            if let url {
                result[name] = .cocoapodsGit(url: url)
            } else {
                result[name] = .anyCocoapodsGit
            }
        case let .git(name, _, _), let .path(name, _):
            result[name] = .cocoapodsFS
        }
    }

    for dep in dependencies.registry?.dependencies ?? [] {
        switch dep {
        case let .remote(name, _, registry, _):
            switch registry {
            case nil:
                result[name] = .anyRegistry
            case let .remote(url):
                result[name] = .registryApi(url: url)
            case let .git(url):
                result[name] = .registryGit(url: url)
            }
        case let .local(path, _):
            result[path.basenameWithoutExt] = .registryFS
        }
    }

    for package in registryPublishedCache.allPublishedPackages() {
        result[package] = .registryPublished
    }

    return result
}

extension DependenciesContext: PubGrubDependencyProvider {
    private struct AvailableVersionsSet {
        var release: [Version] = []
        var preRelease: [Version] = []

        var last: Version? {
            return release.last ?? preRelease.last
        }

        func contains(_ version: Version) -> Bool {
            return release.contains(version) || preRelease.contains(version)
        }
    }

    func choosePackageVersion(
        potentialPackages: [(Package, VersionSet<Version>)]
    ) async throws -> (Package, Version?) {
        assert(potentialPackages.count > 0)

        let (pkg, range) = potentialPackages[0]

        let versions = try await availableVersions(for: pkg)
            .filter { v in range.contains(v) }

        var set = AvailableVersionsSet()
        for v in versions {
            if v.isPreRelease {
                set.preRelease.append(v)
            } else {
                set.release.append(v)
            }
        }
        set.preRelease.sort()
        set.release.sort()

        if let lockfileVersion = registryLockfile?.version(for: pkg),
            set.contains(lockfileVersion)
            {
            return (pkg, lockfileVersion)
        }
        if let lockfileVersion = cocoapodsLockfile?.version(for: pkg),
            set.contains(lockfileVersion)
            {
            return (pkg, lockfileVersion)
        }

        return (pkg, set.last)
    }

    func getDependencies(
        package: String,
        version: Version
    ) async throws -> PubGrub.Dependencies<Package, Version> {
        if package == "root" {
            return try rootDependencies()
        }

        let specAndVersion = SpecAndVersion(
            name: package,
            version: version
        )
        guard let source = packageVersionDecisions[specAndVersion] else {
            fatalError()
        }

        switch source {
        case let .cocoapodsCdn(url), let .cocoapodsGit(url):
            let cocoapodsDeps = try await cocoapodsRepoCaches[url]!.dependencies(
                for: package, version: version
            )
            let constraints = cocoapodsDeps.mapValues { $0.toVersionSet() }
            return .known(.init(constraints: constraints))
        case .cocoapodsFS:
            let cocoapodsDeps = try cocoapodsFSCache.dependencies(
                for: package, version: version
            )
            let constraints = cocoapodsDeps.mapValues { $0.toVersionSet() }
            return .known(.init(constraints: constraints))
        case .registryGit:
            return .unknown
        case let .registryApi(url):
            let deps = try await registryRepoCaches[url]!.dependencies(
                for: package, version: version
            )
            let constraints = deps.mapValues { $0.toVersionSet() }
            return .known(.init(constraints: constraints))
        case .registryFS:
            let deps = try registryFSCache.dependencies(
                for: package, version: version
            )
            let constraints = deps.mapValues { $0.toVersionSet() }
            return .known(.init(constraints: constraints))
        case .registryPublished:
            let deps = try registryPublishedCache.dependencies(
                for: package, version: version
            )
            let constraints = deps.mapValues { $0.toVersionSet() }
            return .known(.init(constraints: constraints))
        }
    }

    func rootDependencies() throws -> PubGrub.Dependencies<Package, Version> {
        var constraints: OrderedDictionary<Package, VersionSet<Version>> = [:]

        for dep in projectDependencies.cocoapods?.dependencies ?? [] {
            switch dep {
            case let .cdn(name, requirement, _), let .gitRepo(name, requirement, _):
                switch requirement {
                case let .exact(version):
                    guard let version = PackageVersion.parse(from: version) else {
                        throw CocoapodsVersionError.invalidVersion(
                            version, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    constraints[name] = .exact(version: version)
                case let .atLeast(version):
                    guard let minVersion = PackageVersion.parse(from: version) else {
                        throw CocoapodsVersionError.invalidVersion(
                            version, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    if minVersion.isPreRelease {
                        constraints[name] = .init(
                            release: .higherThan(version: minVersion.asReleaseVersion()),
                            preRelease: .exact(version: minVersion)
                        )
                    } else {
                        constraints[name] = .init(
                            release: .higherThan(version: minVersion),
                            preRelease: .none()
                        )
                    }
                case let .upToNextMinor(version):
                    guard let version = PackageVersion.parse(from: version) else {
                        throw CocoapodsVersionError.invalidVersion(
                            version, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    let minVersion = version.asReleaseVersion()
                    let maxVersion = minVersion.bumpMinor()
                    constraints[name] = .init(
                        release: .between(minVersion, maxVersion),
                        preRelease: version.isPreRelease ? .exact(version: version) : .none()
                    )
                case let .upToNextMajor(version):
                    guard let version = CocoapodsVersion.parse(from: version) else {
                        throw CocoapodsVersionError.invalidVersion(
                            version, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    let minVersion = version.asReleaseVersion()
                    let maxVersion = minVersion.bumpMajor()
                    constraints[name] = .init(
                        release: .between(minVersion, maxVersion),
                        preRelease: version.isPreRelease ? .exact(version: version) : .none()
                    )
                }
            case let .git(name, _, _):
                guard let version = cocoapodsFSCache.version(of: name) else {
                    fatalError("")
                }
                constraints[name] = .exact(version: version)
            case let .path(name, _):
                guard let version = cocoapodsFSCache.version(of: name) else {
                    fatalError("")
                }
                constraints[name] = .exact(version: version)
            }
        }

        for dep in projectDependencies.registry?.dependencies ?? [] {
            switch dep {
            case let .remote(name, requirement, _, _):
                switch requirement {
                case let .exact(versionStr):
                    guard let version = PackageVersion.parse(from: versionStr) else {
                        throw CocoapodsVersionError.invalidVersion(
                            versionStr, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    constraints[name] = .exact(version: version)
                case let .atLeast(versionStr):
                    guard let minVersion = PackageVersion.parse(from: versionStr) else {
                        throw CocoapodsVersionError.invalidVersion(
                            versionStr, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    if minVersion.isPreRelease {
                        constraints[name] = .init(
                            release: .higherThan(version: minVersion.asReleaseVersion()),
                            preRelease: .exact(version: minVersion)
                        )
                    } else {
                        constraints[name] = .init(
                            release: .higherThan(version: minVersion),
                            preRelease: .none()
                        )
                    }
                case let .upToNextMinor(versionStr):
                    guard let version = PackageVersion.parse(from: versionStr) else {
                        throw CocoapodsVersionError.invalidVersion(
                            versionStr, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    let minVersion = version.asReleaseVersion()
                    let maxVersion = minVersion.bumpMinor()
                    constraints[name] = .init(
                        release: .between(minVersion, maxVersion),
                        preRelease: version.isPreRelease ? .exact(version: version) : .none()
                    )
                case let .upToNextMajor(versionStr):
                    guard let version = CocoapodsVersion.parse(from: versionStr) else {
                        throw CocoapodsVersionError.invalidVersion(
                            versionStr, specName: name, context: "while loading Dependencies.swift"
                        )
                    }
                    let minVersion = version.asReleaseVersion()
                    let maxVersion = minVersion.bumpMajor()
                    constraints[name] = .init(
                        release: .between(minVersion, maxVersion),
                        preRelease: version.isPreRelease ? .exact(version: version) : .none()
                    )
                }
            case let .local(path, _):
                guard let (name, version) = try registryFSCache.nameAndVersion(at: path) else {
                    fatalError("")
                }
                constraints[name] = .exact(version: version)
            }
        }

        return .known(.init(constraints: constraints))
    }

    func availableVersions(for pkg: String) async throws -> [Version] {
        if pkg == "root" {
            return [PackageVersion(1, 0, 0)]
        }

        if let cached = availableVersionsCache[pkg] {
            return cached
        }

        var sourcesToLookup: [DependencySource] = []

        switch packageDecisions[pkg] {
        case nil:
            sourcesToLookup = defaultSources

        case .anyCocoapodsCdn:
            for source in defaultSources {
                if case .cocoapodsCdn = source {
                    sourcesToLookup.append(source)
                }
            }

        case .anyCocoapodsGit:
            for source in defaultSources {
                if case .cocoapodsGit = source {
                    sourcesToLookup.append(source)
                }
            }

        case let .cocoapodsCdn(url):
            sourcesToLookup.append(.cocoapodsCdn(url: url))

        case let .cocoapodsGit(url):
            sourcesToLookup.append(.cocoapodsGit(url: url))

        case .cocoapodsFS:
            sourcesToLookup.append(.cocoapodsFS)
        case .anyRegistry:
            for source in defaultSources {
                switch source {
                case .registryApi, .registryGit:
                    sourcesToLookup.append(source)
                default: break
                }
            }
        case let .registryApi(url):
            sourcesToLookup.append(.registryApi(url: url))
        case let .registryGit(url):
            sourcesToLookup.append(.registryGit(url: url))
        case .registryFS:
            sourcesToLookup.append(.registryFS)
        case .registryPublished:
            sourcesToLookup.append(.registryPublished)
        }

        var versions: Set<Version> = []

        let components = pkg.components(separatedBy: "/")
        let isSubspec = components.count > 1
        let specName = components[0]

        for source in sourcesToLookup {
            var sourceVersions: [Version] = []

            switch source {
            case let .cocoapodsCdn(url), let .cocoapodsGit(url):
                sourceVersions = try await cocoapodsRepoCaches[url]?.availableVersions(for: specName) ?? []
            case .cocoapodsFS:
                sourceVersions = cocoapodsFSCache.availableVersions(of: specName)
            case .registryGit:
                sourceVersions = []
            case let .registryApi(url):
                if !isSubspec {
                    sourceVersions = try await registryRepoCaches[url]?.availableVersions(for: pkg) ?? []
                }
            case .registryFS:
                sourceVersions = registryFSCache.availableVersions(of: pkg)
            case .registryPublished:
                sourceVersions = registryPublishedCache.availableVersions(of: pkg)
            }

            versions.formUnion(sourceVersions)
            for version in sourceVersions {
                let specAndVersion = SpecAndVersion(name: pkg, version: version)
                if packageVersionDecisions[specAndVersion] == nil {
                    packageVersionDecisions[specAndVersion] = source
                }
            }
        }

        let result = versions.sorted()
        availableVersionsCache[pkg] = result

        return result
    }
}
