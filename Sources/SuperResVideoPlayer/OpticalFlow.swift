import Vision
import VideoToolbox
import CoreVideo
import Metal
import Foundation
import QuartzCore
import SuperResCore

/// Per-worker running cost, in host seconds. Discard queued requests
/// unlikely to finish, but let a fresh pair probe for recovery. A single
/// slow request cannot push the estimate beyond a source interval.
struct FlowCost {
    private var seconds: Double?
    mutating func record(_ duration: Double) {
        guard duration.isFinite, duration > 0 else { return }
        let bounded = min(0.05, duration)
        seconds = seconds.map { $0 * 0.75 + bounded * 0.25 } ?? bounded
    }

    func canStart(wait: Double, remaining: Double, span: Double) -> Bool {
        guard remaining > 0 else { return false }
        guard let seconds, wait >= 0.001, span.isFinite, span > 0 else { return true }
        return remaining >= min(span * 0.85, seconds * 0.90)
    }
}

/// Vision produces forward displacement in motion-field pixels. Consumers
/// rescale to source pixels and convert direction at the point of use.
/// Only the serial worker touches the downsampled images and Metal bindings.
final class OpticalFlowEstimator {
    typealias Flow = (motionTexture: MTLTexture, flowBuffer: CVPixelBuffer, previousTime: Double, currentTime: Double)

    enum Status { case ready, cut, expired, failed }

    struct Outcome {
        let serial: UInt64
        let status: Status
        let flow: Flow?
    }

    struct Measurements {
        var attempts = 0, replaced = 0, expired = 0, failed = 0, cuts = 0, late = 0
        var computed = 0, waitSeconds = 0.0, computeSeconds = 0.0
        var requests: Int { attempts + replaced }
        var missed: Int { replaced + expired + failed }
    }

    /// Immutable configuration for the producer. Retired feeds cannot submit
    /// to a new epoch even if mpv already acquired the weak receiver.
    final class Feed: FramePairReceiver {
        weak var estimator: OpticalFlowEstimator?
        let epoch: UInt64
        let generation: UInt64
        let plan: MotionPlan
        let rate: Double
        let edge: Int
        let light: Bool
        private let tickLock = NSLock()
        private var tick: Double?

        func observeTick(_ now: Double) {
            tickLock.lock()
            tick = now
            tickLock.unlock()
        }

        fileprivate init(_ estimator: OpticalFlowEstimator, epoch: UInt64, generation: UInt64,
                         plan: MotionPlan, rate: Double, load: Int) {
            self.estimator = estimator
            self.epoch = epoch
            self.generation = generation
            self.plan = plan
            self.rate = rate
            self.edge = plan.flowEdge(load: load)
            self.light = load >= 2 || (load > 0 && plan.sourceFPS >= 47)
        }

        func receive(previous: MPVPlayer.Frame, current: MPVPlayer.Frame) {
            guard generation == current.generation, plan.enabled, current.follows(previous, rate: rate) else { return }
            let span = current.timeSeconds - previous.timeSeconds
            tickLock.lock()
            let anchor = tick
            tickLock.unlock()
            let steps = plan.predictedSteps(at: previous.inputSerial, span: span, target: current.timeSeconds, tick: anchor)
            guard steps > 1 else { return }
            estimator?.requestFlow(previous: previous.pixelBuffer, current: current.pixelBuffer,
                                   previousTime: previous.timeSeconds, currentTime: current.timeSeconds,
                                   serial: current.serial, deadline: current.timeSeconds + span,
                                   firstSlot: current.timeSeconds + span / Double(steps),
                                   edge: edge, epoch: epoch, previousSerial: previous.serial, light: light)
        }
    }

    private struct Job {
        let previous: CVPixelBuffer
        let current: CVPixelBuffer
        let previousTime: Double
        let currentTime: Double
        let previousSerial: UInt64?
        let serial: UInt64
        let epoch: UInt64
        let submitted: Double
        let firstSlot: Double
        let deadline: Double
        let edge: Int
        let light: Bool
    }

    private let textures: PlaybackTextures
    private let queue: DispatchQueue
    private let inputs = MotionInputs()
    private var cost = FlowCost() // worker queue only
    private var costEpoch: UInt64?

