// Standalone RIFE feasibility probe. No model, weights or player code.
// Measures one RGBA16Float bilinear resample with a precomputed FP32 grid.
// The CPU reference uses align_corners=true and border padding.
// Build with xcrun swiftc -O script/verify-motion-grid.swift -o /tmp/grid-probe
import Foundation
import Metal

let kernel = """
#include <metal_stdlib>
using namespace metal;
kernel void sampleGrid(texture2d<half, access::sample> image [[texture(0)]],
                       texture2d<float, access::read> coordinates [[texture(1)]],
                       texture2d<half, access::write> output [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float2 extent(image.get_width() - 1, image.get_height() - 1);
    float2 center = 0.5f + (coordinates.read(gid).xy + 1.0f) * 0.5f * extent;
    output.write(image.sample(linear, center), gid);
}
"""

guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let function = try device.makeLibrary(source: kernel, options: nil).makeFunction(name: "sampleGrid")
else { fatalError("A Metal device with runtime compilation is required") }
let pipeline = try device.makeComputePipelineState(function: function)

func probe(width w: Int, height h: Int) {
    typealias Pixel = SIMD4<Float16>
    typealias Point = SIMD2<Float>
    let region = MTLRegionMake2D(0, 0, w, h)
    func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else { fatalError("Texture allocation failed") }
        return texture
    }
    let image = texture(.rgba16Float, .shaderRead)
    let grid = texture(.rg32Float, .shaderRead)
    let output = texture(.rgba16Float, .shaderWrite)
    let extent = Point(Float(w - 1), Float(h - 1))
    var pixels = [Pixel](repeating: .zero, count: w * h)
    var points = [Point](repeating: .zero, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let value = Float16(Float((37 * x + 13 * y) % 251) / 250)
            pixels[y * w + x] = Pixel(value, 1 - value, value, 1)
            // Move outward at all four borders. Fractional displacements
            // in the interior distinguish bilinear from nearest sampling.
            let dx: Float = x < w / 2 ? -2.25 : 4.75
            let dy: Float = y < h / 2 ? -1.5 : 2.5
            points[y * w + x] = 2 * Point(Float(x) + dx, Float(y) + dy) / extent - 1
        }
    }
    image.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * MemoryLayout<Pixel>.stride)
    grid.replace(region: region, mipmapLevel: 0, withBytes: points, bytesPerRow: w * MemoryLayout<Point>.stride)
    var samples = [Double]()
    for pass in 0..<23 {
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { fatalError("Encoder unavailable") }
        encoder.setComputePipelineState(pipeline)
        encoder.setTextures([image, grid, output], range: 0..<3)
        encoder.dispatchThreads(.init(width: w, height: h, depth: 1),
                                threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed)
        let elapsed = command.gpuEndTime - command.gpuStartTime
        if pass >= 3 && elapsed > 0 { samples.append(1000 * elapsed) }
    }
    var result = [Pixel](repeating: .zero, count: pixels.count)
    result.withUnsafeMutableBytes { bytes in
        output.getBytes(bytes.baseAddress!, bytesPerRow: w * MemoryLayout<Pixel>.stride, from: region, mipmapLevel: 0)
    }
    var peak: Float = 0, total = 0.0
    for (i, point) in points.enumerated() {
        let p = (point + 1) * 0.5 * extent
        let x = min(extent.x, max(0, p.x)), y = min(extent.y, max(0, p.y))
        let x0 = Int(x), x1 = min(w - 1, x0 + 1), y0 = Int(y), y1 = min(h - 1, y0 + 1)
        let dx = x - Float(x0), dy = y - Float(y0)
        func row(_ j: Int) -> Float {
            Float(pixels[j * w + x0].x) * (1 - dx) + Float(pixels[j * w + x1].x) * dx
        }
        let error = abs(Float(result[i].x) - (row(y0) * (1 - dy) + row(y1) * dy))
        precondition(error.isFinite)
        peak = max(peak, error)
        total += Double(error)
    }
    samples.sort()
    let middle = samples.count / 2
    let median = samples.isEmpty ? "N/A" :
        String(format: "%.4f", (samples[(samples.count - 1) / 2] + samples[middle]) * 0.5)
    print("\(w)x\(h) count=\(pixels.count) peak=\(peak) MAE=\(total / Double(pixels.count)) GPUms=\(median) samples=\(samples.count)")
    precondition(peak < 0.01, "Excessive sampling error")
}

for height in [1080, 2160] {
    autoreleasepool { probe(width: height * 16 / 9, height: height) }
}
