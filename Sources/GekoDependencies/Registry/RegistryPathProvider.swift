import Foundation
import ProjectDescription
import GekoSupport

public final class RegistryPathProvider {
    private let rootDependenciesDirectory: AbsolutePath

    public let lockfilePath: AbsolutePath

    public let dependenciesDir: AbsolutePath

    public let userRepoCacheDir: AbsolutePath
    public let userCacheDir: AbsolutePath

    public let cacheDir: AbsolutePath
    public let cacheContentsDir: AbsolutePath
    public let cacheGitReposDir: AbsolutePath

    public init(dependenciesDirectory: AbsolutePath) throws {
        rootDependenciesDirectory = dependenciesDirectory

        lockfilePath = dependenciesDirectory.appending(component: Constants.DependenciesDirectory.registryLockfileName)

        dependenciesDir = dependenciesDirectory.appending(component: "Registry")

        userRepoCacheDir = try resolveUserRepoCacheDir()
        userCacheDir = try resolveUserCacheDir()

        cacheDir = userCacheDir.appending(components: "Geko", "Registry")
        cacheContentsDir = cacheDir.appending(component: "Packages")
        cacheGitReposDir = cacheDir.appending(component: "Repos")
    }

    func packageContentsVersionsCacheDir(for name: String) -> AbsolutePath {
        return cacheContentsDir.appending(component: name)
    }

    func packageContentsCacheDir(for name: String, version: PackageVersion, checksum: String) -> AbsolutePath {
        let result = packageContentsVersionsCacheDir(for: name)
            .appending(component: "\(version)-\(checksum)")
        return result
    }

    func packageInstallationDir(for name: String) -> AbsolutePath {
        return dependenciesDir.appending(component: name)
    }
}

private func resolveUserRepoCacheDir() throws -> AbsolutePath {
    if let dir = ProcessInfo.processInfo
        .environment[Constants.EnvironmentVariables.cocoapodsRepoCacheDirectory]
    {
        let dirPath = try! AbsolutePath(validatingAbsolutePath: dir)
        return dirPath
    }

    let homeDir = FileManager.default.homeDirectoryForCurrentUser
    let homeDirPath = try! AbsolutePath(validatingAbsolutePath: homeDir.path)
    return homeDirPath
        .appending(components: [".geko", "CocoapodsRepoCache"])
}

private func resolveUserCacheDir() throws -> AbsolutePath {
    if let dir = ProcessInfo.processInfo
        .environment[Constants.EnvironmentVariables.cocoapodsCacheDirectory]
    {
        let dirPath = try AbsolutePath(validatingAbsolutePath: dir)
        return dirPath
    }

    let dirUrl = try FileManager.default.url(
        for: .cachesDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    )
    let dirPath = try AbsolutePath(validatingAbsolutePath: dirUrl.path())
    return dirPath
}
