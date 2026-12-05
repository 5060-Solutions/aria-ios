import Foundation

// MARK: - Provisioning Destination Validation

/// Validates that a scanned provisioning payload points at a safe destination
/// before any credentials are stored or sent.
///
/// The extension password is POSTed to `apiUrl` during login and SIP
/// registration is directed at `server`, so a hostile QR code could otherwise
/// redirect credentials to an attacker-controlled host. We require:
/// - `apiUrl` to be a well-formed `https://` URL with a non-empty, valid host, and
/// - `server` to be a non-empty, valid host.
///
/// Cleartext (`http://`) or malformed destinations are rejected.
/// The transports this client implements. Anything else is a provisioning
/// error, not a reason to fall back.
let allowedTransports: Set<String> = ["udp", "tcp", "tls"]

/// Whether a provisioned SIP transport is one we support.
///
/// This was the one provisioning field taken verbatim: an unrecognized value
/// fell through to "udp", so a QR could quietly downgrade signaling to
/// cleartext.
public func isValidTransport(_ transport: String) -> Bool {
    allowedTransports.contains(transport.lowercased())
}

public func isValidProvisioningDestination(apiUrl: String, server: String) -> Bool {
    // API endpoint must be an HTTPS URL with a valid host.
    guard let components = URLComponents(string: apiUrl),
          components.scheme?.lowercased() == "https",
          let apiHost = components.host,
          // `https://api.example.com@evil.example` reads as the first host and
          // goes to the second.
          components.user == nil, components.password == nil,
          isValidHost(apiHost) else {
        return false
    }

    // SIP server (used as the registration/SIP host) must be a valid bare host.
    guard isValidHost(server) else {
        return false
    }

    return true
}

/// Returns true if `host` is a plausible, non-empty hostname or IP literal:
/// contains no whitespace, path, or scheme separators, only host-legal
/// characters, and at least one alphanumeric.
private func isValidHost(_ host: String) -> Bool {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed == host else { return false }

    // Allowed: hostnames (letters, digits, dot, hyphen) and IPv6 literals (colon).
    let allowed = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:")
    guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
        return false
    }

    // Must contain at least one alphanumeric character.
    guard trimmed.rangeOfCharacter(from: .alphanumerics) != nil else {
        return false
    }

    return true
}
