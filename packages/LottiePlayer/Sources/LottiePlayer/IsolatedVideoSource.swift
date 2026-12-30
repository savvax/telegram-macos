import Foundation
#if canImport(MacVideoPixels) && !LOOM_PORTABLE
import MacVideoPixels
#endif
import MediaDecodeXPC
import ColorPalette

final class IsolatedMediaCallback {
    private let lock = NSLock()
    private var callback: (() -> Void)?

    func set(_ callback: (() -> Void)?) { lock.withLock { self.callback = callback } }
    func notify() { lock.withLock { callback }?() }
}

public final class IsolatedVideoSource {
    public let filterFrames = ContentFilterVideoFrames()
    public let info: MediaDecodeInfo
    public let framerate: Int
    private let stream: MediaDecodeStream
    private let buffer: MediaDecodePrefetch<MediaDecodeVideoFrame, MediaDecodeTimestamp?>
    private let availability = IsolatedMediaCallback()

    private init(stream: MediaDecodeStream, first: MediaDecodeVideoFrame, capacity: Int) {
        self.stream = stream
        self.info = stream.info
        self.framerate = Int(stream.info.frameRate)
        let availability = self.availability
        var initial: MediaDecodeVideoFrame? = first
        self.buffer = MediaDecodePrefetch(capacity: capacity, read: { completion in
            if let first = initial {
                initial = nil
                completion(.success(first))
                availability.notify()
            } else {
                stream.read { result in
                    switch result {
                    case let .success(.video(frame)): completion(.success(frame))
                    case .success(nil): completion(.success(nil))
                    case .success(.audio): completion(.failure(.invalidReply))
                    case let .failure(error): completion(.failure(error))
                    }
                    availability.notify()
                }
            }
        }, seek: { time, completion in
            stream.seek(toTimestamp: time) { accepted in
                completion(accepted)
                if !accepted {
                    availability.notify()
                }
            }
        })
        self.buffer.start()
    }

    deinit {
        availability.set(nil)
        buffer.close()
        stream.close()
    }

    public func setOnAvailable(_ callback: (() -> Void)?) {
        availability.set(callback)
    }

    public static func openAndWait(path: String) -> IsolatedVideoSource? {
        openAndWait(data: Data(), path: path, timeout: 10, isCancelled: { false })
    }

    static func openAndWait(data: Data, path: String?, timeout: Double, isCancelled: @escaping () -> Bool) -> IsolatedVideoSource? {
        let cancellation = MediaDecodeOpenCancellation(), ready = DispatchSemaphore(value: 0)
        var opened: IsolatedVideoSource?
        open(data: data, path: path, cancellation: cancellation, isCancelled: { cancellation.isCancelled || isCancelled() }) { source in
            opened = source
            ready.signal()
        }
        guard ready.wait(timeout: .now() + timeout) == .success, let opened else {
            cancellation.cancel()
            return nil
        }
        return opened
    }

