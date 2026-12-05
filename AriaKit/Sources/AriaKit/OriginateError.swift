import Foundation

/// Why a call from another device did not go through.
public enum OriginateError: Error, Equatable {
    /// An emergency number: never placed through the PBX.
    case emergency
    case notSignedIn
    case api(statusCode: Int)
    /// The PBX gave up on the call; `detail` is its reason, when it has one.
    case failed(detail: String?)
    case expired
    case timedOut
    /// The status answer has no `status`, or one this app does not know.
    case unknownStatus
    /// The PBX refused to report on the call (401, 403 or 404).
    case statusRejected(statusCode: Int)
    /// The status could not be read, repeatedly.
    case lostContact
    case other

    /// A failed status poll: 401, 403 and 404 are final.
    public static func fromStatusPoll(_ error: Error) -> OriginateError? {
        if let known = error as? OriginateError { return known }
        if case PbxApiClient.ApiError.httpError(let code, _) = error, [401, 403, 404].contains(code) {
            return .statusRejected(statusCode: code)
        }
        if let session = error as? PbxSessionError, case .notSignedIn = session { return .notSignedIn }
        return nil
    }

    public static func from(_ error: Error) -> OriginateError {
        if let known = error as? OriginateError { return known }
        if let session = error as? PbxSessionError, case .notSignedIn = session { return .notSignedIn }
        if case PbxApiClient.ApiError.httpError(let code, _) = error { return .api(statusCode: code) }
        return .other
    }
}
