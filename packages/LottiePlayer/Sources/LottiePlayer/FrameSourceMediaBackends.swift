import ContentDigest
import Foundation
import ImageDecodeXPC
import LottieRenderCore
import MediaDecodeXPC
import PlatformServices

final class IsolatedMediaDataInput: MediaDecodeInputSource {
    private static let maximumRead = 512 * 1024
    private let data: Data
    let size: Int64
    let identity: String

    init?(data: Data) {
        guard !data.isEmpty else { return nil }
        (self.data, self.size, self.identity) = (data, Int64(data.count), "content:" + SHA256Digest.hexadecimal(SHA256Digest.hash(data)))
    }

    func read(_ offset: Int64, count: Int32, reply: @escaping (Data?) -> Void) {
        guard offset >= 0, offset <= size, count > 0, count <= Self.maximumRead else { return reply(nil) }
        let start = data.startIndex + Int(offset), length = min(Int(count), data.endIndex - start)
        reply(length == 0 ? Data() : data.subdata(in: start ..< start + length))
    }
}

final class IsolatedMediaFrameBackend: FrameSourceMediaBackend {
    private let stillQueue = OperationQueue()

    init() {
        stillQueue.qualityOfService = .userInitiated
        stillQueue.maxConcurrentOperationCount = ImageDecodeLimits.workerCount
    }

    func open(kind: FrameSourceKind, data: Data, path: String?,
              completion: @escaping (Result<FrameSourceMediaSession, FrameSourceBackendError>) -> Void) -> (() -> Void)? {
        let cancellation = MediaDecodeOpenCancellation()
        if kind == .stillImage, !data.isEmpty, data.count <= ImageDecodeLimits.maximumInputBytes {
            let pending = IsolatedMediaCallback()
            pending.set {
                let result = Self.decodeStill(data, isCancelled: { cancellation.isCancelled })
                if !cancellation.isCancelled { completion(result) }
            }
            stillQueue.addOperation { pending.notify() }
            return {
                cancellation.cancel()
                pending.set(nil)
            }
        }
        guard kind == .videoWebm else {
            completion(.failure(FrameSourceBackendError(.invalidRequest, retryable: false)))
            return nil
        }
        IsolatedVideoSource.open(data: data, path: path, cancellation: cancellation, isCancelled: { cancellation.isCancelled }) { source in
            guard !cancellation.isCancelled else { return }
            guard let source else { return completion(.failure(FrameSourceBackendError(.loadFailed, retryable: false))) }
            let width = Int32(source.info.width), height = Int32(source.info.height)
            guard LottieRenderLimits.isValidDimensions(width: width, height: height) else {
                return completion(.failure(FrameSourceBackendError(.invalidReply, retryable: false)))
            }
            let rate = Int32(min(60, source.framerate > 0 ? source.framerate : 30))
            func opened(_ frames: Int?) {
                guard !cancellation.isCancelled else { return }
                let info = FrameSourceInfo(width: width, height: height, frames: frames, rate: rate, tintable: false)
                completion(.success(IsolatedWebmFrameSession(source: source, info: info) {
                    IsolatedVideoSource.openAndWait(data: data, path: path, timeout: 5, isCancelled: $0)
                }))
            }
            let slots = source.info.durationTimescale > 0 ? (Double(source.info.durationValue) / Double(source.info.durationTimescale) * Double(rate)).rounded() : 0
            if slots >= 2 {
                opened(Int(min(Double(LottieRenderLimits.maximumFrameIndex), slots)))
            } else {
                DispatchQueue.global(qos: .userInitiated).async { opened(source.countSlots(rate: rate) { cancellation.isCancelled }) }
            }
        }
        return { cancellation.cancel() }
    }

    private static func decodeStill(_ data: Data, isCancelled: @escaping () -> Bool) -> Result<FrameSourceMediaSession, FrameSourceBackendError> {
        switch ImageDecodeClient.shared.decodeSynchronouslyWithStatus(data, isCancelled: isCancelled) {
        case let .success(result):
            guard let raster = result.raster, LottieRenderLimits.isValidDimensions(width: Int32(raster.width), height: Int32(raster.height)) else {
                return .failure(FrameSourceBackendError(.invalidReply, retryable: false))
            }
            let info = FrameSourceInfo(width: Int32(raster.width), height: Int32(raster.height), frames: 1, rate: 1, tintable: false)
            return .success(RemoteStillFrameSession(raster: raster, info: info))
        case .terminalFailure: return .failure(FrameSourceBackendError(.loadFailed, retryable: false))
        case .busy, .unavailable: return .failure(FrameSourceBackendError(.helperLost, retryable: true))
        }
    }
}

