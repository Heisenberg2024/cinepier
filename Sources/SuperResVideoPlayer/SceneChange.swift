import CoreVideo

/// A sparse RGB comparison before Vision. Use both spatial change and
/// histogram distance: a pan can move many pixels without changing the
/// palette, and two shots with the same luma may have different hues.
/// Only called from the Vision or export queue.
enum SceneChange {
    static func isCut(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(a), height = CVPixelBufferGetHeight(a)
        let format = CVPixelBufferGetPixelFormatType(a)
        guard width > 0, height > 0,
              width == CVPixelBufferGetWidth(b), height == CVPixelBufferGetHeight(b),
              format == CVPixelBufferGetPixelFormatType(b),
              format == kCVPixelFormatType_32BGRA || format == PipelineFormat.coreVideo else { return true }
        if a === b { return false }
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return true }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return true }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let first = CVPixelBufferGetBaseAddress(a),
              let second = CVPixelBufferGetBaseAddress(b) else { return true }
        let bytes = format == PipelineFormat.coreVideo ? 2 : 1
        let firstStride = CVPixelBufferGetBytesPerRow(a), secondStride = CVPixelBufferGetBytesPerRow(b)
        let columns = 40, rows = 24, count = columns * rows
        var histogram = [Int](repeating: 0, count: 64)
        var total = 0, changed = 0
        for row in 0..<rows {
            let y = (2 * row + 1) * height / (2 * rows)
            let p = first.advanced(by: firstStride * y).assumingMemoryBound(to: UInt8.self)
            let q = second.advanced(by: secondStride * y).assumingMemoryBound(to: UInt8.self)
            for column in 0..<columns {
                let x = (2 * column + 1) * width / (2 * columns)
                let i = x * 4 * bytes + bytes - 1
                let r = Int(p[i]), g = Int(p[i + bytes]), b = Int(p[i + 2 * bytes])
                let u = Int(q[i]), v = Int(q[i + bytes]), w = Int(q[i + 2 * bytes])
                histogram[(r >> 6) * 16 + (g >> 6) * 4 + (b >> 6)] += 1
                histogram[(u >> 6) * 16 + (v >> 6) * 4 + (w >> 6)] -= 1
                let d = abs(r - u) + abs(g - v) + abs(b - w)
                total += d
                if d > 108 { changed += 1 }
            }
        }
        guard changed * 100 >= 58 * count, total > 156 * count else { return false }
        let separation = histogram.reduce(0) { $0 + abs($1) }
        return separation > count || (changed * 100 >= 82 * count && total > 390 * count)
    }
}
