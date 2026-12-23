import Foundation

/// A PBX call record seen from one extension: which way it went, who the
/// other party is, and whether it was answered.
public struct ServerCallParty: Equatable {
    public let outbound: Bool
    /// Match key for the local history. Never display or return it for a withheld call.
    public let remote: String
    public let isWithheld: Bool
    public let name: String?
    public let answered: Bool
    public var missed: Bool { !outbound && !answered }

    public init(call: PbxApiClient.ServerCall, ownExtension: String) {
        let fromUser = Self.userPart(call.fromNumber.flatMap { $0.isEmpty ? nil : $0 } ?? call.fromUri)
        let outbound: Bool
        switch call.direction.lowercased() {
        case "outbound": outbound = true
        case "inbound": outbound = false
        default:
            // Internal: outbound when this extension placed it.
            outbound = !ownExtension.isEmpty && fromUser == ownExtension
        }
        self.outbound = outbound
        if outbound {
            self.remote = call.toNumber.flatMap { $0.isEmpty ? nil : $0 } ?? Self.userPart(call.toUri)
            self.name = call.toName.flatMap { $0.isEmpty ? nil : $0 }
            self.isWithheld = false
        } else {
            // An explicit number must not override privacy in the original From URI.
            let from = IncomingIdentity(call.fromUri, name: call.fromName)
            let caller = call.fromNumber.flatMap { $0.isEmpty ? nil : $0 }.map {
                IncomingIdentity($0, name: from.name, withheld: from.isWithheld)
            } ?? from
            self.isWithheld = caller.isWithheld
            self.remote = caller.isWithheld ? fromUser : (caller.number ?? "")
            self.name = caller.name
        }
        self.answered = call.disposition.lowercased() == "answered"
    }

    /// `1001` from `sip:1001@pbx.example.com;user=phone`.
    public static func userPart(_ uri: String) -> String {
        var value = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if let angle = value.lastIndex(of: "<") {
            value = String(value[value.index(after: angle)...].prefix { $0 != ">" })
        }
        if let colon = value.firstIndex(of: ":"),
           ["sip", "sips", "tel"].contains(value[..<colon].lowercased()) {
            value = String(value[value.index(after: colon)...])
        }
        if let cut = value.firstIndex(where: { $0 == "@" || $0 == ";" }) {
            value = String(value[..<cut])
        }
        return value
    }
}
