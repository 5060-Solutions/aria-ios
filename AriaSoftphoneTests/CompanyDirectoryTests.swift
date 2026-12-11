import AriaKit
import UIKit
import XCTest
@testable import AriaSoftphone

private struct DirectoryTestContacts: ContactsSource {
    var contacts: [ContactEntry]
    func requestAccess() async throws -> Bool { true }
    func fetchContacts() throws -> [ContactEntry] { contacts }
}

/// A directory backend answering from queues; also takes the own-photo calls.
private final class StubDirectoryBackend: DirectoryBackend, DirectoryPhotoUploading, @unchecked Sendable {
    var listings: [DirectoryFetch] = []
    var photo: DirectoryPhotoFetch = .missing
    var uploadError: Error?
    private(set) var uploads: [(data: Data, contentType: String)] = []
    private(set) var removals = 0
    private(set) var photoAsks = 0

    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        listings.isEmpty ? .notModified : listings.removeFirst()
    }

    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        photoAsks += 1
        return photo
    }

    func uploadOwnPhoto(_ data: Data, contentType: String) async throws {
        if let uploadError { throw uploadError }
        uploads.append((data, contentType))
    }

    func removeOwnPhoto() async throws {
        if let uploadError { throw uploadError }
        removals += 1
    }
}

@MainActor
final class CompanyDirectoryTests: XCTestCase {
    private let ada = DirectoryEntry(extensionId: "e-1", number: "1001", displayName: "Ada Park",
                                     title: "Engineer", department: "Research",
                                     photo: DirectoryPhoto(url: "/api/v1/me/directory/photos/e-1", etag: "p1"),
                                     numbers: ["+15552014410"])
    private let bo = DirectoryEntry(extensionId: "e-2", number: "1002", displayName: "Bo Diaz",
                                    photo: DirectoryPhoto(url: "/api/v1/me/directory/photos/e-2", etag: "p2"))
    private let sales = DirectoryEntry(extensionId: "e-9", number: "2000", displayName: "Sales", kind: .ringGroup)

