import Foundation
import XCTest
@testable import AriaKit

final class DirectoryApiTests: XCTestCase {
    private var requests: [URLRequest] = []
    private var status = 200
    private var payload = Data()
    private var headers: [String: String] = [:]
    private var client: PbxApiClient!

    static let listingJSON = """
    {"version":"v7","people":[
      {"extension_id":"e-1","number":"1001","display_name":"Ada Park","title":"Engineer",
       "department":"R&D","photo":{"url":"/api/v1/me/directory/photos/e-1","etag":"p1"},
       "numbers":["+13035550100"],"kind":"person"},
      {"extension_id":"e-2","number":"2000","display_name":"Sales","title":null,"department":null,
       "photo":null,"numbers":[],"kind":"ring_group"},
      {"extension_id":"e-3","number":"3000","display_name":"","kind":"hologram","extra":{"x":1}},
      {"number":"9999"}
    ]}
    """

    override func setUp() {
        super.setUp()
        requests = []
        status = 200
        payload = Data(Self.listingJSON.utf8)
        headers = ["ETag": "\"v7\""]
        client = PbxApiClient(baseUrl: "https://pbx.example.com/", transport: { [unowned self] request, _ in
            requests.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            return (payload, response)
        })
    }

    func testDirectory200DecodesLenientlyAndReturnsTheETag() async throws {
        let result = try await client.directory(jwt: "j", ifNoneMatch: nil)
        guard case .updated(let listing, let etag) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(etag, "\"v7\"")
        XCTAssertEqual(listing.version, "v7")
        // The entry without an id is dropped; the others survive.
        XCTAssertEqual(listing.people.map(\.extensionId), ["e-1", "e-2", "e-3"])
        let ada = listing.people[0]
        XCTAssertEqual(ada.displayName, "Ada Park")
        XCTAssertEqual(ada.title, "Engineer")
        XCTAssertEqual(ada.department, "R&D")
        XCTAssertEqual(ada.photo, DirectoryPhoto(url: "/api/v1/me/directory/photos/e-1", etag: "p1"))
        XCTAssertEqual(ada.numbers, ["+13035550100"])
        XCTAssertTrue(ada.isPerson)
        XCTAssertEqual(listing.people[1].kind, .ringGroup)
        XCTAssertNil(listing.people[1].photo)
        // A blank name falls back to the number; an unknown kind is "other".
        XCTAssertEqual(listing.people[2].displayName, "3000")
        XCTAssertEqual(listing.people[2].kind, .other)
        XCTAssertEqual(listing.people[2].numbers, [])

        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://pbx.example.com/api/v1/me/directory")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer j")
        XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(PbxApiClient.uncachedSession.configuration.urlCache)
    }

    func testDirectorySendsIfNoneMatchAndReads304() async throws {
        status = 304
        payload = Data()
        let result = try await client.directory(jwt: "j", ifNoneMatch: "\"v7\"")
        XCTAssertEqual(result, .notModified)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v7\"")
    }

    func testDirectory401ThrowsSoTheSessionLogsInAgain() async {
        status = 401
        payload = Data(#"{"error":"expired"}"#.utf8)
        do {
            _ = try await client.directory(jwt: "j", ifNoneMatch: nil)
            XCTFail("expected a throw")
        } catch {
            XCTAssertTrue(PbxSession.isUnauthorized(error))
        }
    }

    func testDirectory404And405AreUnavailable() async throws {
        for code in [404, 405] {
            status = code
            payload = Data("Not Found".utf8)
            let result = try await client.directory(jwt: "j", ifNoneMatch: nil)
            XCTAssertEqual(result, .unavailable, "\(code)")
        }
    }

    func testDirectory500Throws() async {
        status = 503
        do {
            _ = try await client.directory(jwt: "j", ifNoneMatch: nil)
            XCTFail("expected a throw")
        } catch PbxApiClient.ApiError.httpError(let code, _) {
            XCTAssertEqual(code, 503)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testPhotoResolvesAgainstTheBaseWithSizeAndReturnsItsETag() async throws {
        payload = Data([0xFF, 0xD8, 0xFF])
        headers = ["ETag": "\"p1-96\"", "Content-Type": "image/jpeg"]
        let result = try await client.directoryPhoto(jwt: "j", path: "/api/v1/me/directory/photos/e-1",
                                                     size: .small, ifNoneMatch: nil)
        XCTAssertEqual(result, .image(Data([0xFF, 0xD8, 0xFF]), etag: "\"p1-96\""))
        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://pbx.example.com/api/v1/me/directory/photos/e-1?size=96")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer j")
    }

    func testPhotoConditionalAnd404() async throws {
        status = 304
        payload = Data()
        let notModified = try await client.directoryPhoto(jwt: "j", path: "/api/v1/me/directory/photos/e-1",
                                                          size: .medium, ifNoneMatch: "\"p1-192\"")
        XCTAssertEqual(notModified, .notModified)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"p1-192\"")
        XCTAssertEqual(requests.last?.url?.query, "size=192")

        status = 404
        let missing = try await client.directoryPhoto(jwt: "j", path: "/api/v1/me/directory/photos/e-1",
                                                      size: .large, ifNoneMatch: nil)
        XCTAssertEqual(missing, .missing)
    }

    func testPhotoURLNeverLeavesTheAPIOrigin() throws {
        XCTAssertEqual(try client.directoryPhotoURL("https://pbx.example.com/api/v1/me/directory/photos/e?size=1",
                                                    size: .large).absoluteString,
                       "https://pbx.example.com/api/v1/me/directory/photos/e?size=512")
        for bad in ["https://evil.example.com/api/v1/me/directory/photos/e",
                    "http://pbx.example.com/api/v1/me/directory/photos/e",
                    "https://pbx.example.com:8443/api/v1/x",
                    "//evil.example.com/x",
                    "/api/v1/../../admin",
                    "photos/e"] {
            XCTAssertThrowsError(try client.directoryPhotoURL(bad, size: .small), bad)
        }
    }

    func testUploadAndDeleteMyPhoto() async throws {
        status = 204
        payload = Data()
        try await client.uploadMyPhoto(jwt: "j", data: Data([1, 2, 3]), contentType: "image/jpeg")
        var request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/api/v1/me/photo")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(request.httpBody, Data([1, 2, 3]))

        try await client.deleteMyPhoto(jwt: "j")
        request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/api/v1/me/photo")

        // No photo to delete is the outcome wanted.
        status = 404
        try await client.deleteMyPhoto(jwt: "j")
    }

    func testMyPhotoRouteMissingAndRefusals() async {
        for code in [404, 405] {
            status = code
            do {
                try await client.uploadMyPhoto(jwt: "j", data: Data([1]), contentType: "image/jpeg")
                XCTFail("expected a throw")
            } catch {
                XCTAssertTrue(error is PbxApiClient.RouteUnavailable, "\(code): \(error)")
            }
        }
        status = 405
        do {
            try await client.deleteMyPhoto(jwt: "j")
            XCTFail("expected a throw")
        } catch {
            XCTAssertTrue(error is PbxApiClient.RouteUnavailable)
        }
        status = 413
        payload = Data(#"{"error":"too large"}"#.utf8)
        do {
            try await client.uploadMyPhoto(jwt: "j", data: Data([1]), contentType: "image/jpeg")
            XCTFail("expected a throw")
        } catch PbxApiClient.ApiError.httpError(let code, let message) {
            XCTAssertEqual(code, 413)
            XCTAssertEqual(message, "too large")
        } catch {
            XCTFail("\(error)")
        }
    }
}
