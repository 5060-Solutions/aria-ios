import Foundation

/// Internal chat between extensions of one tenant.
extension PbxApiClient {
    /// The PBX has no chat conversation list for this extension: the route is
    /// missing (404, a PBX that predates it) or refused (403). Callers hide
    /// chat rather than show an error.
    public struct ChatUnavailable: Error, Equatable {
        public init() {}
    }

    /// One row of `GET /extensions/{id}/chat/conversations`. Fields the PBX
    /// leaves out take defaults and unknown fields are ignored, because the
    /// route's shape is not final.
    public struct ChatConversation: Decodable, Identifiable, Equatable {
        public let peerId: String
        public let extensionNumber: String
        public let displayName: String?
        /// At most 120 characters, ending in an ellipsis when cut.
        public let lastMessagePreview: String
        public let lastMessageAt: Date
        public let lastMessageFromMe: Bool
        public let unreadCount: Int
        public var id: String { peerId }

        public init(peerId: String, extensionNumber: String, displayName: String?, lastMessagePreview: String,
                    lastMessageAt: Date, lastMessageFromMe: Bool, unreadCount: Int) {
            self.peerId = peerId
            self.extensionNumber = extensionNumber
            self.displayName = displayName
            self.lastMessagePreview = lastMessagePreview
            self.lastMessageAt = lastMessageAt
            self.lastMessageFromMe = lastMessageFromMe
            self.unreadCount = unreadCount
        }

        enum CodingKeys: String, CodingKey {
            case peerId = "peer_id"
            case extensionNumber = "extension_number"
            case displayName = "display_name"
            case lastMessagePreview = "last_message_preview"
            case lastMessageAt = "last_message_at"
            case lastMessageFromMe = "last_message_from_me"
            case unreadCount = "unread_count"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            peerId = try c.decode(String.self, forKey: .peerId)
            extensionNumber = try c.decodeIfPresent(String.self, forKey: .extensionNumber) ?? ""
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview) ?? ""
            lastMessageAt = try c.decodeIfPresent(Date.self, forKey: .lastMessageAt) ?? .distantPast
            lastMessageFromMe = try c.decodeIfPresent(Bool.self, forKey: .lastMessageFromMe) ?? false
            unreadCount = try c.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0
        }
    }

    /// One internal chat message.
    public struct ChatMessage: Decodable, Identifiable, Equatable {
        public let id: String
        public let tenantId: String
        public let fromExtensionId: String
        public let toExtensionId: String
        public let body: String
        public let isRead: Bool
        public let createdAt: Date

        public init(id: String, tenantId: String, fromExtensionId: String, toExtensionId: String, body: String,
                    isRead: Bool, createdAt: Date) {
            self.id = id
            self.tenantId = tenantId
            self.fromExtensionId = fromExtensionId
            self.toExtensionId = toExtensionId
            self.body = body
            self.isRead = isRead
            self.createdAt = createdAt
        }

        enum CodingKeys: String, CodingKey {
            case id
            case tenantId = "tenant_id"
            case fromExtensionId = "from_extension_id"
            case toExtensionId = "to_extension_id"
            case body
            case isRead = "is_read"
            case createdAt = "created_at"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            tenantId = try c.decodeIfPresent(String.self, forKey: .tenantId) ?? ""
            fromExtensionId = try c.decode(String.self, forKey: .fromExtensionId)
            toExtensionId = try c.decode(String.self, forKey: .toExtensionId)
            body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
            // A message the PBX does not say is unread is not worth a mark-read.
            isRead = try c.decodeIfPresent(Bool.self, forKey: .isRead) ?? true
            createdAt = try c.decode(Date.self, forKey: .createdAt)
        }
    }

    /// GET /api/v1/extensions/{ext_id}/chat/conversations, newest first.
    /// `limit` is held to the route's 1...100. Throws `ChatUnavailable` when
    /// the PBX answers 404 or 403.
    public func chatConversations(jwt: String, extensionId: String, limit: Int = 50,
                                  offset: Int = 0) async throws -> [ChatConversation] {
        do {
            let data = try await send(
                "GET",
                path: "/api/v1/extensions/\(try pathSegment(extensionId))/chat/conversations",
                query: [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100))),
                        URLQueryItem(name: "offset", value: String(max(offset, 0)))],
                token: jwt)
            return try decode([ChatConversation].self, from: data)
        } catch ApiError.httpError(let code, _) where code == 404 || code == 403 {
            throw ChatUnavailable()
        }
    }

    /// GET /api/v1/extensions/{ext_id}/messages?peer_id=: the conversation
    /// with one peer, newest first as the PBX sends it.
    public func chatMessages(jwt: String, extensionId: String, peerId: String, limit: Int = 20,
                             offset: Int = 0) async throws -> [ChatMessage] {
        let data = try await send(
            "GET",
            path: "/api/v1/extensions/\(try pathSegment(extensionId))/messages",
            query: [URLQueryItem(name: "peer_id", value: try pathSegment(peerId)),
                    URLQueryItem(name: "limit", value: String(limit)),
                    URLQueryItem(name: "offset", value: String(offset))],
            token: jwt)
        return try decode([ChatMessage].self, from: data)
    }

    /// POST /api/v1/extensions/{ext_id}/messages. `clientMessageId` makes a
    /// retry safe: the first send answers 201, a repeat answers 200 with the
    /// original message. 1 to 64 printable ASCII characters, no whitespace.
    public func sendChatMessage(jwt: String, extensionId: String, tenantId: String, toExtensionId: String,
                                body: String, clientMessageId: String) async throws -> ChatMessage {
        let data = try await send(
            "POST",
            path: "/api/v1/extensions/\(try pathSegment(extensionId))/messages",
            body: ["tenant_id": tenantId, "to_extension_id": toExtensionId, "body": body,
                   "client_message_id": clientMessageId],
            token: jwt)
        return try decode(ChatMessage.self, from: data)
    }

    /// PATCH /api/v1/messages/{id}/read
    public func markChatMessageRead(jwt: String, id: String) async throws {
        _ = try await send("PATCH", path: "/api/v1/messages/\(try pathSegment(id))/read", token: jwt)
    }
}
