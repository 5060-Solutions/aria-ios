import XCTest
@testable import AriaSoftphone

final class CaptureBufferTests: XCTestCase {

    func testCapIsOneHundredMillisecondsAtTheCodecRate() {
        XCTAssertEqual(CaptureBuffer.maxSamples(sampleRate: 8_000), 800)
        XCTAssertEqual(CaptureBuffer.maxSamples(sampleRate: 16_000), 1_600)
        XCTAssertEqual(CaptureBuffer.maxSamples(sampleRate: 48_000), 4_800)
    }

    /// The mic delivers 52 frames a second while the core's send loop reads
    /// 50: the surplus piles up, and the cap is what keeps it from turning
    /// into seconds of delay. Buffered audio must stay at or under 100 ms the
    /// whole call, and every read once audio has arrived must get a full
    /// frame.
    func testMicFasterThanSendLoopStaysUnderOneHundredMilliseconds() {
        for rate in [8_000.0, 16_000.0] {
            let frame = Int(rate / 50) // 20 ms
            let cap = Int(rate * 0.1)
            var buffer = CaptureBuffer()
            var maxBuffered = 0
            var emptyReads = 0
            var nextSample: Int16 = 0

            // 60 s of call, in time order: a tap every 1/52 s, a read every
            // 1/50 s.
            let duration = 60.0
            var tapTime = 0.0
            var readTime = 0.01 // the first read lands after the first tap
            while readTime < duration {
                if tapTime <= readTime {
                    let chunk = (0..<frame).map { _ -> Int16 in
                        defer { nextSample &+= 1 }
                        return nextSample
                    }
                    buffer.append(contentsOf: chunk, sampleRate: rate)
                    maxBuffered = max(maxBuffered, buffer.count)
                    tapTime += 1.0 / 52
                } else {
                    if buffer.take(frame).isEmpty { emptyReads += 1 }
                    maxBuffered = max(maxBuffered, buffer.count)
                    readTime += 1.0 / 50
                }
            }

            XCTAssertLessThanOrEqual(maxBuffered, cap, "at \(Int(rate)) Hz")
            XCTAssertLessThanOrEqual(Double(maxBuffered) / rate, 0.1, "at \(Int(rate)) Hz")
            XCTAssertEqual(emptyReads, 0, "at \(Int(rate)) Hz")
        }
    }

    /// Past the cap the oldest audio goes; what the core reads next is the
    /// most recent 100 ms, in order.
    func testDropsOldestSamplesPastTheCap() {
        var buffer = CaptureBuffer()
        buffer.append(contentsOf: (0..<1_000).map { Int16($0) }, sampleRate: 8_000)
        XCTAssertEqual(buffer.count, 800)
        XCTAssertEqual(buffer.take(160), (200..<360).map { Int16($0) })
        XCTAssertEqual(buffer.count, 640)
    }

    func testShortBufferReturnsNothingAndKeepsItsSamples() {
        var buffer = CaptureBuffer()
        buffer.append(contentsOf: [Int16](repeating: 1, count: 100), sampleRate: 8_000)
        XCTAssertEqual(buffer.take(160), [])
        XCTAssertEqual(buffer.count, 100)
        buffer.removeAll()
        XCTAssertEqual(buffer.count, 0)
    }
}
