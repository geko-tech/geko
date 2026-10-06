import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GekoSupport
import struct ProjectDescription.AbsolutePath

enum RegistryPublishServiceError: FatalError, LocalizedError {
    case invalidURL(String)
    case malformedHeader(String)
    case urlSessionError(URLRequest, Error)
    case invalidResponse(URLRequest)
    case serverSideError(URLRequest, Int)

    // MARK: - FatalError

    var type: ErrorType {
        switch self {
        case
                .invalidURL,
                .malformedHeader,
                .serverSideError,
                .urlSessionError,
                .invalidResponse:
            return .abort
        }
    }

    var description: String {
        switch self {
        case let .invalidURL(url):
            return "The provided url '\(url)' is invalid."
        case let .malformedHeader(header):
            return "The header '\(header)' is malformed. Expected a 'Name: Value' format."
        case let .urlSessionError(request, error):
            return "Received a session error when performing \(request.descriptionForError): \(error.localizedDescription)"
        case let .invalidResponse(request):
            return "Received an unexpected response from the network when performing \(request.descriptionForError)"
        case let .serverSideError(request, statusCode):
            return "Received error \(statusCode) when performing \(request.descriptionForError)"
        }
    }

    // MARK: - LocalizedError

    var errorDescription: String? { description }
}

/// Uploads a spec and an archive to a registry url with a PUT request.
///
/// The request body is `application/octet-stream`:
///
///     uint32 LE size(spec.json) -> spec.json -> uint32 LE size(archive.zip) -> archive.zip
final class RegistryPublishService {
    private let fileHandler: FileHandling
    private let session: URLSession

    init(
        fileHandler: FileHandling = FileHandler.shared,
        session: URLSession = .shared
    ) {
        self.fileHandler = fileHandler
        self.session = session
    }

    func run(
        urlString: String,
        specPath: String,
        archivePath: String,
        headers: [String]
    ) async throws {
        guard let url = URL(string: urlString) else {
            throw RegistryPublishServiceError.invalidURL(urlString)
        }

        let spec = try readFile(at: specPath)
        let archive = try readFile(at: archivePath)

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let body = pack(spec: spec, archive: archive)
        request.httpBody = body

        for header in headers {
            let (name, value) = try parse(header: header)
            request.setValue(value, forHTTPHeaderField: name)
        }

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw RegistryPublishServiceError.invalidResponse(request)
            }
            guard [200, 201].contains(httpResponse.statusCode) else {
                throw RegistryPublishServiceError.serverSideError(request, httpResponse.statusCode)
            }
            logger.info("Successfully published package to '\(urlString)'", metadata: .success)
        } catch {
            if error is RegistryPublishServiceError {
                throw error
            }
            throw RegistryPublishServiceError.urlSessionError(request, error)
        }
    }

    // MARK: - Helpers

    private func readFile(at path: String) throws -> Data {
        let absolutePath = try AbsolutePath(validating: path, relativeTo: .current)
        return try fileHandler.readFile(absolutePath)
    }

    private func parse(header: String) throws -> (name: String, value: String) {
        guard let colonIndex = header.firstIndex(of: ":") else {
            throw RegistryPublishServiceError.malformedHeader(header)
        }
        let name = String(header[..<colonIndex]).trimmingCharacters(in: .whitespaces)
        let value = String(header[header.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            throw RegistryPublishServiceError.malformedHeader(header)
        }
        return (name, value)
    }

    private func pack(spec: Data, archive: Data) -> Data {
        var body = Data()
        body.append(spec.count.littleEndianUInt32Data)
        body.append(spec)
        body.append(archive.count.littleEndianUInt32Data)
        body.append(archive)
        return body
    }
}

extension Int {
    var littleEndianUInt32Data: Data {
        var value = UInt32(self).littleEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}
