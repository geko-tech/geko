import Collections
import Crypto
import Foundation
import ProjectDescription
import GekoCocoapods
import GekoRegistry
import GekoSupport

private let configFile = "config.json"

enum RegistryRepoCacheError: Error, FatalError {
    case packageSpecNotFound(registry: String, name: String, version: String, path: String)

    var description: String {
        switch self {
        case let .packageSpecNotFound(registry, name, version, path):
            return "Package '\(name)' of version '\(version)' is available in index of registry '\(registry)', but spec cannot be found at \(path)"
        }
    }

    var type: ErrorType {
        return .abort
    }
}

struct RegistryConfig: Codable {
    let version: Int
    let webApiUrl: String?
    let authRequired: Bool?

    enum CodingKeys: String, CodingKey {
        case version = "version"
        case webApiUrl = "web_api_url"
        case authRequired = "auth_required"
    }
}

struct RegistryShard: Codable {
    struct VersionRecordDependency: Codable {
        let name: String
        let req: CocoapodsVersionRange
    }

    struct VersionRecord: Codable {
        let vers: PackageVersion
        let versVerbatim: String
        let deps: [VersionRecordDependency]

        enum CodingKeys: String, CodingKey {
            case vers
            case deps
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let verbatimVersion = try c.decode(String.self, forKey: .vers)
            guard let parsedVersion = PackageVersion.parse(from: verbatimVersion) else {
                throw DecodingError.dataCorruptedError(forKey: .vers, in: c, debugDescription: "invalid version")
            }

            self.vers = parsedVersion
            self.versVerbatim = verbatimVersion
            self.deps = try c.decode([VersionRecordDependency].self, forKey: .deps)
        }
    }

    let name: String
    let versions: [VersionRecord]
}

class RegistryRepoCache {
    let url: URL
    let cacheDir: AbsolutePath
    let update: Bool
    let sparse: Bool

    let webApiUrl: URL?
    let authRequired: Bool

    var cachedShards: [String: RegistryShard?]

    private let fileHandler: FileHandling
    private let downloader: CocoapodsCdnDownloading

    init(
        url: URL,
        cacheDir: AbsolutePath,
        update: Bool,
        sparse: Bool,
        webApiUrl: URL?,
        authRequired: Bool,
        fileHandler: FileHandling = FileHandler.shared,
        downloader: CocoapodsCdnDownloading = CocoapodsCdnDownloader()
    ) {
        self.url = url
        self.cacheDir = cacheDir
        self.update = update
        self.sparse = sparse

        self.webApiUrl = webApiUrl
        self.authRequired = authRequired

        self.cachedShards = [:]

        self.fileHandler = fileHandler
        self.downloader = downloader
    }
}

extension RegistryRepoCache {
    static func createAndInitializeApiCache(
        url: URL,
        cacheDir: AbsolutePath,
        repoUpdate: Bool,
        fileHandler: FileHandling = FileHandler.shared,
        downloader: CocoapodsCdnDownloading = CocoapodsCdnDownloader()
    ) async throws -> RegistryRepoCache {
        try fileHandler.createFolder(cacheDir)

        let configFileUrl = url.appending(path: configFile)
        let localConfigFilePath = cacheDir.appending(component: configFile)

        try await downloader.downloadFromCdn(
            configFileUrl,
            destination: localConfigFilePath,
            force: repoUpdate
        )

        let data = try fileHandler.readFile(localConfigFilePath)
        let config: RegistryConfig = try parseJson(data, context: .url(url: configFileUrl.absoluteString))

        let webApiUrl = config.webApiUrl.flatMap { URL(string: $0) }

        return RegistryRepoCache(
            url: url,
            cacheDir: cacheDir,
            update: repoUpdate,
            sparse: true,
            webApiUrl: webApiUrl,
            authRequired: config.authRequired ?? false,
            fileHandler: fileHandler,
            downloader: downloader
        )
    }
}

extension RegistryRepoCache {
    func availableVersions(for name: String) async throws -> [PackageVersion] {
        guard let shard = try await shard(for: name) else { return [] }

        return shard.versions.map { $0.vers }
    }

    func dependencies(for name: String, version: CocoapodsVersion) async throws -> OrderedDictionary<String, CocoapodsVersionRange> {
        // TODO:
        guard let shard = try await shard(for: name) else { fatalError() }

        guard let version = shard.versions.first(where: { $0.vers == version }) else {
            // TODO:
            fatalError()
        }

        return try version.deps.reduce(into: [:]) { acc, dep in
            acc[dep.name] = dep.req
        }
    }

    func specWithHash(for name: String, version: PackageVersion) async throws -> (RegistryPackage, String) {
        // TODO:
        guard let shard = try await shard(for: name) else { fatalError() }

        // TODO:
        guard let verbatimVersion = shard.versions.first(where: { $0.vers == version})?.versVerbatim else {
            fatalError()
        }

        let packageRelativePath = try RelativePath(validatingRelativePath: "specs/\(name)/\(verbatimVersion)")

        let specUrl = url.appending(path: packageRelativePath.pathString)
        let localSpecPath = cacheDir.appending(packageRelativePath)

        if sparse {
            do {
                try await self.downloader.downloadFromCdn(
                    specUrl,
                    destination: localSpecPath,
                    force: self.update
                )
            } catch FileClientError.forbiddenError, FileClientError.notFoundError {
                throw RegistryRepoCacheError.packageSpecNotFound(
                    registry: url.absoluteString, name: name, version: verbatimVersion, path: specUrl.absoluteString
                )
            }
        }

        if !fileHandler.exists(localSpecPath) {
            throw RegistryRepoCacheError.packageSpecNotFound(
                registry: url.absoluteString, name: name, version: verbatimVersion, path: specUrl.absoluteString
            )
        }

        let data = try self.fileHandler.readFile(localSpecPath)
        let package: RegistryPackage = try parseJson(data, context: .file(path: localSpecPath))
        let hash = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()

        return (package, hash)
    }

    func shard(for name: String) async throws -> RegistryShard? {
        if let cached = cachedShards[name] {
            return cached
        }

        let prefix: String
        switch name.count {
        case 0:
            fatalError()
        case 1:
            prefix = "1"
        case 2:
            prefix = "2"
        case 3:
            prefix = "3/\(name.prefix(1).lowercased())"
        default:
            prefix = "\(name.prefix(2).lowercased())/\(name.prefix(4).suffix(2).lowercased())"
        }

        let shardRelativePath = try RelativePath(validatingRelativePath: "\(prefix)/\(name)")

        let shardUrl = url.appending(path: shardRelativePath.pathString)
        let shardLocalPath = cacheDir.appending(shardRelativePath)

        if sparse {
            do {
                try await self.downloader.downloadFromCdn(
                    shardUrl,
                    destination: shardLocalPath,
                    force: self.update
                )
            } catch FileClientError.forbiddenError, FileClientError.notFoundError {
                self.cachedShards[name] = nil
                return nil
            }
        }

        if !fileHandler.exists(shardLocalPath) {
            self.cachedShards[name] = nil
            return nil
        }

        let data = try self.fileHandler.readFile(shardLocalPath)
        let shard: RegistryShard = try parseJson(data, context: .url(url: shardUrl.absoluteString))

        self.cachedShards[name] = shard

        return shard
    }
}
