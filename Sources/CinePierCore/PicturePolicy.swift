import Foundation
import CoreGraphics

public struct PixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public init(_ width: Int, _ height: Int) { self.width = width; self.height = height }
    public var valid: Bool { VideoMath.canAllocatePlaybackFrame(width: width, height: height) }

    static let fourK = PixelSize(3840, 2160)
    static let fiveK = PixelSize(5120, 2880)

    func fit(in bounds: PixelSize) -> Double {
        min(Double(bounds.width) / Double(width), Double(bounds.height) / Double(height))
    }

    /// Resolution presets describe a bounding box, rotated for portrait video.
    func oriented(like source: PixelSize) -> PixelSize {
        source.width >= source.height ? self : PixelSize(height, width)
    }

    /// Keep existing 2× passes (including Neural) within mpv's pixel budget.
    /// Larger ratios are reserved for targets within the 5K bounding box.
    /// Returning nil leaves final aspect-fit scaling to the presentation pass.
    public func upscaled(by factor: Double) -> PixelSize? {
        guard valid, width >= 2, height >= 2, factor.isFinite, factor > 1,
              factor <= 2 || factor <= fit(in: PixelSize.fiveK.oriented(like: self)),
              Double(max(width, height)) * factor <= Double(VideoMath.maxTextureDimension) else { return nil }
        let result = VideoMath.upscaledDimensions(inputWidth: width, inputHeight: height, requestedFactor: factor)
        let target = PixelSize(result.width, result.height)
        guard target.valid, target.width > width, target.height > height else { return nil }
        return target
    }
}

/// Captured on the AppKit thread. Fullscreen targets native panel pixels.
/// A window also respects the drawable and current bounds during live resize.
public struct DisplayGeometry: Equatable, Sendable {
    public let screen: PixelSize?
    public let points: CGSize
    public let backing: Double
    public let fullScreen: Bool
    public let maximumFPS: Int

    public init(screen: PixelSize? = nil, points: CGSize = .zero, backing: Double = 1,
                fullScreen: Bool = false, maximumFPS: Int = 0) {
        self.screen = screen
        self.points = points
        self.backing = backing
        self.fullScreen = fullScreen
        self.maximumFPS = maximumFPS
    }

    public func canvas(drawable: PixelSize) -> PixelSize {
        var width = drawable.width, height = drawable.height
        if let screen, screen.width > 0, screen.height > 0 {
            if fullScreen, width > 0, height > 0 { return screen }
            width = min(width, screen.width)
            height = min(height, screen.height)
        }
        if backing.isFinite, backing > 0, points.width > 0, points.height > 0 {
            let w = (points.width * backing).rounded(), h = (points.height * backing).rounded()
            if let w = Int(exactly: w), let h = Int(exactly: h) {
                width = min(width, w)
                height = min(height, h)
            }
        }
        return PixelSize(width, height)
    }
}

public enum ImageMode: String, Codable, CaseIterable, Sendable {
    case off, auto, classic, neural, max
}

public enum ScaleMode: String, Codable, CaseIterable, Sendable {
    case off, auto, x13, x15, x2, fourK, fiveK

    public var factor: Double? {
        switch self {
        case .auto, .fourK, .fiveK: return nil
        case .off: return 1
        case .x13: return 1.3
        case .x15: return 1.5
        case .x2: return 2
        }
    }

    public var target: PixelSize? {
        switch self {
        case .fourK: return .fourK
        case .fiveK: return .fiveK
        default: return nil
        }
    }
}

public struct PictureRequest: Equatable, Sendable {
    public var image: ImageMode
    public var scale: ScaleMode
    public var strength: Double

    public init(image: ImageMode, scale: ScaleMode, strength: Double) {
        self.image = image
        self.scale = scale
        self.strength = strength.isFinite ? min(1, max(0, strength)) : 0
    }

    public var automatic: Bool { image == .auto || scale == .auto }
}

/// The resolved realtime pipeline. Max is intentionally absent.
public struct PicturePlan: Equatable, Sendable {
    public enum Engine: String, Sendable { case off, classic, neural }
    public var engine: Engine
    public var strength: Double
    public var scale: Double
    public var lineArt: Bool

    public static let original = PicturePlan(engine: .off, strength: 0, scale: 1, lineArt: false)

    public func output(for input: PixelSize) -> PixelSize {
        input.upscaled(by: scale) ?? input
    }

