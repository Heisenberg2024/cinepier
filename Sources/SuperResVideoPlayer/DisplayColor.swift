import CoreGraphics
import Foundation
import Metal
import SuperResCore

enum HDRPreference: String, Sendable {
    case auto, sdr
}

/// Metadata describes nonlinear source RGB. The software VO has already
/// applied the YUV matrix and levels. Never apply either a second time.
struct VideoSignal: Equatable, Sendable {
    enum Transfer: Int, Sendable {
        case sRGB = 1, bt1886, gamma22, pq, hlg
        var hdr: Bool { self == .pq || self == .hlg }
    }

    enum Primaries: Sendable {
        case bt709, bt2020, displayP3, smpteC, ebu
        var wide: Bool { self == .bt2020 || self == .displayP3 }
    }

    let transfer: Transfer
    let primaries: Primaries

    init?(_ source: MPVPlayer.ColorInfo) {
        guard source.signalPreserved, source.range == "full" || source.range == "limited",
              let matrix = source.matrix,
              ["bt.709", "bt.601", "bt.2020-ncl", "rgb"].contains(matrix) else { return nil }
        switch source.gamma {
        case "pq": transfer = .pq
        case "hlg": transfer = .hlg
        case "bt.1886", "gamma2.4": transfer = .bt1886
        case "gamma2.2": transfer = .gamma22
        case "srgb": transfer = .sRGB
        default: return nil
        }
        guard source.isHDR == transfer.hdr else { return nil }
        switch source.primaries {
        case "bt.709": primaries = .bt709
        case "bt.2020": primaries = .bt2020
        case "display-p3": primaries = .displayP3
        case "bt.601-525": primaries = .smpteC
        case "bt.601-625": primaries = .ebu
        default: return nil
        }
    }
}

/// Layer configuration. Potential headroom controls the request. Current
/// headroom, which often starts at 1 before EDR is requested, controls pixels.
struct DisplayColor: Equatable, Sendable {
    enum Target: Sendable {
        case sRGB, displayP3, linearP3

        private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)
        private static let p3 = CGColorSpace(name: CGColorSpace.displayP3)
        private static let edr = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        var colorSpace: CGColorSpace? {
            switch self {
            case .sRGB: return Self.srgb
            case .displayP3: return Self.p3
            case .linearP3: return Self.edr
            }
        }

        var format: MTLPixelFormat { self == .linearP3 ? .rgba16Float : PipelineFormat.drawable }
        var space: CFString {
            switch self {
            case .sRGB: return CGColorSpace.sRGB
            case .displayP3: return CGColorSpace.displayP3
            case .linearP3: return CGColorSpace.extendedLinearDisplayP3
            }
        }
    }

    static let sdr = DisplayColor(target: .sRGB, headroom: 1)
    let target: Target
    let headroom: Double
    var description: String {
        switch target {
        case .sRGB: return "sRGB · SDR 10-bit"
        case .displayP3: return "Display P3 · SDR 10-bit"
        case .linearP3:
            return String(format: "Linear P3 · FP16 · %.2f×", headroom)
        }
    }
    var extended: Bool { target == .linearP3 && headroom > 1.05 }

    static func resolve(source: MPVPlayer.ColorInfo?, highPrecision: Bool, preference: HDRPreference,
                        potential: Double, current: Double) -> DisplayColor {
        guard let source, let signal = VideoSignal(source) else { return .sdr }
        let eligible = signal.transfer.hdr && source.bitDepth >= 10 && highPrecision
        guard preference == .auto, eligible, potential.isFinite, potential > 1.05 else {
            return signal.primaries.wide ? DisplayColor(target: .displayP3, headroom: 1) : .sdr
        }
        let available = current.isFinite && current > 1.05 ? min(potential, current, 16) : 1
        // Round down only. Avoid redrawing the controls for tiny fluctuations.
        let level = floor(available * 64) / 64
        return DisplayColor(target: .linearP3, headroom: level > 1.05 ? level : 1)
    }
}

/// One instance per MTKView, even when SwiftUI briefly shares the renderer.
/// Only the AppKit thread changes the configuration. A drawable acquired
/// during a layer change or a callback for an old screen cannot publish.
final class SurfaceColorState: @unchecked Sendable {
    struct Input: Equatable, Sendable {
        let signal: VideoSignal?
        let edrEligible: Bool

        init(_ source: MPVPlayer.ColorInfo? = nil, highPrecision: Bool = false) {
            signal = source.flatMap(VideoSignal.init)
            edrEligible = signal?.transfer.hdr == true && highPrecision && (source?.bitDepth ?? 0) >= 10
        }
    }

    struct Snapshot: Equatable, Sendable {
        let input: Input
        let preference: HDRPreference
        let color: DisplayColor
        let revision: UInt64
        // Keep the timing window only while visible on the same screen.
        let visibilityID: UUID
        let screen: UInt32?
    }

    private let lock = NSLock()
    private var active: Snapshot?
    private var revision: UInt64 = 0
    private var visibilityID = UUID()
    private var presentedGeneration: UInt64?
    private var latestTime: Double = 0

    var snapshot: Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func isCurrent(_ value: Snapshot) -> Bool { snapshot == value }

    func invalidate() {
        _ = beginChange(interrupted: true)
    }

    private func beginChange(interrupted: Bool, screen: UInt32? = nil) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        // A second panel can have the same nominal refresh rate but a
        // different compositor delay. Retire the earlier timing samples
        // even if its last drawable is still awaiting presentation.
        if interrupted || active == nil || active?.screen != screen { visibilityID = UUID() }
        active = nil
        presentedGeneration = nil
        latestTime = 0
        revision &+= 1
        return revision
    }

    func replace(_ color: DisplayColor, input: Input = Input(), preference: HDRPreference = .auto,
                 screen: UInt32? = nil, apply: () -> Void) {
        let token = beginChange(interrupted: false, screen: screen)
        // AppKit property setters can cause reentrant layout. Never call
        // them while holding a lock needed by the render or callback queue.
        apply()
        lock.lock()
        if token == revision {
            active = Snapshot(input: input, preference: preference, color: color, revision: token,
                              visibilityID: visibilityID, screen: screen)
        }
        lock.unlock()
    }

    /// A first drawable can be presented before the source metadata
    /// delivery runs on main. Allow the next actual callback to re-confirm.
    func requestPresentation() {
        lock.lock()
        presentedGeneration = nil
        lock.unlock()
    }

    func record(_ snapshot: Snapshot, generation: UInt64, time: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active == snapshot, time.isFinite, time > latestTime else { return false }
        latestTime = time
        guard presentedGeneration != generation else { return false }
        presentedGeneration = generation
        return true
    }
}
