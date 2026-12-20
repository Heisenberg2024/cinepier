import CinePierCore

/// Saved intent. The renderer still resolves the actual, display-dependent
/// engine and scale for each frame. HDR output is independent of this choice.
enum QualityPreset: String, CaseIterable, Sendable {
    case original, auto, balanced, quality, smoothMotion, lowPower, custom

    var title: String {
        switch self {
        case .smoothMotion: return "Smooth Motion"
        case .lowPower: return "Low Power"
        default: return rawValue.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .original: return "film"
        case .auto: return "wand.and.stars"
        case .balanced: return "dial.medium"
        case .quality: return "sparkles"
        case .smoothMotion: return "forward.frame"
        case .lowPower: return "leaf"
        case .custom: return "slider.horizontal.3"
        }
    }

    var summary: String {
        switch self {
        case .original: return "Play without AI effects."
        case .auto: return "Adapt picture and motion to the video, display and available resources."
        case .balanced: return "Neural detail with automatic scaling and motion."
        case .quality: return "More detail with the original film cadence."
        case .smoothMotion: return "Prioritize motion by keeping the original resolution."
        case .lowPower: return "Light Classic processing without scaling or interpolation."
        case .custom: return "Manual changes are saved here automatically."
        }
    }

    struct Settings: Codable, Equatable {
        let image: ImageMode
        let strength: Double
        let scale: ScaleMode
        let motion: MotionMode
    }

    func settings(custom: Settings?, previousStrength: Double) -> Settings? {
        switch self {
        case .original: return .init(image: .off, strength: previousStrength, scale: .off, motion: .off)
        case .auto: return .init(image: .auto, strength: 0.65, scale: .auto, motion: .auto)
        case .balanced: return .init(image: .neural, strength: 0.75, scale: .auto, motion: .auto)
        // Let the existing policy cap UHD scaling on high-density displays.
        case .quality: return .init(image: .neural, strength: 0.90, scale: .auto, motion: .off)
        case .smoothMotion: return .init(image: .classic, strength: 0.45, scale: .off, motion: .auto)
        case .lowPower: return .init(image: .classic, strength: 0.30, scale: .off, motion: .off)
        case .custom: return custom
        }
    }
}
