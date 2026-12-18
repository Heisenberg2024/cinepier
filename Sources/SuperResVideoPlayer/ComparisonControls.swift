import SwiftUI

struct ComparisonPicker: View {
    let model: PlayerViewModel

    var body: some View {
        Picker("Compare", selection: Binding(
            get: { model.compareMode }, set: { model.compareMode = $0 }
        )) {
            Text("Enhanced").tag(ComparisonMode.enhanced)
            Text("Original").tag(ComparisonMode.original)
            Text("Left / Right").tag(ComparisonMode.leftRight)
            Text("Top / Bottom").tag(ComparisonMode.topBottom)
        }
        .disabled(!model.isLoaded)
        .help("Drag the divider to compare the same frame before and after image enhancement and scaling. Motion stays in sync.")
    }
}

struct ComparisonOverlay: View {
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
            Rectangle()
                .frame(width: vertical ? 1 : fit.width, height: vertical ? fit.height : 1)
            Image(systemName: vertical ? "arrow.left.and.right" : "arrow.up.and.down")
                .font(.caption.bold())
                .frame(width: vertical ? 24 : 40, height: vertical ? 40 : 24)
                .background(.black.opacity(0.68), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.85)))
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.8), radius: 2)
        .frame(width: vertical ? 30 : fit.width, height: vertical ? fit.height : 30)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("Video comparison"))
            .onChanged { value in
                model.dividerPosition = PictureComparison.position(at: value.location, in: fit, mode: comparison.mode)
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Original picture share")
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
                badge("Original").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if comparison.mode.isSplit && length * (1 - comparison.position) > minimum {
                badge("Enhanced").frame(maxWidth: .infinity, maxHeight: .infinity,
                                         alignment: vertical ? .topTrailing : .bottomLeading)
            }
        }
        .padding(12)
        .frame(width: fit.width, height: fit.height)
        .position(x: fit.midX, y: fit.midY)
        .allowsHitTesting(false)
    }

    private func badge(_ name: LocalizedStringKey) -> some View {
        Text(name).font(.caption.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(.black.opacity(0.62), in: Capsule())
    }
}
