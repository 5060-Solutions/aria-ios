import XCTest
@testable import AriaKit

final class OriginatePollingTests: XCTestCase {
    private typealias Status = PbxApiClient.OriginatedCallStatus
    private enum Step { case status(Status), error(Error) }

    private final class Script {
        var steps: [Step]
        var polls = 0
        init(_ steps: [Step]) { self.steps = steps }
        func next() throws -> Status {
            polls += 1
            let step = steps.count > 1 ? steps.removeFirst() : steps[0]
            switch step {
            case .status(let status): return status
            case .error(let error): throw error
            }
        }
    }

    private func run(_ steps: [Step]) async -> (OriginateProgress?, [OriginateProgress], Int) {
        let script = Script(steps)
        var updates: [OriginateProgress] = []
        let result = await OriginatePolling.follow(
            status: { try script.next() },
            sleeper: { _ in },
            onUpdate: { updates.append($0) }
        )
        return (result, updates, script.polls)
    }

    func testRingingThenConnected() async {
        let (result, updates, _) = await run([
            .status(Status(status: .ringing, detail: nil)),
            .status(Status(status: .connected, detail: nil)),
        ])
        XCTAssertEqual(updates, [.ringing])
        XCTAssertEqual(result, .connected)
    }

    func testFailedCarriesDetail() async {
        let (result, _, _) = await run([.status(Status(status: .failed, detail: "Busy"))])
        XCTAssertEqual(result, .failed(.failed(detail: "Busy")))
    }

    func testExpired() async {
        let (result, _, _) = await run([.status(Status(status: .expired, detail: nil))])
        XCTAssertEqual(result, .failed(.expired))
    }

    func testThreeTransientErrorsLoseContact() async {
        let (result, _, polls) = await run([.error(URLError(.notConnectedToInternet))])
        XCTAssertEqual(result, .failed(.lostContact))
        XCTAssertEqual(polls, OriginatePolling.maxPollFailures)
    }

    func testStatus404IsFinal() async {
        let (result, _, polls) = await run([.error(PbxApiClient.ApiError.httpError(statusCode: 404, message: ""))])
        XCTAssertEqual(result, .failed(.statusRejected(statusCode: 404)))
        XCTAssertEqual(polls, 1)
    }

    func testTimesOut() async {
        let (result, updates, polls) = await run([.status(Status(status: .pending, detail: nil))])
        XCTAssertEqual(result, .failed(.timedOut))
        XCTAssertEqual(polls, Int(OriginatePolling.timeout / OriginatePolling.pollInterval) + 1)
        XCTAssertEqual(updates.count, polls)
    }

    func testCanceledReturnsNil() async {
        let task = Task { () -> OriginateProgress? in
            // Cancel before the first poll is made.
            withUnsafeCurrentTask { $0?.cancel() }
            return await OriginatePolling.follow(
                status: { Status(status: .pending, detail: nil) },
                sleeper: { _ in },
                onUpdate: { _ in }
            )
        }
        let result = await task.value
        XCTAssertNil(result)
    }
}
