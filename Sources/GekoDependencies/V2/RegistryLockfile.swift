import Foundation
import GekoRegistry
import PubGrub
import ProjectDescription
import GekoSupport
import Yams

public enum RegistryLockfileError: FatalError {
    case sourcesChanges(new: [String], removed: [String])
    case packageChanges([String])

    private static let firstLine = "Detected Registry.lock changes during deployment mode."
    private static let lastLine = "Consider running 'geko fetch' without --deployment flag."

    public var description: String {
        switch self {
        case let .sourcesChanges(new, removed):
            var msg = "\(Self.firstLine)\nSources were changed\n"
            if new.isEmpty {
                msg += "New sources:\n"
                for source in new {
                    msg += " · \(source)"
                }
            }
            if removed.isEmpty {
                msg += "Removed sources:\n"
                for source in removed {
                    msg += " · \(source)"
                }
            }
            msg += "\n"
            msg += Self.lastLine
            return msg
        case let .packageChanges(errors):
            return "\(Self.firstLine)\n\(errors.joined(separator: "\n"))\n\(Self.lastLine)"
        }
    }

    public var type: ErrorType {
        return .abort
    }
}

public typealias RegistryLockfile = ProjectDescription.RegistryLockfile

// MARK: - Interaction

extension RegistryLockfile {
    func version(for package: String) -> PackageVersion? {
        for key in packagesBySource.keys {
            guard let packageData = packagesBySource[key]!.packages[package] else {
                continue
            }

            return packageData.version
        }

        return nil
    }
}

// MARK: - Serialization

extension RegistryLockfile {
    public static func load(from path: AbsolutePath) throws -> RegistryLockfile? {
        guard FileHandler.shared.exists(path) else {
            return nil
        }

        let data = try FileHandler.shared.readFile(path)

        return try from(data: data, context: .file(path: path))
    }

    public static func from(data: Data, context: ParseYamlContext) throws -> RegistryLockfile? {
        let lockfile: Lockfile = try parseYaml(data, context: context)

        return .init(packagesBySource: lockfile)
    }

    static func from(dependenciesGraph: RegistryDependencyGraph) -> RegistryLockfile {
        var lockfile = RegistryLockfile(packagesBySource: [:])

        for packageInfo in dependenciesGraph.packages {
            let source = packageInfo.source

            let newPackageData = PackageData(
                hash: source.isRemote ? packageInfo.packageHash : nil,
                version: packageInfo.package.version
            )

            lockfile.packagesBySource[source.lockfileUrl, default: makeSource(source)].packages[packageInfo.package.name] = newPackageData
        }

        return lockfile
    }

    func write(to path: AbsolutePath) throws {
        let encoder = YAMLEncoder()
        encoder.options.sortKeys = true
        let content = try encoder.encode(packagesBySource)

        try FileHandler.shared.write(content, path: path, atomically: true)
    }
}

// MARK: - Comparison

extension RegistryLockfile {

    func compare(to new: RegistryLockfile) throws {
        try compareSources(to: new)
        try comparePackages(to: new)
    }

    private func compareSources(to new: RegistryLockfile) throws {
        var newSources: [String] = []
        var removedSources: [String] = []

        for oldSource in self.packagesBySource.keys {
            if new.packagesBySource[oldSource] == nil {
                removedSources.append(oldSource)
            }
        }
        for newSource in new.packagesBySource.keys {
            if self.packagesBySource[newSource] == nil {
                newSources.append(newSource)
            }
        }

        if !newSources.isEmpty || !removedSources.isEmpty {
            throw RegistryLockfileError.sourcesChanges(new: newSources, removed: removedSources)
        }
    }

    private func comparePackages(to new: RegistryLockfile) throws {
        var oldPackages: [String: (source: String, PackageData)] = [:]
        var newPackages: [String: (source: String, PackageData)] = [:]

        for (source, sourceData) in self.packagesBySource {
            for (pod, podData) in sourceData.packages {
                oldPackages[pod] = (source, podData)
            }
        }
        for (source, sourceData) in new.packagesBySource {
            for (pod, podData) in sourceData.packages {
                newPackages[pod] = (source, podData)
            }
        }

        enum PackageChange {
            case source(old: String, new: String)
            case hash(old: String?, new: String?)
            case version(old: PackageVersion, new: PackageVersion)
        }

        var addedPackages: [String] = []
        var removedPackages: [String] = []
        var changedPackages: [String: [PackageChange]] = [:]

        // removed and changed
        for pod in oldPackages.keys {
            guard let (newPackageSource, newPackageData) = newPackages[pod] else {
                removedPackages.append(pod)
                continue
            }
            let (oldPackageSource, oldPackageData) = oldPackages[pod]!

            guard oldPackageData != newPackageData || oldPackageSource != newPackageSource else { continue }

            var changes: [PackageChange] = []

            if oldPackageData.version != newPackageData.version {
                changes.append(.version(old: oldPackageData.version, new: newPackageData.version))
            }
            if oldPackageSource != newPackageSource {
                changes.append(.source(old: oldPackageSource, new: newPackageSource))
            }
            if oldPackageData.hash != newPackageData.hash {
                changes.append(.hash(old: oldPackageData.hash, new: newPackageData.hash))
            }

            changedPackages[pod] = changes
        }

        // new
        for pod in newPackages.keys {
            if oldPackages[pod] == nil {
                addedPackages.append(pod)
            }
        }

        guard !addedPackages.isEmpty || !changedPackages.isEmpty || !removedPackages.isEmpty else {
            return
        }

        var errors: [String] = []

        for addedPackage in addedPackages {
            errors.append(" · \(addedPackage) has been added")
        }
        for removedPackage in removedPackages {
            errors.append(" · \(removedPackage) has been removed")
        }
        for (changedPackage, changes) in changedPackages {
            errors.append(" · \(changedPackage) has been changed:")
            for change in changes {
                switch change {
                case let .hash(old, new):
                    errors.append("     hash changed from '\(old ?? "none")' to '\(new ?? "none")'")
                case let .source(old, new):
                    errors.append("     source changed from '\(old)' to '\(new)'")
                case let .version(old, new):
                    errors.append("     version changed from '\(old)' to '\(new)'")
                }
            }
        }

        throw RegistryLockfileError.packageChanges(errors)
    }
}

private func makeSource(_ source: RegistrySource) -> RegistryLockfile.SourceData {
    switch source {
    case .api:
        return .init(type: .api, ref: nil, packages: [:])
    case .git:
        return .init(type: .git, ref: nil, packages: [:])
    case .path:
        return .init(type: .local, ref: nil, packages: [:])
    case .published:
        return .init(type: .gitRepo, ref: nil, packages: [:])
    }
}
