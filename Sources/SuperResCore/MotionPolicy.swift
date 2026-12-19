import Foundation

/// Convert a libmpv clock to the monotonic host clock. render.h specifies
/// microseconds. Some builds pass the internal nanosecond PTS unchanged.
/// Never wait for an untrusted or ambiguous time far from this update.
public enum MotionClock {
    /// Tolerance only for positioning an already delayed motion pair.
    /// At 120 Hz this is less than one fifth of a refresh period.
    public static let phaseTolerance = 0.0015
    // A source-only presentation can be scheduled at its target. Cover
    // the swing of two neighbouring callbacks (±0.9 ms in the phase
    // sweep) without changing the tolerance for delayed motion pairs.
    public static let scheduledLead = 0.0025

    public static func target(_ value: Int64, nowUS: Int64, host: Double) -> Double? {
        guard value > 0, nowUS >= 0, host.isFinite else { return nil }
        let now = Double(nowUS) / 1e6
        let us = Double(value) / 1e6 - now
        let ns = Double(value) / 1e9 - now
        let delta = abs(us) <= abs(ns) ? us : ns
        guard abs(delta) <= 0.5 else { return nil }
        return host + delta
    }
}

public enum MotionMode: String, Codable, Sendable, CaseIterable {
    case off, auto, x2, x3, fps48, fps60, fps90, fps120

    public var fps: Int? {
        switch self {
        case .fps48: return 48
        case .fps60: return 60
        case .fps90: return 90
        case .fps120: return 120
        default: return nil
        }
    }

    public init(multiplier: Int) {
        self = multiplier == 3 ? .x3 : multiplier == 2 ? .x2 : .off
    }
}

/// Playback has two independent limits: how often the view can draw and
/// how many distinct positions the motion pipeline can produce per pair.
/// These are rates of content, not estimates of physical presentation.
public struct MotionPlan: Equatable, Sendable {
    public static let renderLimit = 120
    public let sourceFPS: Double  // real frames / host second, including playback speed
    public let displayHz: Int
    public let ratio: Double
    public let supported: Bool
    public var targetFPS: Double { min(Double(displayHz), sourceFPS * ratio) }
    public var enabled: Bool { ratio > 1 }
    public var uniformMidpoints: Bool { ratio == 2 }

    public init(mode: MotionMode, nominalFPS: Double, playbackRate: Double = 1,
                displayHz: Int, load: Int = 0) {
        self.displayHz = min(Self.renderLimit, max(0, displayHz))
        let fps = nominalFPS * playbackRate
        guard nominalFPS.isFinite, (1...480).contains(nominalFPS),
              (0.25...4).contains(playbackRate), self.displayHz > 0 else {
            sourceFPS = 0
            ratio = 1
            supported = mode == .off
            return
        }
        sourceFPS = fps
        // Do not add a source interval of latency to fill a fractional
        // NTSC refresh sliver (e.g. 59.94 on 60). Frames 0.5 s apart
        // or more are deliberately never accepted as a motion pair.
        let limit = fps > 2 ? min(3, max(1, Double(self.displayHz) / fps)) : 1
        let ceiling = limit - floor(limit) <= limit * 0.0011 ? floor(limit) : limit
        let requested: Double
        switch mode {
        case .off: requested = 1
        case .auto: requested = min(2, ceiling)
        case .x2: requested = 2
        case .x3: requested = 3
        default:
            // Lock 23.976, 29.97 and 59.94 to their matching cadence.
            let r = Double(mode.fps ?? 0) / fps
            requested = abs(r - r.rounded()) <= r * 0.0011 ? r.rounded() : r
        }
        supported = mode == .off || (requested > 1 && requested <= ceiling + 1e-8)
        var factor = max(1, min(ceiling, requested))
        // First reduce the cost per pair. Only then shed synthetic slots.
        // Real frames always have priority.
        if load >= 3 { factor = 1 }
        else if load == 2 { factor = factor > 2 ? 2 : 1 + (factor - 1) / 2 }
        ratio = factor
    }

    /// Error diffusion keeps the cumulative schedule within one output of
    /// n * target / source. Each interval begins with its real input and
    /// contains zero, one, or two distinct motion-compensated phases.
    public func steps(at ordinal: UInt64) -> Int {
        Int(ratio) + extra(at: ordinal, fraction: ratio - floor(ratio))
    }

