import AriaKit
import Foundation

/// Public-facing metadata only. A nil route always names the original, signed-in account.
struct CallingAccount: Identifiable, Equatable {
    enum Status: Equatable { case connecting, connected, offline }

    let id: String
    let name: String
    let number: String
    let domain: String
    let primary: Bool
    var status: Status = .connecting

    var route: String? { primary ? nil : id }
    var address: String { "\(number)@\(domain)" }
    var title: String { name.isEmpty ? number : name }

    static func canonicalID(_ raw: String?) -> String? {
        guard let raw, raw.count == 36 else { return nil }
        return UUID(uuidString: raw)?.uuidString.lowercased()
    }
}

struct CallingAccounts: Equatable {
    var lines: [CallingAccount] = []
    var outboundID: String?
    var multiple: Bool { lines.count > 1 }
    var outgoing: CallingAccount? { lines.first { $0.route == outboundID } }

    func address(for route: String?) -> String? {
        multiple ? lines.first(where: { $0.route == route })?.address : nil
    }

    /// Do not put a PBX address on the lock screen. The saved order is stable
    /// when the user changes the outgoing line, even for identical extensions.
    func incomingLabel(for route: String?) -> String? {
        guard multiple, let index = lines.firstIndex(where: { $0.route == route }) else { return nil }
        let line = lines[index]
        let name = IncomingCaller(line.address, name: line.name).name
        if let name, !lines.contains(where: {
            $0.id != line.id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(name) == .orderedSame
        }) { return name }
        if !line.number.isEmpty, !line.number.contains("@"),
           !lines.contains(where: { $0.id != line.id && $0.number == line.number }) { return line.number }
        return String(localized: "Line \(index + 1)")
    }

    /// Keep the original extension visible on outgoing calls. Use the address
    /// only when two lines have the same extension and the picker needs it too.
    func outgoingLabel(for route: String?) -> String? {
        guard multiple, let line = lines.first(where: { $0.route == route }) else { return nil }
        let number = shortLabel(line)
        guard !number.contains("@"), let name = incomingLabel(for: route), name != number else { return number }
        return "\(name) · \(number)"
    }

    func shortLabel(_ line: CallingAccount) -> String {
        lines.contains { $0.id != line.id && $0.number == line.number } ? line.address : line.number
    }

    /// Missing is a legacy notification. Malformed, foreign and removed identifiers never fall
    /// through to another account, even after a second line is removed.
    func recipient(_ payload: [AnyHashable: Any]) -> CallingAccount? {
        guard let raw = payload["lineId"] else {
            return lines.count == 1 && lines[0].primary ? lines[0] : nil
        }
        guard let id = CallingAccount.canonicalID(raw as? String) else { return nil }
        return lines.first { $0.id == id }
    }

    mutating func select(_ id: String?) {
        if lines.contains(where: { $0.route == id }) { outboundID = id }
    }

    mutating func remove(_ id: String) {
        lines.removeAll { $0.route == id }
        if outboundID == id { outboundID = nil }
    }
}

/// Only the SIP and gateway secrets needed for a cold VoIP wake go in this Keychain record.
/// A PBX session JWT is kept in memory and obtained again when needed.
struct SavedCallingLine: Codable, Equatable {
    let id: String
    var account: AccountSettings
    let password: String
    let tenantID: String
    var deviceID = ""
    var gatewayToken = ""
    var gatewayDeviceID = ""
    var pushToken = ""

    func display(_ status: CallingAccount.Status) -> CallingAccount {
        CallingAccount(
            id: id, name: account.displayName, number: account.username, domain: account.domain,
            primary: false, status: status
        )
    }
}

struct SavedCallingAccounts: Codable {
    let owner: String
    var lines: [SavedCallingLine]
    var selected: String?

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func load(owner: String, value: String?) -> SavedCallingAccounts? {
        guard let value, CallingAccount.canonicalID(owner) == owner,
              var saved = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)),
              saved.owner == owner else { return nil }
        var ids: Set<String> = [owner]
        saved.lines = saved.lines.filter {
            CallingAccount.canonicalID($0.id) == $0.id && $0.account.isProvisioned &&
                !$0.tenantID.isEmpty && !$0.password.isEmpty && !$0.deviceID.isEmpty && !$0.gatewayToken.isEmpty &&
                isValidProvisioningDestination(apiUrl: $0.account.apiUrl, server: $0.account.registrar) &&
                isTrustedGatewayURL($0.account.gatewayUrl, configured: $0.account.gatewayUrl) &&
                ids.insert($0.id).inserted
        }
        if !saved.lines.contains(where: { $0.id == saved.selected }) { saved.selected = nil }
        return saved
    }
}

/// A call keeps its receiving or dialling account even when the user changes the default.
/// Keep recently ended keys briefly so a late accept, cancellation or transcript stays on its line.
struct CallLineBindings {
    private var routes: [String: String] = [:]
    private var ended: [[String]] = []

    mutating func bind(_ key: String, to id: String?) -> Bool {
        guard !key.isEmpty else { return false }
        if let existing = routes[key] { return existing == (id ?? "") }
        routes[key] = id ?? ""
        return true
    }

    mutating func bindIncoming(token: String, to id: String?) -> Bool {
        var updated = self
        guard updated.bind(token, to: id), updated.bind("incoming-\(token)", to: id) else { return false }
        self = updated
        return true
    }

    func route(_ key: String) -> String? {
        guard let value = routes[key], !value.isEmpty else { return nil }
        return value
    }

    mutating func finish(keys: [String]) {
        let present = Set(keys.filter { routes[$0] != nil })
        guard !present.isEmpty else { return }
        ended.append(Array(present))
        if ended.count > 64 {
            for key in ended.removeFirst() { routes.removeValue(forKey: key) }
        }
    }
}
