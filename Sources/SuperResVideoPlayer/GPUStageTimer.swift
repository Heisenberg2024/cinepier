import Foundation
import Metal

/// Optional, sparse GPU intervals on the same command buffer as playback.
/// MetalFX owns its encoders. Small blit passes mark the interval around
/// them. This includes marker overhead and dependencies, not GPU busy %.
final class GPUStageTimer: @unchecked Sendable {
    enum Stage { case interpolation, scaling }
    typealias Stamp = (cpu: UInt64, gpu: UInt64)

    private let device: MTLDevice
    private let samples: MTLCounterSampleBuffer
    private let marker: MTLBuffer
    private let lock = NSLock()
    private var inUse = false
    private var next = -Double.infinity

    init?(device: MTLDevice) {
        guard device.supportsCounterSampling(.atStageBoundary),
              let set = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue }),
              let marker = device.makeBuffer(length: 256, options: .storageModePrivate) else { return nil }
        let descriptor = MTLCounterSampleBufferDescriptor()
        descriptor.counterSet = set
        descriptor.storageMode = .shared
        descriptor.sampleCount = 2
        guard let samples = try? device.makeCounterSampleBuffer(descriptor: descriptor) else { return nil }
        self.device = device
        self.marker = marker
        self.samples = samples
    }

    private func mark(_ index: Int, on command: MTLCommandBuffer, texture: MTLTexture?) -> Bool {
        let pass = MTLBlitPassDescriptor()
        guard let attachment = pass.sampleBufferAttachments[0] else { return false }
        attachment.sampleBuffer = samples
        attachment.startOfEncoderSampleIndex = texture == nil ? index : MTLCounterDontSample
        attachment.endOfEncoderSampleIndex = texture == nil ? MTLCounterDontSample : index
        guard let encoder = command.makeBlitCommandEncoder(descriptor: pass) else { return false }
        // An empty trailing encoder can disappear, leaving a stale timestamp.
        // A blit independent of a compute pass can run in parallel with it.
        // Reading one pixel of its actual output establishes a dependency.
        if let texture {
            encoder.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                         sourceSize: .init(width: 1, height: 1, depth: 1), to: marker,
                         destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        } else {
            encoder.fill(buffer: marker, range: 0..<4, value: UInt8(index))
        }
        encoder.endEncoding()
        return true
    }

    /// Call only after committing to submit this frame. At most one sample
    /// is in flight, and only the completion callback returns the buffer.
    func begin(on command: MTLCommandBuffer, now: Double, input: MTLTexture? = nil) -> Stamp? {
        lock.lock()
        guard !inUse && now >= next else { lock.unlock(); return nil }
        inUse = true
        next = now + 0.23
        lock.unlock()
        let start = device.sampleTimestamps()
        guard mark(0, on: command, texture: input) else { release(); return nil }
        return start
    }

    func finish(_ start: Stamp, on command: MTLCommandBuffer, feedback: MotionFeedback, stage: Stage,
                output: MTLTexture? = nil) {
        let marked = mark(1, on: command, texture: output)
        command.onPlaybackCompletion { [self] buffer in
            defer { release() }
            guard marked, buffer.status == .completed else { return }
            let end = device.sampleTimestamps()
            guard let data = try? samples.resolveCounterRange(0..<2), data.count == 16 else { return }
            let duration = data.withUnsafeBytes { bytes in
                Self.seconds(start: start, end: end, first: bytes.loadUnaligned(as: UInt64.self),
                             last: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
            if let duration { feedback.record(stage, seconds: duration) }
        }
    }

    private func release() {
        lock.lock()
        inUse = false
        lock.unlock()
    }

    static func seconds(start: Stamp, end: Stamp, first: UInt64, last: UInt64) -> Double? {
        guard end.cpu > start.cpu, end.gpu > start.gpu, first > 0, last != .max,
              first >= start.gpu, first < last, last <= end.gpu else { return nil }
        let fraction = Double(last - first) / Double(end.gpu - start.gpu)
        return fraction * Double(end.cpu - start.cpu) / 1e9
    }
}