    private static let units: UInt64 = 1_000_000_000

    // Fixed point avoids losing a slot at an exact rational boundary.
    private func extra(at ordinal: UInt64, fraction: Double) -> Int {
        let base = Self.units
        let step = UInt64((min(1, max(0, fraction)) * Double(base)).rounded())
        return (ordinal % base) * step % base + step >= base ? 1 : 0
    }

    /// On a 100 Hz display with a 60 fps source some pairs have one
    /// refresh and some have two. To reach 90, allocate 30 phases among
    /// the 40 eligible pairs. At full display capacity use every slot.
    public func playbackSteps(at ordinal: UInt64, span: Double, firstElapsed: Double) -> Int {
        let base = floor(ratio)
        guard ratio > base, sourceFPS > 0, span.isFinite, span > 0, firstElapsed.isFinite else {
            return steps(at: ordinal)
        }
        let hz = Double(displayHz)
        let capacity = hz / sourceFPS - base
        guard capacity > 0, capacity < 1 - 1e-8 else { return steps(at: ordinal) }
        let elapsed = max(0, firstElapsed)
        guard (span - elapsed) * hz > base + 1e-7 else { return Int(base) }
        let units = Self.units
        let rate = UInt64((capacity * Double(units)).rounded())
        let offset = UInt64((min(1, elapsed * hz) * Double(units)).rounded())
        // The refresh count through the first draw minus the base
        // slots gives the ordinal of the eligible interval. Splitting
        // the product also keeps very large input serials safe.
        let eligible = (ordinal / units) * rate &+
            ((ordinal % units) * rate + offset) / units
        return Int(base) + extra(at: eligible, fraction: (ratio - base) / capacity)
    }

    /// The producer may be one frame ahead of the most recent draw.
    /// Permit a small jitter margin only for prefetch. The draw cursor
    /// makes the final decision from the actual first tick.
    public func predictedSteps(at ordinal: UInt64, span: Double, target: Double, tick: Double?) -> Int {
        let base = floor(ratio)
        guard ratio > base, sourceFPS > 0, displayHz > 0,
              Double(displayHz) / sourceFPS - base < 1 - 1e-8 else { return steps(at: ordinal) }
        let period = 1 / Double(displayHz)
        let bound = min(period, span - (base + 2e-7) * period)
        guard bound > 0 else { return Int(base) }
        var earliest = 0.0, latest = bound
        if let tick, target.isFinite, tick.isFinite, target > tick, target - tick < 0.25 {
            let distance = (target - tick) / period
            let lag = (ceil(distance - 1e-7) - distance) * period
            // A tick close to the pair boundary may fall on either side.
            let margin = 0.001
            earliest = period - lag < margin ? 0 : max(0, lag - margin)
            latest = min(bound, lag + margin)
            guard earliest <= latest else { return Int(base) }
        }
        // On intermediate displays that small uncertainty can change
        // the eligible ordinal by one. Prefetch if either ordinal needs
        // motion. Only the draw cursor can authorize actual synthesis.
        return max(playbackSteps(at: ordinal, span: span, firstElapsed: earliest),
                   playbackSteps(at: ordinal, span: span, firstElapsed: latest))
    }

    public func flowEdge(load: Int) -> Int {
        // 480 pixels incurred >1 source pixel of median displacement
        // error on the 4K motion probe, with negligible Vision time saved.
        return sourceFPS >= 47 || load > 0 ? 640 : 960
    }

    public func preferNative(source: PixelSize, load: Int) -> Bool {
        // Repeated history resets at UHD60 can encode a full native pass
        // AND a warm-up warp. Under pressure, spend the slot on Warp alone.
        let fastUHD = source.valid && sourceFPS >= 47 && source.width * source.height >= 5_500_000
        return uniformMidpoints && !(fastUHD && load > 0)
    }
}

/// One cursor per pair. The first opportunity belongs to the real input.
/// Never regress to a previous phase when a result expires, or issue work
/// to catch up with a deadline that has already passed.
public struct MotionCursor: Sendable {
    private var last: Double?
    private var steps: Int?
    public init() {}

