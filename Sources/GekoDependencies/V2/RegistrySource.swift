import Foundation

enum RegistrySource {
    case api(url: String)
    case git(url: String)
    case path(path: String)
    case published
}

extension RegistrySource {
    var isRemote: Bool {
        switch self {
        case .api, .git:
            return true
        case .path, .published:
            return false
        }
    }

    var lockfileUrl: String {
        switch self {
        case let .api(url):
            return url
        case let .git(url):
            return url
        case let .path(path):
            return path
        case let .published:
            return "@published"
        }
    }
}
