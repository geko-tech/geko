import Collections
import Crypto
import Foundation
import ProjectDescription
import GekoCocoapods
import GekoCore
import GekoLoader
import GekoSupport

fileprivate struct SpecEntry {
    fileprivate enum Origin {
        case git(url: String, ref: CocoapodsDependencies.GitRef)
        case local(path: AbsolutePath)

        func sha1() -> String {
            switch self {
            case let .git(url, ref):
                return Insecure.SHA1.hash(data: (url + ref.asString).data(using: .utf8) ?? Data())
                    .compactMap { String(format: "%02x", $0) }.joined()
            case let .local(path):
                return Insecure.SHA1.hash(data: path.pathString.data(using: .utf8) ?? Data())
                    .compactMap { String(format: "%02x", $0) }.joined()
            }
        }
    }

    let name: String
    let specPath: AbsolutePath
    let specDir: AbsolutePath
    let origin: Origin
    let originHash: String
}

fileprivate struct SpecContent {
    let version: PackageVersion
    let contentsDir: AbsolutePath
    let spec: CocoapodsSpec
}

struct CocoapodsFSCache {
    private let specs: [String: SpecEntry]
    private let specsContents: [String: SpecContent]
    private let projectRootPath: AbsolutePath

    fileprivate init(
        specs: [String: SpecEntry],
        specsContents: [String: SpecContent],
        projectRootPath: AbsolutePath
    ) {
        self.specs = specs
        self.specsContents = specsContents
        self.projectRootPath = projectRootPath
    }

    func version(of dep: String) -> PackageVersion? {
        return specsContents[dep]?.version
    }
}

// MARK: - Cache initialization