    public static func open(data: Data = Data(), path: String? = nil, hardware: Bool = false, capacity: Int = 1, patience: Double = 10, cancellation: MediaDecodeOpenCancellation? = nil, isCancelled: @escaping () -> Bool = { false }, completion: @escaping (IsolatedVideoSource?) -> Void) {
        func makeInput() -> (any MediaDecodeInputSource, Int64, String)? {
            if let path, !path.isEmpty { return IsolatedMediaFileInput(path: path, cancellation: cancellation).map { ($0, $0.size, $0.identity) } }
            return IsolatedMediaDataInput(data: data).map { ($0, $0.size, $0.identity) }
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async {
            guard !isCancelled(), let (input, size, identity) = makeInput() else { return completion(nil) }
            let deadline = DispatchTime.now() + patience
            var busy = MediaDecodeBackoff(initial: 0.01, maximum: 0.2)
            func attempt() {
                guard !isCancelled() else { completion(nil); return }
                MediaDecodeClient.shared.open(input: input, size: size, identity: identity, audio: false, hardware: hardware, ignoreEditList: false, prefetchVideo: false, cancellation: cancellation) { result in
                    if case .failure(.busy) = result, !isCancelled(), DispatchTime.now() < deadline {
                        queue.asyncAfter(deadline: .now() + busy.next()) { attempt() }
                        return
                    }
                    guard case let .success(stream) = result else { completion(nil); return }
                    guard !isCancelled() else { stream.close(); completion(nil); return }
                    func readFirst() {
                        stream.read { result in
                            if case .failure(.busy) = result, !isCancelled(), DispatchTime.now() < deadline {
                                queue.asyncAfter(deadline: .now() + busy.next()) { readFirst() }
                                return
                            }
                            guard !isCancelled(), case let .success(.video(first)) = result else { stream.close(); completion(nil); return }
                            completion(IsolatedVideoSource(stream: stream, first: first, capacity: capacity))
                        }
                    }
                    readFirst()
                }
            }
            attempt()
        }
    }

    public func takeFrame(loop: Bool = true) -> MediaDecodePrefetched<MediaDecodeVideoFrame> {
        let value = buffer.take()
        if loop, case .end = value { buffer.seek(to: MediaDecodeTimestamp.zero) }
        return value
    }

    public func seek(toTimestamp time: MediaDecodeTimestamp?) {
        buffer.seek(to: time)
    }

    public func readFrame(maxPts: MediaDecodeTimestamp?) -> (MediaTrackFrame?, CGFloat, CGFloat, Bool, Bool) {
        let taken = takeFrame()
        var shown: MediaTrackFrame?, hasEnded = false, hasFailed = false
        switch taken {
        case let .value(frame):
            let offset = maxPts.flatMap { maximum in frame.presentationTimestamp.map { $0 < maximum } == true ? maximum : nil } ?? .zero
            shown = isolatedMediaTrackFrame(frame, offset: offset, filterFrames: filterFrames)
        case .end: hasEnded = true
        case .failed: hasFailed = true
        case .waiting: break
        }
        return (shown, CGFloat(info.rotationRadians), CGFloat(info.sampleAspectRatio), hasEnded, hasFailed)
    }

    public func readLoopFrame(state: IsolatedVideoLoopState) -> (IsolatedVideoFrame?, CGFloat, CGFloat, Bool, Bool) {
        let result = readFrame(maxPts: state.maxPts)
        return (result.0.map(IsolatedVideoFrame.init), result.1, result.2, result.3, result.4)
    }
}

public struct IsolatedVideoFrame {
    public let trackFrame: MediaTrackFrame
    fileprivate let timing: MediaDecodeVideoSampleTiming
    public var endSeconds: Double { timing.endSeconds }

    public init(_ trackFrame: MediaTrackFrame) {
        self.trackFrame = trackFrame
        self.timing = MediaDecodeVideoSampleTiming(trackFrame.sampleBuffer)
    }

    public func isEarlier(than other: IsolatedVideoFrame) -> Bool {
        guard let position = timing.position else { return false }
        return other.timing.position.map { position < $0 } ?? true
    }
}

public struct IsolatedVideoLoopState {
    private var minPts: MediaDecodeTimestamp?
    fileprivate var maxPts: MediaDecodeTimestamp?

    public init() {}

    public mutating func reset() {
        minPts = nil
        maxPts = nil
    }

    public mutating func record(_ frame: IsolatedVideoFrame) {
        guard let position = frame.timing.position, let duration = frame.timing.duration,
              minPts.map({ $0 < position }) ?? true else { return }
        minPts = position.adding(duration)?.adding(duration)
    }

    public mutating func advanceLoop() {
        maxPts = minPts
        minPts = nil
    }
}

public func isolatedMediaTrackFrame(_ frame: MediaDecodeVideoFrame, offset: MediaDecodeTimestamp = .zero, filterFrames: ContentFilterVideoFrames?) -> MediaTrackFrame? {
    guard let source = frame.pixels.native else { return nil }
    let imageBuffer = filterFrames?.filtered(source, filter: ContentFilter.current) ?? source
    return frame.displaySample(pixelBuffer: imageBuffer, offset: offset).map {
        MediaTrackFrame(type: .video, sampleBuffer: $0, resetDecoder: false, decoded: true)
    }
}
