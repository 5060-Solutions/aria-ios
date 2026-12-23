import AriaKit
import Foundation
import Contacts

/// Names for numbers, for incoming calls and history: the address book
/// first, then the company directory. The address book is built off the main
/// thread into a small index, and the directory is an in-memory index too, so
/// CallKit can be given a name synchronously when a push arrives.
///
/// The address book is only read once the user has granted Contacts access
/// (the Contacts tab asks); this never prompts.
final class CallerNames {
    static let shared = CallerNames(source: ContactsSources.current, isAuthorized: {
        #if DEBUG
        if FixtureMode.isActive { return true }
        #endif
        return CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }, directoryName: { CompanyDirectory.liveStore.entry(for: $0)?.displayName })

    private let source: ContactsSource
    private let isAuthorized: () -> Bool
    /// The company directory's name for a number: used when no personal
    /// contact has it.
    private let directoryName: (String) -> String?
    private let lock = NSLock()
    private var index: [String: String] = [:]
    private let queue = DispatchQueue(label: "com.5060.aria.caller-names", qos: .utility)

    init(source: ContactsSource, isAuthorized: @escaping () -> Bool,
         directoryName: @escaping (String) -> String? = { _ in nil }) {
        self.source = source
        self.isAuthorized = isAuthorized
        self.directoryName = directoryName
    }

    /// Rebuild the index in the background (launch, foreground).
    func reload(completion: (() -> Void)? = nil) {
        queue.async {
            self.reloadNow()
            completion?()
        }
    }

    func reloadNow() {
        guard isAuthorized(), let contacts = try? source.fetchContacts() else { return }
        var built: [String: String] = [:]
        for contact in contacts where !contact.name.isEmpty {
            for number in contact.phoneNumbers {
                for key in Self.keys(number) where built[key] == nil {
                    built[key] = contact.name
                }
            }
        }
        lock.lock()
        index = built
        lock.unlock()
    }

    /// The name for a number or SIP URI: a personal contact's, else the
    /// company directory's.
    func name(for uri: String) -> String? {
        contactName(for: uri) ?? directoryName(uri)
    }

    /// The address book's name for a number or SIP URI, if there is one.
    func contactName(for uri: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        for key in Self.keys(uri) {
            if let name = index[key] { return name }
        }
        return nil
    }

    /// `name` unless `current` is already a real name (not empty, not just
    /// the number).
    func resolve(uri: String, current: String?, lineID: String? = nil) -> String? {
        if let current = current, !current.isEmpty, current != uri,
           current != CallRecord.userPart(uri) {
            return current
        }
        // A short extension can identify different people in two companies.
        if lineID != nil { return contactName(for: uri) ?? current }
        return name(for: uri) ?? current
    }

    /// Lookup keys: the last ten digits of a phone number (so `+1 555…` and
    /// `555…` meet), or the whole digit string for short extensions.
    /// The same rule the company directory matches by (`PhoneKeys`).
    static func keys(_ value: String) -> [String] {
        PhoneKeys.keys(value)
    }
}

typealias IncomingCaller = AriaKit.IncomingIdentity

extension IncomingCaller {
    /// Keep the cold push path independent of phone-number metadata loading.
    var title: String { name ?? number ?? String(localized: "Unknown caller") }

    var formattedNumber: String? { number.map(DialFormatter.format) }
    var formattedTitle: String { name ?? formattedNumber ?? String(localized: "Unknown caller") }

    static func notificationTitle(_ caller: String, line: String?) -> String {
        guard let line else { return caller }
        let receiving = String(localized: "On \(line)")
        return "\(caller) · \(receiving)"
    }

    var missedDescription: String {
        guard let name, let number = formattedNumber else { return formattedTitle }
        return number.count < 7 ? "\(name) (\(number))" : "\(name) · \(number)"
    }
}