protocol WebmFrameProducer: AnyObject {
    func takeFrame(loop: Bool) -> MediaDecodePrefetched<MediaDecodeVideoFrame>
    func setOnAvailable(_ callback: (() -> Void)?)
    func seek(toTimestamp time: MediaDecodeTimestamp?)
}

extension IsolatedVideoSource: WebmFrameProducer {}

private struct WebmFrameSlots {
    private var start = 0.0, last = -1

    mutating func slot(of frame: MediaDecodeVideoFrame, rate: Int32) -> Int {
        let time = frame.pts.seconds
        if last < 0 { start = time }
        let nearest = ((time - start) * Double(rate)).rounded()
        let limit = Int(LottieRenderLimits.maximumFrameIndex) - 1
        last = min(limit, max(last + 1, nearest <= Double(limit) ? Int(max(0, nearest)) : 0))
        return last
    }
}

extension WebmFrameProducer {
    func countSlots(rate: Int32, isCancelled: () -> Bool) -> Int? {
        let deadline = DispatchTime.now() + 5
        var slots = WebmFrameSlots(), count = 0
        defer { seek(toTimestamp: .zero) }
        for _ in 0 ... 240 {
            switch nextFrame(isCancelled: { isCancelled() || .now() >= deadline }) {
            case let .value(frame): count = slots.slot(of: frame, rate: rate) + 1
            case .end: return count > 0 ? count : nil
            case .failed, .waiting: return nil
            }
        }
        return nil
    }

    func nextFrame(isCancelled: () -> Bool) -> MediaDecodePrefetched<MediaDecodeVideoFrame> {
        let deadline = DispatchTime.now() + 5.0
        while !isCancelled(), DispatchTime.now() < deadline {
            let sample = takeFrame(loop: false)
            guard case .waiting = sample else { return sample }
            let ready = DispatchSemaphore(value: 0)
            setOnAvailable { ready.signal() }
            defer { setOnAvailable(nil) }
            let retry = takeFrame(loop: false)
            guard case .waiting = retry else { return retry }
            _ = ready.wait(timeout: min(deadline, .now() + 0.05))
        }
        return .failed(.closed)
    }
}

final class IsolatedWebmFrameSession: FrameSourceMediaSession {
    let info: FrameSourceInfo
    private let queue = DispatchQueue(label: "org.telegram.FrameSource.webm", qos: .userInitiated), lock = NSLock()
    private let openAgain: (@escaping () -> Bool) -> WebmFrameProducer?
    private var source: WebmFrameProducer?, slots = WebmFrameSlots(), hasEnded = false, isBroken = false, knownFrames: Int?
    private var held: (slot: Int, frame: MediaDecodeVideoFrame)?, next: (slot: Int, frame: MediaDecodeVideoFrame)?

    init(source: WebmFrameProducer, info: FrameSourceInfo, openAgain: @escaping (@escaping () -> Bool) -> WebmFrameProducer?) {
        (self.source, self.info, self.openAgain) = (source, info, openAgain)
    }

    func close() {
        let existing = lock.withLock { () -> WebmFrameProducer? in
            defer { source = nil }
            return source
        }
        existing?.setOnAvailable(nil)
        queue.async { self.forget() }
    }

    private func forget() { (held, next, slots, hasEnded) = (nil, nil, WebmFrameSlots(), false) }

    func render(first: Int, count: Int, step: Int, width: Int32, height: Int32, bytesPerRow: Int32,
                completion: @escaping (Result<FrameSourceMediaBatch, FrameSourceBackendError>) -> Void) -> (() -> Void)? {
        let cancellation = MediaDecodeRequest()
        let isCancelled = { cancellation.isCancelled || self.lock.withLock { self.source == nil } }
        queue.async {
            self.decodeBatch(first: first, count: count, step: step, width: Int(width), height: Int(height),
                             bytesPerRow: Int(bytesPerRow), isCancelled: isCancelled, completion: completion)
        }
        return { cancellation.cancel() }
    }

