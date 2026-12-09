import Crypto
import Foundation
import GekoCore
import GekoCocoapods
import GekoGraph
import GekoSupport
import ProjectDescription

func installCocoapodsDependencies(
    _ dependencies: consuming CocoapodsDependencyGraph,
    defaultForceLinking: CocoapodsDependencies.Linking?,
    forceLinking: [String: CocoapodsDependencies.Linking],
    pathProvider: CocoapodsPathProviding,
    fsCache: CocoapodsFSCache,
    fileHandler: FileHandling = FileHandler.shared
) async throws -> GekoCore.DependenciesGraph {
    let targetGenerator = CocoapodsTargetGenerator(pathProvider: pathProvider)
    let downloader = CocoapodsDependencyDownloader(
        pathProvider: pathProvider
    )

    let bundlesDir = pathProvider.frameworkBundlesDir
    let targetSupportDir = pathProvider.targetSupportDir
    try fileHandler.delete(targetSupportDir)
    try fileHandler.createFolder(targetSupportDir)
    try fileHandler.delete(bundlesDir)
    try fileHandler.createFolder(bundlesDir)

    let maxTaskCount = ProcessInfo.processInfo.processorCount

    dependencies.specs.sort { $0.spec.name < $1.spec.name }

    let graph = try await withThrowingTaskGroup(
        of: GekoCore.DependenciesGraph.self,
        returning: GekoCore.DependenciesGraph.self
    ) { [dependencies] group in
            var result = GekoCore.DependenciesGraph.none
            var idx = 0

            func addTask(_ spec: CocoapodsSpec, _ subspecs: Set<String>) {
                group.addTask { [spec] in
                    try await install(
                        dependency: spec,
                        subspecs: subspecs,
                        defaultForceLinking: defaultForceLinking,
                        forceLinking: forceLinking,
                        fsCache: fsCache,
                        targetGenerator: targetGenerator,
                        pathProvider: pathProvider,
                        downloader: downloader
                    )
                }
                idx += 1
            }

            while idx < min(maxTaskCount, dependencies.specs.count) {
                addTask(dependencies.specs[idx].spec, dependencies.specs[idx].subspecs)
            }

            for try await res in group {
                result = try result.deepMerging(with: res)
                if idx < dependencies.specs.count {
                    addTask(dependencies.specs[idx].spec, dependencies.specs[idx].subspecs)
                }
            }

            return result
        }

    return flatten(dependencies: graph, fsCache: fsCache)
}

private func install(
    dependency: CocoapodsSpec,
    subspecs: Set<String>,
    defaultForceLinking: CocoapodsDependencies.Linking?,
    forceLinking: [String: CocoapodsDependencies.Linking],
    fsCache: CocoapodsFSCache,
    targetGenerator: CocoapodsTargetGenerator,
    pathProvider: CocoapodsPathProviding,
    downloader: CocoapodsDependencyDownloader
) async throws -> DependenciesGraph {
    let fullPath: AbsolutePath
    if fsCache.isLocal(dependency.name), !fsCache.belongsToCurrentPath(name: dependency.name) {
        fullPath = fsCache.contentDir(for: dependency.name)
    } else {
        fullPath = pathProvider.dependencyDir(name: dependency.name)
    }

    let specInfoProvider = CocoapodsSpecInfoProvider(spec: dependency, subspecs: subspecs)

    if fsCache.isGit(dependency.name) {
        // try await gitInteractor.install(dependency.name, destination: fullPath)
        // try await installGitDependency(
        //     spec: dependency,
        //     destination: fullPath,
        //     fileHandler: FileHandler.shared,
        //     pathProvider: pathProvider,
        //     fsCache: fsCache
        // )
    } else if fsCache.isLocal(dependency.name) {
        logger.info("Using local dependency \(dependency.name) \(dependency.version)", metadata: .subsection)
        // If dependency is in current project, do not create project for it
        if fsCache.belongsToCurrentPath(name: dependency.name) {
            return .init(
                externalDependencies: [dependency.name: [.local(name: dependency.name)]],
                externalProjects: [:],
                externalFrameworkDependencies: [:],
                tree: [:]
            )
        }
    } else {
        try await downloader.download(spec: specInfoProvider, destination: fullPath)
    }

    return try targetGenerator.generateGraph(
        from: dependency,
        for: fullPath,
        subspecs: subspecs,
        defaultForceLinking: defaultForceLinking,
        forceLinking: forceLinking
    )
}

