import Foundation

// MARK: - Models (GET /api/v1/me/directory)

/// A directory entry's photo: a path on the API and the photo's ETag. The
/// ETag changes whenever the photo does, so a cached copy whose ETag matches
/// is current without asking.
public struct DirectoryPhoto: Codable, Equatable, Hashable, Sendable {
    public let url: String
    public let etag: String

    public init(url: String, etag: String) {
        self.url = url
        self.etag = etag
    }
}

/// One extension in the company directory: a person, or a group (ring group,
/// queue, conference) that can be called.
public struct DirectoryEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case person
        case ringGroup = "ring_group"
        case queue
        case conference
        /// A kind this build does not know yet: listed with the groups.
        case other
    }

    public let extensionId: String
    /// The extension number: what to dial.
    public let number: String
    /// The caller ID name for `number` and every one of `numbers`.
    public let displayName: String
    public let title: String?
    public let department: String?
    /// Always nil for a group.
    public let photo: DirectoryPhoto?
    /// Company numbers (E.164) routed straight to this extension; may be empty.
    public let numbers: [String]
    public let kind: Kind

    public var id: String { extensionId }
    public var isPerson: Bool { kind == .person }

    public init(extensionId: String, number: String, displayName: String, title: String? = nil,
                department: String? = nil, photo: DirectoryPhoto? = nil, numbers: [String] = [],
                kind: Kind = .person) {
        self.extensionId = extensionId
        self.number = number
        self.displayName = displayName
        self.title = title
        self.department = department
        self.photo = photo
        self.numbers = numbers
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey {
        case extensionId = "extension_id"
        case number
        case displayName = "display_name"
        case title, department, photo, numbers, kind
    }

    /// Lenient: an unknown kind is `.other`, a missing list is empty, and a
    /// blank name falls back to the number.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        extensionId = try c.decode(String.self, forKey: .extensionId)
        number = try c.decodeIfPresent(String.self, forKey: .number) ?? ""
        let name = (try c.decodeIfPresent(String.self, forKey: .displayName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        displayName = name.isEmpty ? number : name
        title = Self.nonEmpty(try c.decodeIfPresent(String.self, forKey: .title))
        department = Self.nonEmpty(try c.decodeIfPresent(String.self, forKey: .department))
        photo = try? c.decodeIfPresent(DirectoryPhoto.self, forKey: .photo)
        numbers = (try? c.decodeIfPresent([String].self, forKey: .numbers)) ?? []
        let rawKind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "person"
        kind = Kind(rawValue: rawKind) ?? .other
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

public struct DirectoryListing: Codable, Equatable, Sendable {
    public let version: String
    public let people: [DirectoryEntry]

    public init(version: String, people: [DirectoryEntry]) {
        self.version = version
        self.people = people
    }

    enum CodingKeys: String, CodingKey {
        case version, people
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        // One malformed entry must not cost the whole directory.
        people = (try c.decodeIfPresent([Lenient].self, forKey: .people) ?? []).compactMap(\.entry)
    }

    private struct Lenient: Decodable {
        let entry: DirectoryEntry?
        init(from decoder: Decoder) throws {
            entry = try? DirectoryEntry(from: decoder)
        }
    }
}

/// The photo sizes the PBX serves (`?size=`).
public enum DirectoryPhotoSize: Int, CaseIterable, Sendable {
    case small = 96
    case medium = 192
    case large = 512
}

// MARK: - Matching

/// How a number or SIP URI is reduced for matching, the same rule the
/// iPhone's address-book lookup uses: the last ten digits of a phone number
/// (so `+1 303 555 0100` and `303-555-0100` meet), or every digit of a short
/// number (an extension).
public enum PhoneKeys {
    public static func keys(_ value: String) -> [String] {
        let digits = ServerCallParty.userPart(value).filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return [] }
        return digits.count >= 7 ? [String(digits.suffix(10))] : [digits]
    }
}

/// Lookup by number over a directory: an entry's extension `number` and each
/// of its `numbers` name it. The first entry (the PBX sorts by number) wins a
/// number two entries share.
public struct DirectoryIndex: Sendable {
    public let entries: [DirectoryEntry]
    private let byKey: [String: Int]

    public init(_ entries: [DirectoryEntry]) {
        self.entries = entries
        var byKey: [String: Int] = [:]
        for (offset, entry) in entries.enumerated() {
            for value in [entry.number] + entry.numbers {
                for key in PhoneKeys.keys(value) where byKey[key] == nil {
                    byKey[key] = offset
                }
            }
        }
        self.byKey = byKey
    }

    /// The entry a number or SIP URI belongs to.
    public func entry(for uri: String) -> DirectoryEntry? {
        for key in PhoneKeys.keys(uri) {
            if let offset = byKey[key] { return entries[offset] }
        }
        return nil
    }

    /// Entries whose extension or company number starts with the digits
    /// typed so far, exact matches first. For a keypad's suggestions.
    public func suggestions(forDigits typed: String, limit: Int = 3) -> [DirectoryEntry] {
        let digits = typed.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return [] }
        if let exact = entry(for: digits) {
            return [exact]
        }
        func matches(_ entry: DirectoryEntry) -> Bool {
            if entry.number.hasPrefix(digits) { return true }
            return entry.numbers.contains { number in
                let all = number.filter { $0.isASCII && $0.isNumber }
                // `+1 303…` typed as `303…` or `1303…`.
                return all.hasPrefix(digits) || (all.count > 10 && all.suffix(10).hasPrefix(digits))
            }
        }
        return Array(entries.filter(matches).prefix(limit))
    }
}

public enum DirectorySearch {
    /// Entries matching what was typed in a search field: the name, title or
    /// department (case and accent folded), or the digits of any number.
    public static func filter(_ entries: [DirectoryEntry], query: String) -> [DirectoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        let folded = fold(trimmed)
        let digits = trimmed.filter { $0.isASCII && $0.isNumber }
        let onlyDigits = !digits.isEmpty && trimmed.allSatisfy { $0.isNumber || "+-() .".contains($0) }
        return entries.filter { entry in
            if !onlyDigits {
                for text in [entry.displayName, entry.title, entry.department].compactMap({ $0 })
                where fold(text).contains(folded) {
                    return true
                }
            }
            guard !digits.isEmpty else { return false }
            return ([entry.number] + entry.numbers).contains { number in
                number.filter { $0.isASCII && $0.isNumber }.contains(digits)
            }
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

// MARK: - Live event

/// The event stream's notice that the directory changed: refetch it.
/// `{"type": "directory_changed", "tenant_id": ..., "version": ...}`; the
/// dotted spelling is accepted too.
public struct DirectoryChangedEvent: Equatable, Sendable {
    public let version: String?

    public static func parse(_ text: String) -> DirectoryChangedEvent? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String,
              type == "directory_changed" || type == "directory.changed" else { return nil }
        let version = (json["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return DirectoryChangedEvent(version: version)
    }
}