func createAndInitializeCocoapodsFSCache(
    projectRootPath: AbsolutePath,
    localPodspecs: [(name: String, path: AbsolutePath)],
    remoteGitPodspecs: [(name: String, url: String, ref: CocoapodsDependencies.GitRef)],
    update: Bool,
    config: Config,
    generatorPaths: GeneratorPaths,
    cocoapodsPathProvider: CocoapodsPathProviding,
    gitHandler: GitHandling = GitHandler(),
    fileHandler: FileHandling = FileHandler.shared,
    cocoapodsLocationProvider: CocoapodsLocationProviding = CocoapodsLocationProvider(),
    cocoapodsPodspecLoader: CocoapodsPodspecLoading = CocoapodsPodspecLoader(),
    cocoapodsPodspecConverter: CocoapodsPodspecConverting = CocoapodsPodspecConverter()
) async throws -> CocoapodsFSCache {
    var result: [String: SpecEntry] = [:]
    var resultContents: [String: SpecContent] = [:]

    typealias Ref = CocoapodsDependencies.GitRef
    struct RepoRef: Hashable {
        let source: String
        let ref: Ref
    }

    var clusters: [RepoRef: (path: AbsolutePath, names: [String])] = [:]
    for (name, url, ref) in remoteGitPodspecs {
        // path is temporary and is filled below
        let cluster = RepoRef(source: url, ref: ref)
        clusters[cluster, default: ("", [])].names.append(name)
    }

    for repoRef in clusters.keys {
        let path = try downloadRepo(
            url: repoRef.source,
            gitRef: repoRef.ref,
            destination: cocoapodsPathProvider.cacheGitReposDir,
            update: update,
            gitHandler: gitHandler,
            fileHandler: fileHandler
        )

        clusters[repoRef]!.path = path

        for name in clusters[repoRef]!.names {
            let specDir = try generatorPaths.resolve(path: path)
            let specPath = try fileHandler.glob([specDir.appending(component: "\(name).podspec*")], excluding: []).map {
                (try? fileHandler.resolveSymlinks($0)) ?? $0
            }.first!

            // TODO: Check for podspec existance

            let origin = SpecEntry.Origin.git(url: repoRef.source, ref: repoRef.ref)

            result[name] = .init(
                name: name,
                specPath: specPath,
                specDir: specDir,
                origin: origin,
                originHash: origin.sha1()
            )
        }

    }

    for (name, path) in localPodspecs {
        let specDir = try generatorPaths.resolve(path: path)
        let specPath = try fileHandler.glob([specDir.appending(component: "\(name).podspec*")], excluding: []).map {
            (try? fileHandler.resolveSymlinks($0)) ?? $0
        }.first!

        let origin = SpecEntry.Origin.local(path: path)

        result[name] = SpecEntry(
            name: name,
            specPath: specPath,
            specDir: specDir,
            origin: origin,
            originHash: origin.sha1()
        )
    }

    let specPaths: [(name: String, path: AbsolutePath)] = result.values.map { ($0.name, $0.specPath) }

    let cocoapodsCommand = try cocoapodsLocationProvider.shellCommand(config: config)
    let rawTuples = try cocoapodsPodspecConverter.convert(
        paths: specPaths.map { $0.path.pathString },
        shellCommand: cocoapodsCommand
    )

    for i in 0 ..< rawTuples.count {
        let (podspecPath, data) = rawTuples[i]
        let podspecAbsolutePath = try AbsolutePath(validatingAbsolutePath: podspecPath)
        var spec: CocoapodsSpec = try parseJson(data, context: .podspec(path: podspecAbsolutePath))
        spec.checksum = Insecure.SHA1.hash(data: data)
            .compactMap { String(format: "%02x", $0) }.joined()

        let name = specPaths[i].name

        guard spec.name == name else {
            // TODO: localize code for error
            throw CocoapodsGitDownloaderError.specNameDiffers(fileName: podspecAbsolutePath.basename, specName: spec.name)
        }

        guard let version = PackageVersion.parse(from: spec.version) else {
            // TODO: throw error
            fatalError()
        }

        let entry = result[name]!
        let contentsDir: AbsolutePath

        switch entry.origin {
        case .git:
            contentsDir = try cacheGitPodspec(
                podspecPath: podspecAbsolutePath,
                spec: spec,
                specJson: data,
                originHash: result[name]!.originHash,
                pathProvider: cocoapodsPathProvider
            )
        case .local:
            contentsDir = entry.specDir
        }

        resultContents[name] = SpecContent(
            version: version,
            contentsDir: contentsDir,
            spec: spec
        )
    }

    return CocoapodsFSCache(
        specs: result,
        specsContents: resultContents,
        projectRootPath: projectRootPath
    )
}

private func cacheGitPodspec(
    podspecPath: AbsolutePath,
    spec: CocoapodsSpec,
    specJson: Data,
    originHash: String,
    pathProvider: CocoapodsPathProviding,
    fileHandler: FileHandling = FileHandler.shared
) throws -> AbsolutePath {
    let rawPodspecPath = podspecPath
    let podspecPath: AbsolutePath = (try? fileHandler.resolveSymlinks(rawPodspecPath)) ?? rawPodspecPath

    // copying spec contents to cache
    let specContentDir = pathProvider.cacheGitSpecContentDir(name: spec.name, hash: originHash)
    let copyTmpDir = try TemporaryDirectory(prefix: spec.name, removeTreeOnDeinit: true)
    try copyFiles(for: spec, from: podspecPath.removingLastComponent(), to: copyTmpDir.path)
    try fileHandler.createFolder(specContentDir)
    try fileHandler.replace(specContentDir, with: copyTmpDir.path)

    // copying spec json to cache
    let specJsonDir = pathProvider.cacheGitSpecJsonDir(name: spec.name)
    let specJsonPath = pathProvider.cacheGitSpecJsonPath(name: spec.name, hash: originHash)
    try fileHandler.createFolder(specJsonDir)
    try fileHandler.write(String(data: specJson, encoding: .utf8) ?? "", path: specJsonPath, atomically: true)

    return specContentDir
}