    /// Hysteresis at a pair boundary. An early pickup is optional and
    /// must not displace the last viable phase of the preceding pair.
    public var canAdvanceEarly: Bool {
        guard let steps, let last else { return true }
        return last >= Double(steps - 1) / Double(steps)
    }

    public mutating func phase(elapsed: Double, span: Double, plan: MotionPlan,
                               ordinal: UInt64, ready: Bool) -> Double {
        let count = steps ?? plan.playbackSteps(at: ordinal, span: span, firstElapsed: elapsed)
        steps = count
        // A callback a fraction of a millisecond before the nominal
        // midpoint may be its last refresh opportunity. Never pull the
        // ending source frame forward or turn the first tick into motion.
        // Allow jitter on both the initial real tick and this one. The
        // window stays well under half the separation of adjacent phases.
        let margin = min(span / Double(count) * 0.35, 2 * MotionClock.phaseTolerance)
        // Do not jump over a phase that is already due. If a callback
        // itself arrived late, use its true phase without backfilling.
        let due = elapsed >= 0 && elapsed < span && Double(count) * elapsed / span >=
            ((last ?? 0) * Double(count)).rounded() + 1
        let adjusted = !due && elapsed >= 0 && elapsed < span
            ? min(span.nextDown, elapsed + margin) : elapsed
        return phase(elapsed: adjusted, span: span, steps: count, ready: ready)
    }

    public mutating func phase(elapsed: Double, span: Double, steps: Int, ready: Bool) -> Double {
        guard elapsed.isFinite, span.isFinite, span > 0, (1...3).contains(steps),
              elapsed < span else { last = 1; return 1 }
        let index = min(Double(steps - 1), floor(max(0, elapsed) / span * Double(steps)))
        let value = last != nil && ready ? index / Double(steps) : 0
        let result = max(last ?? 0, value)
        last = result
        return result
    }
}

/// Draw-thread policy. Observe once per one-second window, never once per
/// callback. A repeated draw does not count as evidence of spare GPU time.
public struct MotionBudget: Sendable {
    public private(set) var level = 0
    public private(set) var nativePaused = false
    private var heavy = 0
    private var light = 0
    private var changeAfter = -Double.infinity
    private var restoreFullAfter = -Double.infinity
    private var lastRestored = -Double.infinity
    private var recoveryDelay = 20.0
    public init() {}

    /// Multiple native attempts longer than the entire source interval
    /// can trap MetalFX in a warm-up → dropped pair → warm-up loop. Switch
    /// only the engine immediately. The usual recovery windows still apply.
    public mutating func deferNative(now: Double) {
        guard !nativePaused, now.isFinite else { return }
        nativePaused = true
        if level == 0 { change(to: 1, now: now) }
    }

    public mutating func observe(now: Double, gpuSeconds: Double?, targetFPS: Double, inputs: Int,
                                 missed: Int, requests: Int, late: Int, pressure: QualityLoad.Pressure) {
        guard now.isFinite else { return }
        if pressure.rawValue > level {
            change(to: pressure.rawValue, now: now)
            return
        }
        guard now >= changeAfter, inputs >= 4, targetFPS.isFinite, targetFPS > 0 else { return }
        let utilization = gpuSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 * targetFPS : nil }
        let lateRate = requests > 0 ? Double(late) / Double(requests) : 0
        let overload = missed >= 2 || (requests >= 4 && lateRate > 0.18) || (utilization ?? 0) > 0.90
        let spare = missed == 0 && lateRate < 0.05 && (utilization ?? 1) < 0.57
        heavy = overload ? min(2, heavy + 1) : 0
        light = spare ? min(5, light + 1) : 0
        if heavy >= 2 && level < 3 {
            change(to: level + 1, now: now)
        } else if light >= 5 && level > pressure.rawValue && (level > 1 || now >= restoreFullAfter) {
            change(to: level - 1, now: now)
        }
    }

    private mutating func change(to next: Int, now: Double) {
        if level == 0 && next > 0 {
            // A light fallback is not proof that the previous algorithm
            // now fits. Space out retries after repeated early overloads.
            recoveryDelay = now - lastRestored <= 10 ? min(160, recoveryDelay * 2) : 20
            restoreFullAfter = now + recoveryDelay
        }
        if next == 0 { lastRestored = now; nativePaused = false }
        level = next
        heavy = 0
        light = 0
        changeAfter = now + 3
    }
}
