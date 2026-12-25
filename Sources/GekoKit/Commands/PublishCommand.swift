import ArgumentParser
import Foundation

struct PublishCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "publish",
            abstract: "Uploads a spec.json and an archive.zip to the given url via a PUT request."
        )
    }

    @Option(
        name: .shortAndLong,
        help: "The url to upload the package to."
    )
    var url: String

    @Option(
        name: .shortAndLong,
        help: "Relative or absolute path to the spec.json file."
    )
    var spec: String

    @Option(
        name: .shortAndLong,
        help: "Relative or absolute path to the archive.zip file."
    )
    var archive: String

    @Option(
        name: .long,
        parsing: .upToNextOption,
        help: "Additional header to add to the request in the 'Name: Value' format. Can be specified multiple times."
    )
    var header: [String] = []

    public init() {}

    func run() async throws {
        try await RegistryPublishService().run(
            urlString: url,
            specPath: spec,
            archivePath: archive,
            headers: header
        )
    }
}