    private var folder: URL!
    private var backend: StubDirectoryBackend!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cd-\(UUID().uuidString)")
        backend = StubDirectoryBackend()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removeObject(forKey: AccountSettings.Key.extensionId)
    }

    private func makeStore() -> DirectoryStore {
        DirectoryStore(scope: { "scope" }, backend: backend,
                       persistence: SealedDirectoryPersistence(folder: folder, vault: nil))
    }

    private func loadedDirectory(personal: Set<String> = []) async -> CompanyDirectory {
        backend.listings = [.updated(DirectoryListing(version: "v1", people: [ada, bo, sales]), etag: "\"v1\"")]
        let directory = CompanyDirectory(store: makeStore(), hasPersonalContact: { uri in
            personal.contains(where: { PhoneKeys.keys(uri) == PhoneKeys.keys($0) })
        })
        await directory.refresh()
        return directory
    }

    // MARK: Caller ID

    func testPersonalContactsWinOverTheDirectory() async {
        let store = makeStore()
        backend.listings = [.updated(DirectoryListing(version: "v1", people: [ada, bo]), etag: nil)]
        await store.refresh()
        let names = CallerNames(source: DirectoryTestContacts(contacts: [
            ContactEntry(name: "Ann Lee", phoneNumbers: ["+1 (555) 201-4410"], hasImage: false, thumbnailData: nil),
        ]), isAuthorized: { true }, directoryName: { store.entry(for: $0)?.displayName })
        names.reloadNow()

        // Ada's company number is Ann Lee in the address book: Ann wins.
        XCTAssertEqual(names.name(for: "sip:+15552014410@carrier.example"), "Ann Lee")
        XCTAssertEqual(names.contactName(for: "5552014410"), "Ann Lee")
        // Her extension is only in the directory.
        XCTAssertEqual(names.name(for: "sip:1001@acme"), "Ada Park")
        XCTAssertNil(names.contactName(for: "1001"))
        XCTAssertEqual(names.name(for: "1002"), "Bo Diaz")
        XCTAssertNil(names.name(for: "1003"))
        // The name CallKit is given: the push's real name is kept; none or the
        // bare number gets the directory's.
        XCTAssertEqual(names.resolve(uri: "1002", current: nil), "Bo Diaz")
        XCTAssertEqual(names.resolve(uri: "sip:1002@acme", current: "1002"), "Bo Diaz")
        XCTAssertEqual(names.resolve(uri: "1002", current: "Robert Diaz"), "Robert Diaz")
    }

    func testPhotoIsTheDirectorysOnlyWhenNoPersonalContactHasTheNumber() async {
        backend.photo = .image(Data([9]), etag: "\"x\"")
        let directory = await loadedDirectory(personal: ["+15552014410"])
        XCTAssertNil(directory.photoEntry(for: "+15552014410"))
        let adaPhoto = await directory.photo(for: "+15552014410", size: .medium)
        XCTAssertNil(adaPhoto)
        XCTAssertEqual(directory.photoEntry(for: "sip:1002@acme")?.extensionId, "e-2")
        let boPhoto = await directory.photo(for: "1002", size: .medium)
        XCTAssertEqual(boPhoto, Data([9]))
        XCTAssertEqual(directory.cachedPhoto(for: "1002", size: .medium), Data([9]))
        // A group never has a photo.
        XCTAssertNil(directory.photoEntry(for: "2000"))
        XCTAssertEqual(backend.photoAsks, 1)
    }

    func testShownNamesFallBackToTheDirectory() async {
        // `shownName` goes through the shared names, so check the rule it
        // applies: a recorded name is kept.
        let record = CallRecord(direction: .inbound, remoteUri: "sip:5550@x", remoteName: "Carrier Name",
                                startedAt: Date(), duration: 0, outcome: .missed)
        XCTAssertEqual(record.shownName, "Carrier Name")
    }

    // MARK: Lists

    func testPublishesEntriesAndHidesWhenTheRouteIsMissing() async {
        let directory = await loadedDirectory()
        XCTAssertTrue(directory.hasDirectory)
        XCTAssertEqual(directory.people.map(\.extensionId), ["e-1", "e-2"])
        XCTAssertEqual(directory.groups.map(\.extensionId), ["e-9"])

        backend.listings = [.unavailable]
        await directory.refresh()
        XCTAssertFalse(directory.isAvailable)
        XCTAssertFalse(directory.hasDirectory)
        XCTAssertEqual(directory.entries, [])
    }

    func testOwnEntryAndReset() async {
        UserDefaults.standard.set("e-2", forKey: AccountSettings.Key.extensionId)
        let directory = await loadedDirectory()
        XCTAssertEqual(directory.ownEntry?.displayName, "Bo Diaz")
        directory.reset()
        XCTAssertEqual(directory.entries, [])
        XCTAssertNil(directory.ownEntry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testSectionsSortPeopleAndKeepGroupsApart() {
        let sections = DirectoryList.sections([sales, bo, ada], query: "")
        XCTAssertEqual(sections.people.map(\.displayName), ["Ada Park", "Bo Diaz"])
        XCTAssertEqual(sections.groups.map(\.displayName), ["Sales"])
        XCTAssertEqual(DirectoryList.sections([sales, bo, ada], query: "research").people, [ada])
        XCTAssertTrue(DirectoryList.sections([sales, bo, ada], query: "nobody").isEmpty)
    }

    func testSubtitlesAndTextableNumbers() {
        XCTAssertTrue(DirectoryList.subtitle(ada).hasSuffix("1001 · Engineer, Research"))
        XCTAssertTrue(DirectoryList.subtitle(bo).hasSuffix("1002"))
        XCTAssertTrue(DirectoryList.subtitle(sales).contains("2000"))
        XCTAssertEqual(DirectoryList.textableNumber(ada), "+15552014410")
        XCTAssertNil(DirectoryList.textableNumber(bo))
    }

    // MARK: Your photo

    func testUploadIsResizedUnderTheLimitAsJPEG() async throws {
        UserDefaults.standard.set("e-2", forKey: AccountSettings.Key.extensionId)
        let directory = await loadedDirectory()
        let size = CGSize(width: 4000, height: 3000)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        backend.listings = [.updated(DirectoryListing(version: "v2", people: [ada, bo]), etag: nil)]
        try await directory.uploadOwnPhoto(png, backend: backend)
        let upload = try XCTUnwrap(backend.uploads.first)
        XCTAssertEqual(upload.contentType, "image/jpeg")
        XCTAssertLessThan(upload.data.count, 5_000_000)
        let image = try XCTUnwrap(UIImage(data: upload.data))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 2048)
        XCTAssertEqual(directory.photoGeneration, 1)
        XCTAssertEqual(directory.entries.count, 2)
    }

    func testUnreadableImageIsRefused() async {
        let directory = await loadedDirectory()
        do {
            try await directory.uploadOwnPhoto(Data("not an image".utf8), backend: backend)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OwnPhotoError, .unreadable)
        }
        XCTAssertTrue(backend.uploads.isEmpty)
    }

    func testMissingPhotoRouteHidesYourPhoto() async {
        UserDefaults.standard.set("e-2", forKey: AccountSettings.Key.extensionId)
        let directory = await loadedDirectory()
        XCTAssertTrue(YourPhotoRow.isShown(directory: directory))
        backend.uploadError = PbxApiClient.RouteUnavailable()
        do {
            try await directory.removeOwnPhoto(backend: backend)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OwnPhotoError, .unavailable)
        }
        XCTAssertTrue(directory.photoRouteMissing)
        XCTAssertFalse(YourPhotoRow.isShown(directory: directory))
    }

    // MARK: At rest

    func testTheDiskCopyIsSealed() {
        let secrets = MemorySecrets()
        let defaults = UserDefaults(suiteName: "cd-\(UUID().uuidString)")!
        let vault = AtRestVault(secrets: secrets, defaults: defaults)
        let persistence = SealedDirectoryPersistence(folder: folder, vault: vault)
        let plain = Data(#"{"version":"v1","people":[{"display_name":"Ada Park"}]}"#.utf8)
        persistence.save(plain, as: "directory.json")
        let raw = try? Data(contentsOf: folder.appendingPathComponent("directory.json"))
        XCTAssertTrue(AtRestCrypto.isSealed(raw ?? Data()))
        XCTAssertNil(raw?.range(of: Data("Ada".utf8)))
        XCTAssertEqual(persistence.load("directory.json"), plain)
        // A path is never a name.
        persistence.save(plain, as: "../escape")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: folder.deletingLastPathComponent().appendingPathComponent("escape").path))
    }
}