private func downloadRepo(
    url: String,
    gitRef: CocoapodsDependencies.GitRef,
    destination: AbsolutePath,
    update: Bool,
    gitHandler: GitHandling = GitHandler(),
    fileHandler: FileHandling = FileHandler.shared
) throws -> AbsolutePath {
    let repoName = reponame(for: url)

    var targetDir = destination.appending(component: repoName)
    switch gitRef {
    case let .branch(branch):
        targetDir = targetDir.appending(component: "branch")
        targetDir = try targetDir.appending(RelativePath(validatingRelativePath: branch))
    case let .tag(tag):
        targetDir = targetDir.appending(component: "tag")
        targetDir = try targetDir.appending(RelativePath(validatingRelativePath: tag))
    case let .commit(commit):
        targetDir = targetDir.appending(component: "commit")
        targetDir = try targetDir.appending(RelativePath(validatingRelativePath: commit))
    }

    if fileHandler.isFolder(targetDir) {
        if update {
            switch gitRef {
            case let .branch(ref), let .tag(ref):
                break
                // gitHandler.
                // TODO: update
            case .commit: break
            }
        }
        // TODO:
        return targetDir
    }

    let tmpDirPath = try fileHandler.temporaryDirectory()

    logger.info("Downloading \(url)")
    try gitHandler.clone(url: url, to: tmpDirPath)
    logger.info("Checkouting \(url) to \(gitRef)")
    try gitHandler.checkout(id: gitRef.asString, in: tmpDirPath)

    // fileHandler.copy
    if fileHandler.exists(targetDir) {
        try fileHandler.delete(targetDir)
    }

    try fileHandler.move(from: tmpDirPath, to : targetDir)

    return targetDir
}

// MARK: - Cache interaction

extension CocoapodsFSCache {
    func isLocal(_ name: String) -> Bool {
        if case .local = specs[name]?.origin {
            return true
        }

        return false
    }

    func isGit(_ name: String) -> Bool {
        if case .local = specs[name]?.origin {
            return true
        }

        return false
    }

    func contains(_ name: String) -> Bool {
        return specs[name] != nil
    }

    func belongsToCurrentPath(name: String) -> Bool {
        return contentDir(for: name).isDescendantOfOrEqual(to: projectRootPath)
    }

    func contentDir(for name: String) -> AbsolutePath {
        return specsContents[name]!.contentsDir
    }

    func availableVersions(of pkg: String) -> [PackageVersion] {
        guard let version = specsContents[pkg]?.version else { return [] }

       return [version]
    }

    func dependencies(for dep: String, version: CocoapodsVersion) throws -> OrderedDictionary<String, CocoapodsVersionRange> {
        let components = dep.components(separatedBy: "/")
        let specName = components[0]

        let spec = try spec(for: specName, version: version)

        let deps = CocoapodsSpecInfoProvider.dependencies(
            for: spec, subspecPath: components.count == 1 ? "" : dep
        )

        return try deps.reduce(into: [:]) { acc, kv in
            acc[kv.key] = try CocoapodsVersionRange.from(kv.value)
        }
    }

    func spec(for dep: String, version: CocoapodsVersion) throws -> CocoapodsSpec {
        return specsContents[dep]!.spec
    }

    func specPath(for dep: String) throws -> AbsolutePath {
        return specs[dep]!.specPath
    }

    func specAndSource(for dep: String, version _: CocoapodsVersion) throws -> (CocoapodsSpec, CocoapodsSource) {
        return try specAndSource(for: dep)
    }

    func specAndSource(for dep: String) throws -> (CocoapodsSpec, CocoapodsSource) {
        let entry = specs[dep]!
        let contents = specsContents[dep]!

        let source: CocoapodsSource

        switch entry.origin {
        case let .git(url, ref):
            source = .git(url: url, ref: ref.asString)
        case .local(path: let path):
            source = .path(path: path.pathString)
        }

        return (contents.spec, source)
    }
}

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
