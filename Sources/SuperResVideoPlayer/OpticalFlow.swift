import Vision
import VideoToolbox
import CoreVideo
import Metal
import Foundation

/// Estimates dense optical flow between two consecutive decoded video frames
/// using Vision's built-in optical flow request, and hands back a Metal
/// texture suitable for use as a MetalFX `motionTexture` (or for the custom
/// warp/blend fallback in `Shaders.metal`).
///
/// NOTE ON MOTION VECTOR CONVENTION: per Apple's documentation,
/// `VNGenerateOpticalFlowRequest` produces *forward* flow — the observation
/// describes, for each pixel `p` of the request handler's image (our
/// *previous* frame), the displacement to that content's location in the
/// targeted image (our *current* frame), i.e. `currentPosition ≈ p + flow(p)`.
/// MetalFX's temporal effects and the custom warp kernel both want the
/// *backward* convention (`previousPosition = p + flow(p)`), so consumers
/// negate and rescale to the color texture's pixel dimensions. The texture
/// stored here is the raw (forward) Vision output — negation happens at the
/// point of use, since this is a zero-copy wrap of Vision's own buffer.
final class OpticalFlowEstimator {

    private let textures: PlaybackTextures
    private let queue: DispatchQueue
    private let inputs = MotionInputs()

    /// `requestFlow` runs on `queue` (a background thread) but `latestResult`
    /// is read from `Renderer.draw(in:)`, which MTKView calls on its own
    /// render thread — not necessarily main. `latestResult` holds an
    /// `MTLTexture` reference, so an unsynchronized concurrent read/write
    /// here would be a real (if intermittent) ARC-related race, not just a
    /// style nit. `stateLock` guards both `_latestResult` and `_isComputing`.
    private let stateLock = NSLock()
    typealias Flow = (motionTexture: MTLTexture, flowBuffer: CVPixelBuffer, previousTime: Double, currentTime: Double)
    private var _latestResult: Flow?
    private var _isComputing = false
    private var generation: UInt64 = 0

    func reset(releaseBuffers: Bool = false) {
        stateLock.lock()
        generation &+= 1
        _latestResult = nil
        if releaseBuffers {
            // Drain on disable, close or replacement. A seek keeps the small images.
            queue.async { [weak self] in
                guard let self else { return }
                self.inputs.clear()
                self.textures.removeAll()
            }
        }
        stateLock.unlock()
    }

    /// Latest computed motion texture (rg32Float, one (dx, dy) pixel-space
    /// vector per motion-field pixel) plus the pair of source-frame timestamps it
    /// was computed from, so the renderer can tell whether it's still valid
    /// for the current previous/current pair. The backing `flowBuffer` is
    /// kept alongside the texture because `motionTexture` is a zero-copy
    /// wrap of Vision's own CVPixelBuffer — retaining the buffer for as long
    /// as the texture is in use keeps the underlying memory alive while the
    /// GPU samples it. Safe to read from any thread.
    var latestResult: Flow? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestResult
    }

    init(device: MTLDevice, targetQueue: DispatchQueue? = nil) {
        textures = PlaybackTextures(device: device)
        queue = DispatchQueue(label: "SuperResVideoPlayer.OpticalFlow", qos: .userInitiated,
                              autoreleaseFrequency: .workItem, target: targetQueue)
    }

    /// Kicks off an async optical flow computation for the given pair, if
    /// one isn't already running. Cheap to call every frame; it no-ops while
    /// a computation is in flight so the render loop never blocks on Vision.
    /// Callers should only invoke this when frame interpolation is actually
    /// enabled — Vision's optical flow is genuinely expensive (CPU/ANE), so
    /// running it unconditionally on every decoded frame would waste real
    /// work whenever interpolation is switched off.
    func requestFlow(previous: CVPixelBuffer, current: CVPixelBuffer, previousTime: Double, currentTime: Double,
                     highRate: Bool = false) {
        stateLock.lock()
        if _isComputing {
            stateLock.unlock()
            return
        }
        _isComputing = true
        let requestGeneration = generation
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            var result: Flow?
            defer {
                // Observing a new result must also mean the next pair
                // can be submitted. Never publish across a reset.
                self.stateLock.lock()
                if self.generation == requestGeneration { self._latestResult = result }
                self._isComputing = false
                self.stateLock.unlock()
            }

            let (from, to) = self.inputs.pair(previous: previous, current: current, previousTime: previousTime,
                                              currentTime: currentTime, epoch: requestGeneration,
                                              maximumEdge: highRate ? 640 : 960)
            let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: to, options: [:])
            // The newer ML revision can finish after the next source frame
            // even at 360p. Keep offline export independent of this deadline.
            if VNGenerateOpticalFlowRequest.supportedRevisions.contains(VNGenerateOpticalFlowRequestRevision1) {
                request.revision = VNGenerateOpticalFlowRequestRevision1
            }
            request.computationAccuracy = .medium
            request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float

            let handler = VNImageRequestHandler(cvPixelBuffer: from, options: [:])
            do {
                try handler.perform([request])
                guard let observation = request.results?.first else { return }
                let flowBuffer = observation.pixelBuffer
                if let texture = self.textures.texture(for: flowBuffer, format: .rg32Float) {
                    result = (texture, flowBuffer, previousTime, currentTime)
                }
            } catch {
                // Optical flow failed for this pair (e.g. Vision couldn't
                // find enough correspondence). The renderer falls back to
                // showing the nearest real frame when no valid flow exists,
                // so this is a soft failure — just skip this pair.
                print("SuperResVideoPlayer: optical flow failed: \(error)")
            }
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
    private var stamp: (epoch: UInt64, time: Double)?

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
              currentTime: Double, epoch: UInt64, maximumEdge: Int) -> (CVPixelBuffer, CVPixelBuffer) {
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
        stamp = nil
        if reuse { swap(&first, &second) }
        guard let first, let second,
              reuse || VTPixelTransferSessionTransferImage(transfer, from: previous, to: first) == noErr,
              VTPixelTransferSessionTransferImage(transfer, from: current, to: second) == noErr else {
            // Keep the existing native-input path on unsupported conversions.
            return (previous, current)
        }
        stamp = (epoch, currentTime)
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
