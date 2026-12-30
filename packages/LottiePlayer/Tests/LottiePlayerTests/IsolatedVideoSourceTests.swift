import MediaDecodeXPC
import PlatformServices
import XCTest
@testable import LottiePlayer

final class IsolatedVideoSourceTests: XCTestCase {
    private let helpers = HeadlessIsolatedHelpers(), lock = NSLock()
    private let film = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".webm")
    private var commands: [MediaDecodeCommand.Kind] = []
    private var previous: PlatformServicing!

    override func setUpWithError() throws {
        previous = Platform.current
        Platform.install(Platform.headless(isolatedHelpers: helpers))
        try Data("a film".utf8).write(to: film)
    }

    override func tearDownWithError() throws {
        Platform.install(previous)
        try FileManager.default.removeItem(at: film)
    }

    private func count(_ kind: MediaDecodeCommand.Kind) -> Int { lock.withLock { commands.filter { $0 == kind }.count } }

    static func encoded(_ reply: MediaDecodeReply, _ buffer: MediaPlaneBuffer? = nil) -> Data {
        #if canImport(MacVideoPixels)
        return reply.data
        #else
        return MediaDecodeFrames.message(reply, buffer).data
        #endif
    }

    private func open(busy: Int, isCancelled: @escaping () -> Bool = { false }) {
        helpers.handle(IsolatedHelper.mediaDecode.name) { [self] request, answer in
            guard let kind = MediaDecodeCommand.Kind(request.operation) else { return answer(.failure(.malformedInput)) }
            lock.withLock { commands.append(kind) }
            switch kind {
            case .open: answer(.reply(Self.encoded(MediaDecodeReply(.opened, info: [64, 48, 0, 0, 1, 1, 0, Int64(bitPattern: 1.0.bitPattern)] + Array(repeating: 0, count: 8)))))
            case .read: answer(.reply(Self.encoded(MediaDecodeReply(count(.read) > busy ? .ended : .busy))))
            default: answer(.reply(Self.encoded(MediaDecodeReply(.done))))
            }
        }
        let answered = expectation(description: "answered")
        IsolatedVideoSource.open(path: film.path, isCancelled: isCancelled) { source in
            XCTAssertNil(source)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in count(.close) == 1 }, object: nil)
        wait(for: [closed], timeout: 5)
    }

    private final class Picture: PlatformVideoPixels {
        let width = 2, height = 2, value: UInt8
        init(value: UInt8) { self.value = value }
        func bgra(width: Int, height: Int, bytesPerRow: Int, unpremultiply: Bool) -> Data? { Data(repeating: value, count: height * bytesPerRow) }
    }

    private final class Producer: WebmFrameProducer {
        let released: XCTestExpectation?
        var gate: DispatchSemaphore?
        var read = 0, rewinds = 0, limit = Int.max, breaks = Int.max, times: [Double]?
        init(_ released: XCTestExpectation? = nil) { self.released = released }
        convenience init(_ times: [Double], breaks: Int = .max) {
            self.init()
            (self.times, limit, self.breaks) = (times, times.count, breaks)
        }
        deinit { if let released { XCTAssertEqual(rewinds, 0); released.fulfill() } }

        func takeFrame(loop: Bool) -> MediaDecodePrefetched<MediaDecodeVideoFrame> {
            XCTAssertFalse(loop)
            if let gate {
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
                return .failed(.closed)
            }
            read += 1
            if released != nil, read == 1 { return .waiting }
            if read > (released == nil ? limit : 2) { return .end }
            if read > breaks { return .failed(.closed) }
            let time = times.map { $0[read - 1] }.map { $0.isFinite ? MediaTime(value: Int64(($0 * 1000).rounded()), timescale: 1000) : MediaTime(value: $0.isNaN ? 0 : 1, timescale: 0) }
            return .value(MediaDecodeVideoFrame(pixels: Picture(value: time == nil ? 7 : UInt8(truncatingIfNeeded: read - 1)), pts: time ?? .zero, duration: .zero))
        }
        func setOnAvailable(_ callback: (() -> Void)?) {}
        func seek(toTimestamp time: MediaDecodeTimestamp?) {
            XCTAssertEqual(time, .zero)
            rewinds += 1
            if times != nil { read = 0 }
        }
    }

    private let info = FrameSourceInfo(width: 2, height: 2, frames: nil, rate: 30, tintable: false)

    func testDurationlessProbeStopsAtTheLimitAndRewinds() {
        let producer = Producer()
        XCTAssertNil(producer.countSlots(rate: 30) { false })
        XCTAssertEqual(producer.read, 241)
        XCTAssertEqual(producer.rewinds, 1)
        let short = Producer()
        short.limit = 30
        XCTAssertEqual(short.countSlots(rate: 30) { false }, 30)
        XCTAssertEqual(short.rewinds, 1)
    }

    private func pictures(_ session: IsolatedWebmFrameSession, _ first: Int, _ count: Int, step: Int = 1) -> (shown: [Int], isLast: Bool, discovered: Int?, failure: FrameSourceFailure?) {
        var bytes = Data(), isLast = false, discovered: Int?, failure: FrameSourceFailure?
        for start in stride(from: 0, to: count, by: 4) where failure == nil {
            let done = DispatchSemaphore(value: 0)
            _ = session.render(first: first + start * step, count: min(4, count - start), step: step, width: 2, height: 2, bytesPerRow: 8) {
                switch $0 {
                case let .success(batch):
                    bytes += batch.bytes
                    (isLast, discovered) = (batch.isLast, batch.discoveredFrames)
                case let .failure(error):
                    failure = error.reason
                    XCTAssertEqual(error.retryable, error.reason == .helperLost)
                }
                done.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        }
        let shown = stride(from: 0, to: bytes.count, by: 16).map { Int(bytes[$0]) }
        XCTAssertEqual(bytes, Data(shown.flatMap { Data(repeating: UInt8($0), count: 16) }))
        return (shown, isLast, discovered, failure)
    }

    private func session(_ producer: Producer, _ slots: Int?, rate: Int32 = 30, openAgain: @escaping () -> Producer? = { nil }) -> IsolatedWebmFrameSession {
        IsolatedWebmFrameSession(source: producer, info: FrameSourceInfo(width: 2, height: 2, frames: slots, rate: rate, tintable: false)) { _ in openAgain() }
    }

    func testEveryPictureIsShownAtItsTimeFromAnyStartAndAfterAFailure() {
        let odd: [([Double], [Int])] = [
            ([0, 1, 2, 6, 7], [0, 1, 2, 2, 2, 2, 3, 4, 4, 4, 4, 4]), ([30, 31, 32], [0, 1, 2, 2]), ([0, 0, 0], [0, 1, 2, 2]), ([2, 0, 1], [0, 1, 2, 2]),
            ([0, 3e10, 0], [0, 1, 2, 2]), ([-30, -28], [0, 0, 1, 1]), ([0, .nan, .infinity, -.infinity], [0, 1, 2, 3]), ([.nan, 5, 6], [0, 1, 2, 2]),
        ]
        var files: [(times: [Double], rate: Int32, shown: [Int])] = odd.map { file in (file.0.map { $0 / 30 }, 30, file.1) }
        for speed in [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60] {
            files.append(((0 ..< Int(speed * 3)).map { Double($0) / speed }, Int32(speed), Array(0 ..< Int(speed) * 3)))
        }
        for (times, rate, shown) in files {
            for step in 1 ... 2 {
                for first in stride(from: 0, to: shown.count, by: shown.count > 12 ? 50 : 1) {
                    let whole = Producer(times), session = session(whole, shown.count, rate: rate), slots = Array(stride(from: first, to: shown.count, by: step))
                    for _ in 0 ... 1 { XCTAssertEqual(pictures(session, first, slots.count, step: step).shown, slots.map { shown[$0] }, "\(times)") }
                    XCTAssertEqual(pictures(session, 0, 1).shown, [0])
                    let broken = self.session(Producer(times, breaks: first), shown.count, rate: rate) { Producer(times) }
                    XCTAssertEqual(pictures(broken, 0, shown.count).shown, shown, "\(times)")
                }
            }
        }
    }

    func testAnUnknownLengthIsCountedInPlacesAndLearnedAtTheEnd() {
        let producer = Producer([0, 1, 2, 6, 7].map { $0 / 30 }), unknown = session(producer, nil)
        XCTAssertEqual(producer.countSlots(rate: 30) { false }, 8)
        XCTAssertEqual(pictures(unknown, 5, 7).shown, [2, 3, 4])
        XCTAssertEqual(pictures(unknown, 0, 4).shown, [0, 1, 2, 2])
        XCTAssertEqual(Producer([0, 1e5, 1e5]).countSlots(rate: 1) { false }, 3)
        XCTAssertEqual(Producer([0, 99_999, 99_999]).countSlots(rate: 1) { false }, 100_000)
    }

    func testAFailureIsReportedAndEachRequestOpensTheFileOnce() {
        XCTAssertEqual(pictures(session(Producer([]), 4), 0, 4).failure, .loadFailed)
        let times = (0 ..< 6).map { Double($0) / 30 }
        var opened: [Producer] = [], breaks = 2
        let broken = session(Producer(times, breaks: 2), 8) {
            opened.append(Producer(times, breaks: breaks))
            return opened.last
        }
        for (asked, first) in [0, 1, 1, 4].enumerated() {
            XCTAssertEqual(pictures(broken, first, 3).failure, .helperLost)
            XCTAssertTrue(opened.count == asked + 1 && opened.allSatisfy { $0.read == 3 && $0.rewinds == 0 })
        }
        breaks = .max
        XCTAssertEqual(pictures(broken, 1, 7).shown, [1, 2, 3, 4, 5, 5, 5])
        XCTAssertEqual(opened.count, 5)
    }

    func testWaitingThenEndDoesNotLoopOrRetainTheProducer() {
        let released = expectation(description: "released")
        let session = IsolatedWebmFrameSession(source: Producer(released), info: info, openAgain: { _ in nil })
        let waited = pictures(session, 0, 1)
        XCTAssertTrue(waited.shown == [7] && !waited.isLast && waited.discovered == nil)
        XCTAssertEqual(pictures(session, 1, 1).failure, .invalidRequest)
        session.close()
        wait(for: [released], timeout: 5)
    }

    func testReopenRetriesBothRendersWhenClosingInterruptsTheSecond() {
        let broken = Producer(), queued = DispatchSemaphore(value: 0)
        broken.gate = queued
        let old = IsolatedWebmFrameSession(source: broken, info: info, openAgain: { _ in nil })
        var next: IsolatedWebmFrameSession?
        let replies = (0...1).map { expectation(description: "frame \($0)") }
        for index in replies.indices {
            _ = old.render(first: index, count: 1, step: 1, width: 2, height: 2, bytesPerRow: 8) { result in
                guard case let .failure(error) = result, error.reason == .helperLost, error.retryable else { return XCTFail() }
                if index == 0 {
                    old.close()
                    next = IsolatedWebmFrameSession(source: Producer(), info: self.info, openAgain: { _ in nil })
                }
                _ = next?.render(first: index, count: 1, step: 1, width: 2, height: 2, bytesPerRow: 8) { retry in
                    XCTAssertEqual(try? retry.get().bytes, Data(repeating: 7, count: 16))
                    replies[index].fulfill()
                }
            }
        }
        queued.signal()
        wait(for: replies, timeout: 5)
    }

    func testABusyHelperIsAskedForTheFirstPictureAgain() {
        open(busy: 5)
        XCTAssertEqual(count(.open), 1)
        XCTAssertGreaterThan(count(.read), 5)
    }

    func testACancelledOpenStopsAskingForTheFirstPicture() {
        open(busy: .max) { [self] in count(.read) > 3 }
        let asked = count(.read)
        XCTAssertGreaterThan(asked, 3)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(count(.read), asked)
    }
}