    // One running request, one replaceable pending request. Up to three
    // outcomes cover the display window including one prefetched frame.
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private var scheduled = false
    private var releaseRequested = false
    private var pending: Job?
    private var results: [Outcome] = []
    private var measurements = Measurements()

    init(device: MTLDevice, targetQueue: DispatchQueue? = nil) {
        textures = PlaybackTextures(device: device)
        queue = DispatchQueue(label: "SuperResVideoPlayer.OpticalFlow", qos: .userInitiated,
                              autoreleaseFrequency: .workItem, target: targetQueue)
    }

    func makeFeed(generation media: UInt64, plan: MotionPlan, rate: Double, load: Int) -> Feed {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Feed(self, epoch: generation, generation: media, plan: plan, rate: rate,
                    load: load)
    }

    func reset(releaseBuffers: Bool = false) {
        stateLock.lock()
        defer { stateLock.unlock() }
        generation &+= 1
        pending = nil
        results.removeAll(keepingCapacity: true)
        measurements = Measurements()
        if releaseBuffers {
            releaseRequested = true
            scheduleLocked()
        }
    }

    var latestResult: Flow? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return results.last?.flow
    }

    func outcome(serial: UInt64) -> Outcome? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return results.last { $0.serial == serial }
    }

    func takeMeasurements() -> Measurements {
        stateLock.lock()
        defer { stateLock.unlock() }
        let value = measurements
        measurements = Measurements()
        return value
    }

    func afterPending(_ completion: @escaping @Sendable () -> Void) {
        queue.async(execute: completion)
    }

    func requestFlow(previous: CVPixelBuffer, current: CVPixelBuffer, previousTime: Double, currentTime: Double,
                     highRate: Bool = false, serial: UInt64 = 0, deadline: Double = .infinity,
                     firstSlot: Double = .infinity, edge: Int? = nil, epoch: UInt64? = nil,
                     previousSerial: UInt64? = nil, light: Bool = false) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let epoch, generation != epoch { return }
        if pending != nil { measurements.replaced += 1 }
        pending = Job(previous: previous, current: current, previousTime: previousTime, currentTime: currentTime,
                      previousSerial: previousSerial, serial: serial, epoch: generation,
                      submitted: CACurrentMediaTime(), firstSlot: firstSlot, deadline: deadline,
                      edge: edge ?? (highRate ? 640 : 960), light: light)
        scheduleLocked()
    }

    private func scheduleLocked() {
        guard !scheduled else { return }
        scheduled = true
        queue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        while true {
            stateLock.lock()
            let clear = releaseRequested
            releaseRequested = false
            let next = pending
            pending = nil
            if next == nil { scheduled = false }
            stateLock.unlock()
            if clear { inputs.clear(); textures.removeAll() }
            guard let job = next else { return }
            autoreleasepool {
                let start = CACurrentMediaTime()
                if costEpoch != job.epoch {
                    cost = FlowCost()
                    costEpoch = job.epoch
                }
                let admitted = cost.canStart(wait: start - job.submitted, remaining: job.deadline - start,
                                             span: job.currentTime - job.previousTime)
                var result = admitted ? compute(job) : Outcome(serial: job.serial, status: .expired, flow: nil)
                let end = CACurrentMediaTime()
                if result.status == .ready {
                    cost.record(end - start)
                }
                if end >= job.deadline && result.status == .ready {
                    result = Outcome(serial: job.serial, status: .expired, flow: nil)
                }
                stateLock.lock()
                defer { stateLock.unlock() }
                guard job.epoch == generation else { return }
                measurements.attempts += 1
                measurements.waitSeconds += start - job.submitted
                if admitted && result.status != .cut {
                    measurements.computed += 1
                    measurements.computeSeconds += end - start
                }
                switch result.status {
                case .ready: if end > job.firstSlot { measurements.late += 1 }
                case .cut: measurements.cuts += 1
                case .expired: measurements.expired += 1
                case .failed: measurements.failed += 1
                }
                if results.count == 3 { results.removeFirst() }
                results.append(result)
            }
        }
    }

    private func compute(_ job: Job) -> Outcome {
        func skip(_ status: Status) -> Outcome { Outcome(serial: job.serial, status: status, flow: nil) }
        guard CACurrentMediaTime() < job.deadline else { return skip(.expired) }
        let (from, to) = inputs.pair(previous: job.previous, current: job.current, previousTime: job.previousTime,
                                     currentTime: job.currentTime, epoch: job.epoch, maximumEdge: job.edge,
                                     previousSerial: job.previousSerial, serial: job.serial)
        guard !SceneChange.isCut(from, to) else { return skip(.cut) }
        guard CACurrentMediaTime() < job.deadline else { return skip(.expired) }
        // If pixel transfer failed, never launch a full 4K request on the
        // realtime queue. The next pair is free to retry the conversion.
        guard max(CVPixelBufferGetWidth(to), CVPixelBufferGetHeight(to)) <= job.edge else { return skip(.failed) }
        let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: to, options: [:])
        if VNGenerateOpticalFlowRequest.supportedRevisions.contains(VNGenerateOpticalFlowRequestRevision1) {
            request.revision = VNGenerateOpticalFlowRequestRevision1
        }
        request.computationAccuracy = job.light ? .low : .medium
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        do {
            try VNImageRequestHandler(cvPixelBuffer: from, options: [:]).perform([request])
            guard let buffer = request.results?.first?.pixelBuffer,
                  let texture = textures.texture(for: buffer, format: .rg32Float) else { return skip(.failed) }
            return Outcome(serial: job.serial, status: .ready, flow: (texture, buffer, job.previousTime, job.currentTime))
        } catch {
            return skip(.failed)
        }
    }
}

