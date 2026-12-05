import Foundation

/// `GET /me/moves/{move_id}`: how a move is going.
public struct MoveStatus: Decodable, Equatable {
    public enum State: String, Decodable { case pending, ringing, moved, failed }
    public let status: State
    public let detail: String?

    public init(status: State, detail: String?) {
        self.status = status
        self.detail = detail
    }
}
