import Metal
import os
import Foundation
import CinePierCore

/// Sparse GPU sampling of texture variation. This is a signal for protecting
/// drawn edges, not semantic classification or a second model inference.
struct DetailProbe {
    private let pipeline: MTLComputePipelineState

    init?(device: MTLDevice, library: MTLLibrary) {
        guard let function = library.makeFunction(name: "sampleDetailKernel"),
              let state = try? device.makeComputePipelineState(function: function) else { return nil }
        pipeline = state
    }

    /// Each sample owns its two counters until completion. No synchronous
    /// texture reads, fences or reused storage across in-flight frames.
    func encode(_ texture: MTLTexture, on commands: MTLCommandBuffer) -> MTLBuffer? {
        guard let counts = pipeline.device.makeBuffer(length: 8, options: .storageModeShared),
              let encoder = commands.makeComputeCommandEncoder() else { return nil }
        counts.contents().storeBytes(of: UInt64(0), as: UInt64.self)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(counts, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: 64, height: 36, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 4, depth: 1))
        encoder.endEncoding()
        return counts
    }

    /// Only read from a successful command completion.
    static func isLineArt(_ sample: MTLBuffer) -> Bool {
        let total = 64.0 * 36
        let flat = Double(sample.contents().load(as: UInt32.self)) / total
        let edges = Double(sample.contents().load(fromByteOffset: 4, as: UInt32.self)) / total
        return flat > 0.62 && edges > 0.03 && flat + edges > 0.82
    }
}

/// An in-flight command can fail after a subsequent draw has already
/// selected a cached result. A completion only marks its generation. The
/// next draw replaces the token and discards potentially stale surfaces.
final class CommandHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false

    func markFailed() {
        lock.lock()
        failed = true
        lock.unlock()
    }

    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }
}

/// Draw owns the current generation. A Metal completion captures a value
/// copy containing that generation and the same lock-protected storage.
/// Reset retires all prior copies without publishing a new lock reference.
struct RenderFeedback: Sendable {
    struct Window: Sendable {
        fileprivate var gpuTotal = 0.0, count = 0
        var meanGPU: Double? { count > 0 ? gpuTotal / Double(count) : nil }
        fileprivate(set) var lineArt: Bool?
        fileprivate(set) var failed = false
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var window = Window()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var generation: UInt64 = 0

    mutating func reset() {
        generation = state.withLock {
            $0.generation &+= 1
            $0.window = Window()
            return $0.generation
        }
    }

    func record(milliseconds: Double, processed: Bool, lineArt: Bool?, success: Bool) {
        state.withLock { current in
            guard current.generation == generation else { return }
            guard success else { current.window.failed = true; return }
            if processed, milliseconds.isFinite, milliseconds > 0 {
                current.window.gpuTotal += milliseconds
                current.window.count += 1
            }
            if let lineArt { current.window.lineArt = lineArt }
        }
    }

    func take() -> Window {
        state.withLock { current in
            guard current.generation == generation else { return Window() }
            defer { current.window = Window() }
            return current.window
        }
    }
}

final class PicturePressure {
    private let lock = NSLock()
    private var memory: QualityLoad.Pressure = .normal
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                 queue: .global(qos: .utility))
    init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let data = self.source.data
            self.lock.lock()
            self.memory = data.contains(.critical) ? .critical : data.contains(.warning) ? .serious : .normal
            self.lock.unlock()
        }
        source.resume()
    }

    deinit { source.cancel() }

    func current(on device: MTLDevice) -> QualityLoad.Pressure {
        lock.lock()
        var result = memory
        lock.unlock()
        let budget = device.recommendedMaxWorkingSetSize
        if budget > 0 {
            let ratio = Double(device.currentAllocatedSize) / Double(budget)
            if ratio >= 0.9 { result = .critical }
            else if ratio >= 0.75 { result = max(result, .serious) }
        }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return result
        case .fair: return max(result, .elevated)
        case .serious: return max(result, .serious)
        case .critical: return .critical
        @unknown default: return result
        }
    }
}
