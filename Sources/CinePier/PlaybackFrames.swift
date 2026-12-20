import CoreVideo
import Foundation
import CinePierCore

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

    /// Under pressure give up scheduling history before dropping a new
    /// source frame. Never discard the user's frozen picture.
    mutating func trim() {
        let newest = latest?.serial
        frames.removeAll { $0.serial != newest && $0.inputSerial != heldInput }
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
                      acceptEarlyPair: Bool = true, displayHz: Int = 120, scheduledSource: Bool = false,
                      lead: Double = 0) -> MPVPlayer.Frame? {
        heldInput = nil
        guard let last = frames.last(where: { $0.timeSeconds <= now }) else { return nil }
        // During interpolation the first slot of (last, upcoming) displays
        // *last*, which is already due. Admit the pair near a refresh
        // boundary so sub-millisecond jitter cannot consume its midpoint.
        // At matching source/display rates a source-only draw can instead
        // schedule the next picture for its exact future presentation time.
        let tolerance = scheduledSource ? MotionClock.scheduledLead : MotionClock.phaseTolerance
        if input != 0, let upcoming = frames.first(where: { $0.timeSeconds > now }),
           upcoming.follows(last, rate: rate) {
            let trusted = upcoming.hasTarget && last.hasTarget
            let advance = trusted && lead.isFinite ? min(DisplayTiming.maximumLead, max(0, lead)) : 0
            let remaining = upcoming.timeSeconds - now
            // Losing the estimate must not rewind an already scheduled input.
            if input == upcoming.inputSerial,
               remaining <= tolerance + (trusted ? DisplayTiming.maximumLead : 0) { return upcoming }
            // A pending midpoint can veto lookahead, but must not veto
            // recovery when both newer pictures are already due.
            if input == last.inputSerial, remaining <= tolerance + advance,
               (interpolating && acceptEarlyPair) || (scheduledSource && upcoming.hasTarget) { return upcoming }
        }
        // Never replay a backlog. At most, show the immediate predecessor
        // of the newest due frame, and only with a spare refresh.
        if input != 0, last.inputSerial > input,
           (2...3).contains(last.inputSerial - input), let interval = last.nominalInterval,
           Double(displayHz) * interval > rate * 1.0011,
           let prior = frames.last(where: { $0.inputSerial == last.inputSerial - 1 }) {
            let span = interval / max(0.25, rate)
            let age = now - prior.timeSeconds
            if prior.inputSerial == input + 1, age < 1.5 * span { return prior }

            // Interpolation offsets audio by one source interval. After a
            // short stall on a fast source, trade one synthetic slot for
            // that original, with a hard age limit of 33.3 ms. Require
            // two refreshes per input, allowing the usual NTSC tolerance.
            if interpolating, span <= 1.0 / 47, span * Double(displayHz) * 1.0011 >= 2,
               age < min(2 * span, 1.0 / 30), prior.hasTarget, last.hasTarget,
               prior.nominalInterval == interval, !prior.redraw, last.follows(prior, rate: rate) {
                return prior
            }
        }
        return last
    }
}

extension MPVPlayer.Frame {
    func follows(_ earlier: MPVPlayer.Frame, rate: Double) -> Bool {
        let span = timeSeconds - earlier.timeSeconds
        guard generation == earlier.generation, color == earlier.color, !redraw,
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
