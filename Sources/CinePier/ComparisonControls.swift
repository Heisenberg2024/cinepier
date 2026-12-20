import SwiftUI

struct ComparisonOverlay: View {
    @Environment(\.playerStrings) private var l10n
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        if let input = model.currentPicture?.input, model.comparison.mode != .enhanced {
            GeometryReader { proxy in
                let fit = VideoPresentation.rect(source: input, canvas: proxy.size)
                let comparison = model.comparison
                if !fit.isEmpty {
                    if comparison.mode.isSplit {
                        divider(in: fit, comparison: comparison)
                    }
                    badges(in: fit, comparison: comparison)
                }
            }
            .coordinateSpace(name: "Video comparison")
        }
    }

    private func divider(in fit: CGRect, comparison: PictureComparison) -> some View {
        let vertical = comparison.mode == .leftRight
        let x = vertical ? fit.minX + fit.width * comparison.position : fit.midX
        let y = vertical ? fit.midY : fit.minY + fit.height * comparison.position
        return ZStack {
            // Two contrasting edges stay visible over both bright and dark scenes.
            Rectangle()
                .fill(.primary)
                .frame(width: vertical ? 1 : fit.width, height: vertical ? fit.height : 1)
                .padding(vertical ? .horizontal : .vertical, 1)
                .background(Color.playerSurface.opacity(0.85))
            Image(systemName: vertical ? "arrow.left.and.right" : "arrow.up.and.down")
                .font(.caption.bold())
                .frame(width: vertical ? 24 : 40, height: vertical ? 40 : 24)
                .background(Color.playerSurface, in: Capsule())
                .overlay(Capsule().stroke(.primary.opacity(0.30)))
        }
        .foregroundStyle(.primary)
        .shadow(color: .black.opacity(0.25), radius: 2)
        .frame(width: vertical ? 30 : fit.width, height: vertical ? fit.height : 30)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("Video comparison"))
            .onChanged { value in
                model.dividerPosition = PictureComparison.position(at: value.location, in: fit, mode: comparison.mode)
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n("Original picture share"))
        .accessibilityValue(Text(comparison.position, format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : -0.05
            model.dividerPosition = PictureComparison(mode: comparison.mode, position: comparison.position + step).position
        }
        .position(x: x, y: y)
    }

    private func badges(in fit: CGRect, comparison: PictureComparison) -> some View {
        let vertical = comparison.mode == .leftRight
        let minimum = vertical ? 100.0 : 44.0
        let length = vertical ? fit.width : fit.height
        return ZStack {
            if !comparison.mode.isSplit || length * comparison.position > minimum {
                badge(l10n("Original")).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if comparison.mode.isSplit && length * (1 - comparison.position) > minimum {
                badge(l10n("Enhanced")).frame(maxWidth: .infinity, maxHeight: .infinity,
                                         alignment: vertical ? .topTrailing : .bottomLeading)
            }
        }
        .padding(12)
        .frame(width: fit.width, height: fit.height)
        .position(x: fit.midX, y: fit.midY)
        .allowsHitTesting(false)
    }

    private func badge(_ name: String) -> some View {
        Text(name).font(.caption.weight(.medium)).foregroundStyle(.primary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.playerSurface.opacity(0.96), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.18)))
    }
}