    public static func resolve(_ request: PictureRequest, source: PixelSize, canvas: PixelSize,
                               fps: Double = 30, load: Int = 0, motionLoad: Int = 0,
                               metalFX: Bool = true, hdr: Bool = false, lineArt: Bool = false) -> PicturePlan {
        // Until mpv software RGB has a verified transfer function, never feed
        // HDR through an SDR reconstruction or perceptual spatial scaler.
        guard source.valid, !hdr else { return .original }
        let area = source.width * source.height
        let highRate = fps.isFinite && fps >= 47
        let uhd = area >= 5_500_000 || max(source.width, source.height) >= 3800
        let large = area > 1920 * 1080
        let fx2 = metalFX && source.upscaled(by: 2) != nil
        let low = area <= 1280 * 720
        let autoNeural = request.image == .auto && request.strength > 0 && fx2 && !low
            && !uhd && !lineArt && !(large && highRate)
        var result = PicturePlan.original
        if request.image != .off, request.strength > 0 {
            let lines = request.image == .auto && lineArt
            if request.image == .auto {
                if !uhd, load < 3 {
                    result.engine = autoNeural && load == 0 ? .neural : .classic
                    result.lineArt = lines
                    let limit = lines ? 0.40 : low ? 0.62 : large ? 0.44 : 0.66
                    result.strength = min(request.strength, load >= 2 ? 0.30 : limit)
                }
            } else {
                result.engine = request.image == .classic || !fx2 ? .classic : .neural
                result.strength = request.strength
            }
        }
        guard metalFX else { return result }
        let factor: Double
        if let fixed = request.scale.factor {
            factor = fixed
        } else if let target = request.scale.target {
            factor = source.fit(in: target.oriented(like: source))
        } else {
            guard canvas.width > 0, canvas.height > 0, load < 2, motionLoad < 3 else { return result }
            var fit = min(source.fit(in: canvas), source.fit(in: PixelSize.fiveK.oriented(like: source)))
            // Preserve the high-rate budget. Dropping Neural already frees
            // a 2x pass, so avoid rebuilding the scaler in that same window.
            if highRate && (uhd || large) { fit = min(fit, uhd ? 1 : 1.5) }
            if load == 1 && !autoNeural { fit = min(fit, uhd ? 1 : large ? 1.3 : 1.5) }
            // Release one tier from the actual fit, including fractional
            // targets between tiers. A reduction must never increase size.
            factor = motionLoad == 2 ? ([2.0, 1.5, 1.3].first { $0 < fit } ?? 1) : fit
        }
        if source.upscaled(by: factor) != nil { result.scale = factor }
        return result
    }
}

/// One observation per time window. Only include GPU buffers that processed a
/// new image. A cached presentation is not evidence of processing headroom.
public struct QualityLoad: Sendable {
    public enum Pressure: Int, Comparable, Sendable {
        case normal, elevated, serious, critical
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    public private(set) var level = 0
    private var expensive = 0, inexpensive = 0
    private var nextChange = -Double.infinity
    public init() {}

    public mutating func observe(now: Double, gpuMilliseconds: Double?, targetFPS: Double,
                                 missed: Int, pressure: Pressure, allowReduction: Bool = true) {
        if pressure.rawValue > level {
            level = pressure.rawValue
            nextChange = now + 3
            expensive = 0
            inexpensive = 0
            return
        }
        guard now >= nextChange else { return }
        let budget = 1000 / min(240, max(1, targetFPS))
        let measured = gpuMilliseconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let heavy = missed >= 2 || (measured.map { $0 > budget * 0.88 } ?? false)
        let light = missed == 0 && (measured.map { $0 < budget * 0.55 } ?? false)
        expensive = allowReduction && heavy ? min(2, expensive + 1) : 0
        inexpensive = light ? min(6, inexpensive + 1) : 0
        if expensive >= 2 && level < 3 {
            level += 1
        } else if inexpensive >= 6 && level > pressure.rawValue {
            level -= 1
        } else { return }
        expensive = 0
        inexpensive = 0
        nextChange = now + 3
    }
}

/// Filter transient requests from live resize, safe-area changes and display
/// moves. Manual selections and emergency fallbacks take effect on this draw.
public struct ScaleStabilizer: Sendable {
    private var active: Double?
    private var pending: Double?
    private var since: Double = 0
    public init() {}

    public mutating func choose(_ proposed: Double, at now: Double, immediate: Bool = false) -> Double {
        if active == nil || active == proposed || immediate {
            active = proposed
            pending = nil
        } else if pending != proposed {
            pending = proposed
            since = now
        } else if now - since >= 0.24 {
            active = proposed
            pending = nil
        }
        return active ?? proposed
    }
}
