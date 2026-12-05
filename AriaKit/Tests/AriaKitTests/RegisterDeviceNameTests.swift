import Foundation
import XCTest
@testable import AriaKit

/// Records the JSON body of every request and answers a registered device.
private final class RegisterStubProtocol: URLProtocol {
    static var bodies: [[String: Any]] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                collected.append(buffer, count: read)
            }
            stream.close()
            data = collected
        }
        if let data, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            Self.bodies.append(body)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"device_id":"d1"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class RegisterDeviceNameTests: XCTestCase {
    private var client: PbxApiClient!

    override func setUp() {
        super.setUp()
        RegisterStubProtocol.bodies = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RegisterStubProtocol.self]
        client = PbxApiClient(baseUrl: "https://pbx.example.com", session: URLSession(configuration: configuration))
    }

    func testDeviceNameIsSentWhenGiven() async throws {
        _ = try await client.registerDevice(jwt: "j", pushToken: "", platform: "watchos",
                                            deviceName: "Apple Watch (Aria)")
        let body = try XCTUnwrap(RegisterStubProtocol.bodies.first)
        XCTAssertEqual(body["platform"] as? String, "watchos")
        XCTAssertEqual(body["device_name"] as? String, "Apple Watch (Aria)")
    }

    func testNoDeviceNameKeyByDefault() async throws {
        _ = try await client.registerDevice(jwt: "j", pushToken: "t", platform: "ios")
        let body = try XCTUnwrap(RegisterStubProtocol.bodies.first)
        XCTAssertEqual(Set(body.keys), ["push_token", "platform"])
        XCTAssertNil(body["device_name"])
    }
}
