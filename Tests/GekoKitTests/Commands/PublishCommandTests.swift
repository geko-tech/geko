import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import GekoKit

final class PublishCommandTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        MockURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        try super.tearDownWithError()
    }

    func test_parse_acceptsUrlSpecArchiveAndHeaders() throws {
        let command = try PublishCommand.parse([
            "--url", "https://registry.test/api/packages",
            "--spec", "spec.json",
            "--archive", "archive.zip",
            "--header", "Authorization: Bearer token",
            "--header", "X-Custom: value",
        ])

        XCTAssertEqual(command.url, "https://registry.test/api/packages")
        XCTAssertEqual(command.spec, "spec.json")
        XCTAssertEqual(command.archive, "archive.zip")
        XCTAssertEqual(command.header, ["Authorization: Bearer token", "X-Custom: value"])
    }

    func test_run_sendsPUTWithPackedOctetStreamBody() async throws {
        let specData = Data("spec-content".utf8)
        let archiveData = Data("archive-content".utf8)
        let specPath = try makeFile(named: "spec.json", data: specData)
        let archivePath = try makeFile(named: "archive.zip", data: archiveData)

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }

        let service = RegistryPublishService(session: makeMockSession())

        try await service.run(
            urlString: "https://registry.test/api/packages",
            specPath: specPath,
            archivePath: archivePath,
            headers: ["Authorization: Bearer token"]
        )

        let request = try XCTUnwrap(MockURLProtocol.capturedRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://registry.test/api/packages")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(requestBody(request), pack(spec: specData, archive: archiveData))
    }

    func test_run_throwsOnServerError() async throws {
        let specPath = try makeFile(named: "spec.json", data: Data("spec".utf8))
        let archivePath = try makeFile(named: "archive.zip", data: Data("archive".utf8))

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 500,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }

        let service = RegistryPublishService(session: makeMockSession())

        do {
            try await service.run(
                urlString: "https://registry.test/api/packages",
                specPath: specPath,
                archivePath: archivePath,
                headers: []
            )
            XCTFail("Expected an error to be thrown for a 500 response")
        } catch let error as RegistryPublishServiceError {
            guard case .serverSideError = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func test_run_throwsOnMalformedHeader() async throws {
        let specPath = try makeFile(named: "spec.json", data: Data("spec".utf8))
        let archivePath = try makeFile(named: "archive.zip", data: Data("archive".utf8))

        let service = RegistryPublishService(session: makeMockSession())

        do {
            try await service.run(
                urlString: "https://registry.test/api/packages",
                specPath: specPath,
                archivePath: archivePath,
                headers: ["NoColonHere"]
            )
            XCTFail("Expected an error to be thrown for a malformed header")
        } catch let error as RegistryPublishServiceError {
            guard case .malformedHeader = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - Helpers

    private func makeFile(named name: String, data: Data) throws -> String {
        let url = temporaryDirectory.appendingPathComponent(name)
        try data.write(to: url)
        return url.path
    }

    private func makeMockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func pack(spec: Data, archive: Data) -> Data {
        var body = Data()
        body.append(spec.count.littleEndianUInt32Data)
        body.append(spec)
        body.append(archive.count.littleEndianUInt32Data)
        body.append(archive)
        return body
    }

    private func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1_024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