extension CocoapodsSource {
    func sha1() -> String {
        switch self {
        case let .cdn(url), let .gitRepo(url):
            return Insecure.SHA1.hash(data: url.data(using: .utf8) ?? Data())
                .compactMap { String(format: "%02x", $0) }.joined()
        case let .git(url, ref):
            return Insecure.SHA1.hash(data: (url + ref).data(using: .utf8) ?? Data())
                .compactMap { String(format: "%02x", $0) }.joined()
        case let .path(path):
            return Insecure.SHA1.hash(data: path.data(using: .utf8) ?? Data())
                .compactMap { String(format: "%02x", $0) }.joined()
        }
    }
}

// private func installGitDependency(
//     spec: CocoapodsSpec,
//     destination: AbsolutePath,
//     fileHandler: FileHandling,
//     pathProvider: CocoapodsPathProviding,
//     fsCache: CocoapodsFSCache
// ) async throws {
//     // TODO: Check spec name
//
//     let rawPodspecPath = try fsCache.specPath(for: spec.name)
//     let (_, origin) = try fsCache.specAndSource(for: spec.name)
//     let podspecPath: AbsolutePath = (try? fileHandler.resolveSymlinks(rawPodspecPath)) ?? rawPodspecPath
//     let hash = origin.sha1()
//
//     let tmpDir = try TemporaryDirectory(prefix: spec.name, removeTreeOnDeinit: true)
//     let tmpDirPath = tmpDir.path
//
//     // copying spec contents to cache
//     let specContentDir = pathProvider.cacheGitSpecContentDir(name: spec.name, hash: hash)
//     let copyTmpDir = try TemporaryDirectory(prefix: spec.name, removeTreeOnDeinit: true)
//     try copyFiles(for: spec, from: podspecPath.removingLastComponent(), to: copyTmpDir.path)
//     try fileHandler.createFolder(specContentDir)
//     try fileHandler.replace(specContentDir, with: copyTmpDir.path)
//
//     // copying spec json to cache
//     let specJsonDir = pathProvider.cacheGitSpecJsonDir(name: spec.name)
//     let specJsonPath = pathProvider.cacheGitSpecJsonPath(name: spec.name, hash: hash)
//     try fileHandler.createFolder(specJsonDir)
//     try fileHandler.write(jsonPodspec, path: specJsonPath, atomically: true)
// }

private func copyFiles(
    for spec: CocoapodsSpec,
    from: AbsolutePath,
    to: AbsolutePath,
    fileHandler: FileHandling = FileHandler.shared
) throws {
    let files = allFiles(for: spec, path: from)
    try fileHandler.createFolder(to)

    for file in files {
        let sourcePath = from.appending(file)
        let destPath = to.appending(file)
        let fileDestFolder = destPath.removingLastComponent()
        try fileHandler.createFolder(fileDestFolder)
        if !fileHandler.exists(destPath) {
            try fileHandler.copy(from: sourcePath, to: destPath)
        }
    }
}

private func allFiles(
    for spec: CocoapodsSpec,
    path: AbsolutePath,
    fileHandler: FileHandling = FileHandler.shared
) -> Set<RelativePath> {
    let infoProvider = CocoapodsSpecInfoProvider(spec: spec, subspecs: .init())
    let fileGlobs = infoProvider.allFileGlobs()

    var files: Set<RelativePath> = .init()
    for glob in fileGlobs {
        for file in fileHandler.glob(path, glob: glob) {
            let relativePath = file.relative(to: path)
            files.insert(relativePath)
        }
    }

    return files
}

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
