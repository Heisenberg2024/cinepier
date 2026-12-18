import CoreVideo
import Foundation
import SuperResCore

/// Accept a usable container rate immediately. Check once per media metrics
/// window for streams without a header rate or whose cadence changes.
/// mpv's short-window estimate can wobble around seeks and during drops.
struct SourceCadence {
    private var fps: Double?
    private var candidate = 0.0
    private var matches = 0
    private var drops: Int64?
    var interval: Double? { fps.map { 1 / $0 } }

    init(container: Double?) {
        if let container, (5...240).contains(container) { fps = container }
    }

    mutating func observe(fps measured: Double?, decoderDrops: Int64? = nil) {
        defer { drops = decoderDrops }
        guard decoderDrops == drops, let measured, (5...240).contains(measured),
              fps.map({ abs($0 - measured) > $0 * 0.02 }) ?? true else {
            matches = 0
            return
        }
        if matches == 0 || abs(candidate - measured) > measured * 0.01 {
            candidate = measured
            matches = 1
        } else {
            matches += 1
            candidate += (measured - candidate) / Double(matches)
            if matches >= 3 {
                fps = candidate
                matches = 0
            }
        }
    }
}

/// Guarded by MPVPlayer.stateLock. Keep the upcoming frame and two recent
/// inputs so a jittery callback cannot replace a frame just before vsync.
/// A redraw replaces an image, it never consumes a new timing slot.
struct PlaybackFrames {
    private var frames: [MPVPlayer.Frame] = []
    private var heldInput: UInt64?
    var latest: MPVPlayer.Frame? { frames.last }

    mutating func clear() {
        heldInput = nil
        frames.removeAll(keepingCapacity: true)
    }

    mutating func append(_ frame: MPVPlayer.Frame) {
        if let last = latest {
            if last.generation != frame.generation || frame.timeSeconds < last.timeSeconds {
                clear()
            } else if frame.inputSerial == last.inputSerial {
                frames.removeLast()
            }
        }
        if frames.count == 3 {
            // The decoder may finish more work after pause. Keep the
            // frozen picture and the two newest frames without growing.
            frames.remove(at: frames[0].inputSerial == heldInput ? 1 : 0)
        }
        frames.append(frame)
    }

    @discardableResult
    mutating func paused(at now: Double) -> MPVPlayer.Frame? {
        // Keep a pause independent of subsequent wall-clock progress.
        // A redraw updates the same input. A paused seek has a fresh
        // generation and can show its first image without a running clock.
        if let heldInput, let held = frames.first(where: { $0.inputSerial == heldInput }) {
            return held
        }
        let frame = frames.last(where: { $0.timeSeconds <= now }) ?? frames.first
        heldInput = frame?.inputSerial
        return frame
    }

    mutating func due(at now: Double, after input: UInt64, rate: Double, interpolating: Bool = false,
                      displayHz: Int = 120, scheduledSource: Bool = false) -> MPVPlayer.Frame? {
        heldInput = nil
        guard let last = frames.last(where: { $0.timeSeconds <= now }) else { return nil }
        // During interpolation the first slot of (last, upcoming) displays
        // *last*, which is already due. Admit the pair near a refresh
        // boundary so sub-millisecond jitter cannot consume its midpoint.
        // At matching source/display rates a source-only draw can instead
        // schedule the next picture for its exact future presentation time.
        let tolerance = scheduledSource ? MotionClock.scheduledLead : MotionClock.phaseTolerance
        if input != 0, let upcoming = frames.first(where: { $0.timeSeconds > now }),
           upcoming.timeSeconds - now <= tolerance,
           input == upcoming.inputSerial ||
               (input == last.inputSerial && (interpolating || (scheduledSource && upcoming.hasTarget))),
           upcoming.follows(last, rate: rate) {
            return upcoming
        }
        // Catch one missed pickup at most. After a stall, immediately
        // resynchronize to mpv instead of replaying the queue late.
        if input != 0, last.inputSerial == input &+ 2, let interval = last.nominalInterval,
           let next = frames.last(where: { $0.inputSerial == input &+ 1 }),
           Double(displayHz) * interval > rate * 1.0011,
           now - next.timeSeconds < interval * 1.5 / max(0.25, rate) {
            return next
        }
        return last
    }
}

extension MPVPlayer.Frame {
    func follows(_ earlier: MPVPlayer.Frame, rate: Double) -> Bool {
        let span = timeSeconds - earlier.timeSeconds
        guard generation == earlier.generation, !redraw,
              inputSerial == earlier.inputSerial &+ 1, span > 0, span < 0.5,
              CVPixelBufferGetWidth(pixelBuffer) == CVPixelBufferGetWidth(earlier.pixelBuffer),
              CVPixelBufferGetHeight(pixelBuffer) == CVPixelBufferGetHeight(earlier.pixelBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == CVPixelBufferGetPixelFormatType(earlier.pixelBuffer)
        else { return false }
        guard let nominalInterval else { return true }
        return (0.45...1.65).contains(span * rate / nominalInterval)
    }
}

/// Invoked on mpv's serial render queue after publication, without holding
/// the player's lock. The consumer may enqueue work but must never wait for it.
protocol FramePairReceiver: AnyObject {
    func receive(previous: MPVPlayer.Frame, current: MPVPlayer.Frame)
}
