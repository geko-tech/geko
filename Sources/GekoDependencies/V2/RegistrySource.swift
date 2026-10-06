import Foundation

enum RegistrySource {
    case api(url: String)
    case git(url: String)
    case path(path: String)
    case published
}