    private func decodeBatch(first: Int, count: Int, step: Int, width: Int, height: Int, bytesPerRow: Int,
                             isCancelled: @escaping () -> Bool,
                             completion: @escaping (Result<FrameSourceMediaBatch, FrameSourceBackendError>) -> Void) {
        guard let frame = Int32(exactly: first), let length = Int32(exactly: count), let stride = Int32(exactly: step),
              LottieFrameBatch(frame: frame, count: length, step: stride, width: Int32(width), height: Int32(height), bytesPerRow: Int32(bytesPerRow)) != nil else {
            return completion(.failure(FrameSourceBackendError(.invalidRequest, retryable: false)))
        }
        guard var activeSource = lock.withLock({ source }), !isCancelled() else {
            return completion(.failure(FrameSourceBackendError(.helperLost, retryable: true)))
        }
        if let knownFrames, first >= knownFrames {
            return completion(.failure(FrameSourceBackendError(.invalidRequest, retryable: false)))
        }
        var reopened = false
        func reopen() -> Bool {
            guard !reopened, let replacement = openAgain(isCancelled), lock.withLock({ guard source != nil else { return false }
                source = replacement
                return true }) else { return false }
            (activeSource, reopened, isBroken) = (replacement, true, false)
            forget()
            return true
        }
        if isBroken, !reopen() { return completion(.failure(FrameSourceBackendError(.helperLost, retryable: true))) }
        if let held, first < held.slot {
            activeSource.seek(toTimestamp: .zero)
            forget()
        }
        let frameByteCount = height * bytesPerRow
        var output = Data(capacity: frameByteCount * count), collected = 0
        while collected < count && !isCancelled() {
            let slot = first + collected * step
            if let held, held.slot == slot || hasEnded || next.map({ $0.slot > slot }) == true {
                if let knownFrames, slot >= knownFrames { break }
                guard let bgra = held.frame.pixels.bgra(width: width, height: height, bytesPerRow: bytesPerRow, unpremultiply: false),
                      bgra.count == frameByteCount else {
                    return completion(.failure(FrameSourceBackendError(.invalidReply, retryable: false)))
                }
                output.append(bgra)
                collected += 1
                continue
            }
            if next != nil {
                (held, next) = (next, nil)
                continue
            }
            switch activeSource.nextFrame(isCancelled: isCancelled) {
            case let .value(frame):
                let taken = (slot: slots.slot(of: frame, rate: info.rate), frame: frame)
                if held != nil, taken.slot > slot { next = taken } else { held = taken }
            case .end:
                guard let held else { return completion(.failure(FrameSourceBackendError(.loadFailed, retryable: false))) }
                hasEnded = true
                if info.frames == nil { knownFrames = held.slot + 1 }
            case .waiting: continue
            case .failed:
                guard !isCancelled() else { return completion(.failure(FrameSourceBackendError(.helperLost, retryable: true))) }
                if reopen() { continue }
                isBroken = true
                return completion(.failure(FrameSourceBackendError(.helperLost, retryable: true)))
            }
        }
        guard !isCancelled() else { return completion(.failure(FrameSourceBackendError(.helperLost, retryable: true))) }
        guard collected > 0 else { return completion(.failure(FrameSourceBackendError(.invalidRequest, retryable: false))) }
        let isLast = collected < count || (info.frames ?? knownFrames).map { first + (collected - 1) * step + 1 >= $0 } == true
        completion(.success(FrameSourceMediaBatch(rowBytes: bytesPerRow, bytes: output, count: collected, isLast: isLast, discoveredFrames: knownFrames)))
    }
}

private final class RemoteStillFrameSession: FrameSourceMediaSession {
    let info: FrameSourceInfo
    private let lock = NSLock()
    private var raster: PlatformImage?
    init(raster: PlatformImage, info: FrameSourceInfo) { (self.raster, self.info) = (raster, info) }
    func close() { lock.withLock { raster = nil } }

    func render(first: Int, count: Int, step: Int, width: Int32, height: Int32, bytesPerRow: Int32,
                completion: @escaping (Result<FrameSourceMediaBatch, FrameSourceBackendError>) -> Void) -> (() -> Void)? {
        guard let image = lock.withLock({ raster }) else {
            completion(.failure(FrameSourceBackendError(.helperLost, retryable: true)))
            return nil
        }
        let w = Int(width), h = Int(height), row = Int(bytesPerRow)
        guard first == 0, count == 1, LottieRenderLimits.isValidFrame(width: width, height: height, bytesPerRow: bytesPerRow),
              let pixels = image.pixels(width: w, height: h, colorSpace: .sRGB),
              pixels.premultipliedRGBA.count == w * h * 4 else {
            completion(.failure(FrameSourceBackendError(.invalidReply, retryable: false)))
            return nil
        }
        let packed = ImageDecodeReply.swapRedAndBlue(pixels.premultipliedRGBA)
        var bgra = packed
        if row != w * 4 {
            bgra = Data(count: row * h)
            for y in 0 ..< h { bgra.replaceSubrange(y * row ..< y * row + w * 4, with: packed[y * w * 4 ..< (y + 1) * w * 4]) }
        }
        completion(.success(FrameSourceMediaBatch(rowBytes: row, bytes: bgra, count: 1, isLast: true, discoveredFrames: nil)))
        return nil
    }
}
