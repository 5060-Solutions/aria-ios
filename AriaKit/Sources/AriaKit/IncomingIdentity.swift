import Foundation

/// The address on the call stays intact. Only a visible party gets a callback
/// handle. This runs before CallKit is notified, with no I/O.
public struct IncomingIdentity {
    public let name: String?
    public let number: String?
    public let callbackURI: String?
    public let isWithheld: Bool

    // Forwarding can put a provider name in the display field and a proxy IP
    // in the address. Match only whole hosts, preserving names and dotted numbers.
    private static let networkHost = try! NSRegularExpression(
        pattern: #"^(?:(?:[a-z0-9_-]+\.)+[a-z][a-z0-9-]{1,62}\.?|(?:\d{1,3}\.){3}\d{1,3}|\[[a-f0-9:]+\])(?::\d{1,5})?(?:[;?]\S*)?$"#,
        options: [.caseInsensitive])

    private static func isHost(_ value: String) -> Bool {
        let length = value.utf16.count
        return length > 0 && length <= 512 &&
            networkHost.firstMatch(in: value, range: NSRange(location: 0, length: length)) != nil
    }

    private static let hidden = ["", "anonymous", "restricted", "private", "withheld",
                                 "unknown", "unknown caller", "unavailable"]

    public init(_ uri: String, name raw: String? = nil, withheld: Bool = false) {
        let address = uri.components(separatedBy: "<").last?.components(separatedBy: ">").first ?? uri
        let party = ServerCallParty.userPart(address)
        let hostOnly = !address.contains("@") && Self.isHost(party)
        let user = hostOnly ? "" : String(party.prefix { !":?".contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = address.split(separator: "@", maxSplits: 1).dropFirst().first
            .map { String($0.prefix { !";?".contains($0) }).lowercased() } ?? ""
        func displayPart(_ value: String) -> String {
            value.prefix { $0 != "<" }
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        }
        func privateLabel(_ value: String) -> Bool {
            !value.isEmpty && Self.hidden.contains(value.lowercased())
        }
        let sent = displayPart(raw ?? "")
        let lower = sent.lowercased()
        // An explicit privacy marker wins over another field containing the
        // actual name or number. A blank address can still carry a public name.
        isWithheld = withheld || privateLabel(user) || privateLabel(sent)
            || host.prefix(while: { $0 != ":" }) == "anonymous.invalid"
            || (uri.contains("<") && privateLabel(displayPart(uri)))
        number = user.isEmpty || isWithheld ? nil : user
        callbackURI = number == nil ? nil : uri
        let sameNumber = !sent.isEmpty && sent.allSatisfy { $0.isNumber || "+-. ()".contains($0) }
            && sent.filter(\.isNumber) == user.filter(\.isNumber)
        if isWithheld || sent.isEmpty || sent.contains("@") || Self.isHost(sent) || lower == host
            || lower == String(host.prefix { $0 != ":" }) || sent == user || sameNumber
            || ["sip:", "sips:", "tel:"].contains(where: lower.hasPrefix) {
            name = nil
        } else {
            name = sent
        }
    }
}
