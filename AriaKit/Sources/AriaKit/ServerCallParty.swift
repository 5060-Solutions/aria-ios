import Foundation

/// A PBX call record seen from one extension: which way it went, who the
/// other party is, and whether it was answered.
public struct ServerCallParty: Equatable {
    public let outbound: Bool
    /// The other party's number or SIP user part.
    public let remote: String
    public let name: String?
    public let answered: Bool
    public var missed: Bool { !outbound && !answered }

    public init(call: PbxApiClient.ServerCall, ownExtension: String) {
        let fromUser = Self.userPart(call.fromNumber ?? call.fromUri)
        let outbound: Bool
        switch call.direction.lowercased() {
        case "outbound": outbound = true
        case "inbound": outbound = false
        default:
            // Internal: outbound when this extension placed it.
            outbound = !ownExtension.isEmpty && fromUser == ownExtension
        }
        self.outbound = outbound
        self.remote = outbound
            ? (call.toNumber.flatMap { $0.isEmpty ? nil : $0 } ?? Self.userPart(call.toUri))
            : (call.fromNumber.flatMap { $0.isEmpty ? nil : $0 } ?? fromUser)
        let name = outbound ? call.toName : call.fromName
        self.name = name.flatMap { $0.isEmpty ? nil : $0 }
        self.answered = call.disposition.lowercased() == "answered"
    }

    /// `1001` from `sip:1001@pbx.example.com;user=phone`.
    public static func userPart(_ uri: String) -> String {
        var value = uri.trimmingCharacters(in: .whitespacesAndNewlines)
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