/// Queue-confined. Reduce only the two images fed to Vision. The color
/// textures used by MetalFX, the warp and the rest of playback stay native.
/// Reusing the preceding result saves one conversion on consecutive pairs.
private final class MotionInputs {
    private let transfer: VTPixelTransferSession?
    private var first: CVPixelBuffer?
    private var second: CVPixelBuffer?
    private var stamp: (epoch: UInt64, time: Double, serial: UInt64)?

    init() {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        transfer = session
    }

    func clear() {
        stamp = nil
        first = nil
        second = nil
    }

    func pair(previous: CVPixelBuffer, current: CVPixelBuffer, previousTime: Double,
              currentTime: Double, epoch: UInt64, maximumEdge: Int,
              previousSerial: UInt64?, serial: UInt64) -> (CVPixelBuffer, CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(current), height = CVPixelBufferGetHeight(current)
        guard let transfer, width == CVPixelBufferGetWidth(previous), height == CVPixelBufferGetHeight(previous),
              width > 0, height > 0 else { stamp = nil; return (previous, current) }
        // On M3 Max a 1080p RGBA16 pair took ~23 ms. Converting to
        // 960x540 BGRA and computing flow took ~9 ms in the same probe.
        // At 60 fps the midpoint arrives after ~8 ms. The 640x360
        // probe preserved a 12-pixel displacement more accurately than
        // 512x288 at similar latency. Use the nominal rate to avoid
        // reallocating on irregular network arrivals.
        let scale = min(1, Double(maximumEdge) / Double(max(width, height)))
        let w = max(1, Int((Double(width) * scale).rounded()))
        let h = max(1, Int((Double(height) * scale).rounded()))
        if scale == 1 && CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA {
            stamp = nil
            return (previous, current)
        }
        let resized = first.map { CVPixelBufferGetWidth($0) != w || CVPixelBufferGetHeight($0) != h } ?? true
        if resized || second == nil {
            stamp = nil
            first = makeBuffer(width: w, height: h)
            second = makeBuffer(width: w, height: h)
        }
        let reuse = stamp?.epoch == epoch && stamp?.time == previousTime
            && (previousSerial == nil || previousSerial == stamp?.serial)
        stamp = nil
        if reuse { swap(&first, &second) }
        guard let first, let second,
              reuse || VTPixelTransferSessionTransferImage(transfer, from: previous, to: first) == noErr,
              VTPixelTransferSessionTransferImage(transfer, from: current, to: second) == noErr else {
            // Keep the existing native-input path on unsupported conversions.
            return (previous, current)
        }
        stamp = (epoch, currentTime, serial)
        return (first, second)
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
}
