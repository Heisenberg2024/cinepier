import CoreVideo
import Metal
import MetalFX
import os
import XCTest
@testable import SuperResVideoPlayer

/// A GPU completion alone cannot distinguish interpolation from a reset
/// that simply copies the second frame. Measure a known moving edge.
final class InterpolationPixelTests: XCTestCase {
    private let width = 960, height = 540, left = 240, shift = 24

    private func texture(_ device: MTLDevice, _ format: MTLPixelFormat,
                         divisor: Int = 1) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
            width: width / divisor, height: height / divisor, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func fill<T>(_ image: MTLTexture, _ values: [T]) {
        values.withUnsafeBytes { bytes in
            image.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                          withBytes: bytes.baseAddress!, bytesPerRow: bytes.count / image.height)
        }
    }

    private func stripe(_ device: MTLDevice, index: Int) throws -> MTLTexture {
        let color = try texture(device, .rgba16Unorm)
        let dark = SIMD4<UInt16>(1000, 1000, 1000, 65535)
        let white = SIMD4<UInt16>(62000, 62000, 62000, 65535)
        var row = [SIMD4<UInt16>](repeating: dark, count: width)
        let start = left + shift * index
        for i in start..<(start + 320) { row[i] = white }
        fill(color, Array(repeating: row, count: height).flatMap { $0 })
        return color
    }

    private func motion(_ device: MTLDevice, divisor: Int) throws -> MTLTexture {
        let image = try texture(device, .rg32Float, divisor: divisor)
        let velocity = SIMD2<Float>(Float(shift) / Float(divisor), 0)
        fill(image, [SIMD2<Float>](repeating: velocity, count: image.width * image.height))
        return image
    }

    private func check(_ image: MTLTexture, commands: MTLCommandBuffer, expected: Int) throws {
        let line = try XCTUnwrap(image.device.makeBuffer(length: width * 8, options: .storageModeShared))
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: height / 2, z: 0),
                  sourceSize: .init(width: width, height: 1, depth: 1), to: line, destinationOffset: 0,
                  destinationBytesPerRow: width * 8, destinationBytesPerImage: width * 8)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertEqual(commands.status, .completed)
        let row = line.contents().assumingMemoryBound(to: SIMD4<UInt16>.self)
        XCTAssertLessThan(row[expected - 4].x, 12_000)
        XCTAssertGreaterThan(row[expected + 4].x, 48_000)
        XCTAssertGreaterThan(row[expected + 316].x, 48_000)
        XCTAssertLessThan(row[expected + 324].x, 12_000)
    }

    func testDelayedMetalFXPreparationKeepsPlayingAndUsesOnlyTheLatestSize() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { throw XCTSkip("Requires MetalFX") }
        let library = Renderer.loadShaderLibrary(device: device)
        let clear = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "clearDepthKernel")))
        let commands = try XCTUnwrap(device.makeCommandQueue())
        let work = DispatchQueue(label: "test.interpolation.preparation")
        let gate = DispatchSemaphore(value: 0)
        work.async {
            if gate.wait(timeout: .now() + 8) == .timedOut { XCTFail("Draw waited for the preparation queue") }
        }
        defer { gate.signal() }
        let engine = FrameInterpolator(device: device, pixelFormat: .rgba16Unorm, preparationQueue: work)
        let flow = try motion(device, divisor: 1)
        var previous = try stripe(device, index: 0)
        let current = try stripe(device, index: 1)
        weak var retiredTexture: MTLTexture?
        weak var retiredEngine: FrameInterpolator?
        try autoreleasepool {
            let small = try texture(device, .rgba16Unorm, divisor: 2)
            let unused = FrameInterpolator(device: device, pixelFormat: .rgba16Unorm, preparationQueue: work)
            retiredTexture = small
            retiredEngine = unused
            for (item, image) in [(unused, small), (engine, small), (engine, previous), (engine, previous)] {
                let buffer = try XCTUnwrap(commands.makeCommandBuffer())
                let next = image === previous ? current : small
                XCTAssertNil(item.interpolate(previous: image, current: next, motionTexture: flow,
                                              deltaTime: 1.0 / 24, clearDepthPipeline: clear, commandBuffer: buffer))
                XCTAssertTrue(item.isSupported)
                XCTAssertEqual(item.encodedPasses, 0)
                XCTAssertNil(item.motionWidth)
                XCTAssertEqual(item.textureBytes, 0)
                // A fallback pass can still use this command buffer.
                let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
                blit.endEncoding()
                buffer.commit()
                buffer.waitUntilCompleted()
                XCTAssertEqual(buffer.status, .completed)
            }
        }
        XCTAssertNil(retiredEngine)
        XCTAssertNil(retiredTexture)
        gate.signal()
        work.sync {} // Test barrier only. Rendering never waits for the builder.

        for index in 1...4 {
            let next = try stripe(device, index: index)
            let buffer = try XCTUnwrap(commands.makeCommandBuffer())
            let middle = engine.interpolate(previous: previous, current: next, motionTexture: flow,
                                            serials: (UInt64(index - 1), UInt64(index)), deltaTime: 1.0 / 24,
                                            clearDepthPipeline: clear, commandBuffer: buffer)
            XCTAssertEqual(engine.motionWidth, width)
            XCTAssertEqual(engine.encodedPasses, UInt64(index))
            if index <= 2 {
                XCTAssertNil(middle)
                buffer.commit()
                buffer.waitUntilCompleted()
                XCTAssertEqual(buffer.status, .completed)
            } else {
                try check(try XCTUnwrap(middle), commands: buffer, expected: left + shift * index - shift / 2)
            }
            previous = next
        }
    }

    func testTemporaryNativeCreationFailureBacksOffAndReconsidersOtherSizes() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { throw XCTSkip("Requires MetalFX") }
        let library = Renderer.loadShaderLibrary(device: device)
        let clear = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "clearDepthKernel")))
        let commands = try XCTUnwrap(device.makeCommandQueue())
        let work = DispatchQueue(label: "test.interpolation.recovery")
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let engine = FrameInterpolator(device: device, pixelFormat: .rgba16Unorm, preparationQueue: work,
                                       createEffect: { descriptor, device in
            let count = attempts.withLock { $0 += 1; return $0 }
            return count == 1 ? nil : descriptor.makeFrameInterpolator(device: device)
        })
        let flow = try motion(device, divisor: 1)
        let a = try stripe(device, index: 0), b = try stripe(device, index: 1)
        let small = try texture(device, .rgba16Unorm, divisor: 2)
        func step(_ first: MTLTexture, _ second: MTLTexture) throws {
            let buffer = try XCTUnwrap(commands.makeCommandBuffer())
            XCTAssertNil(engine.interpolate(previous: first, current: second, motionTexture: flow,
                                            deltaTime: 1.0 / 24, clearDepthPipeline: clear, commandBuffer: buffer))
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            XCTAssertTrue(engine.isSupported)
        }
        try step(small, small)
        work.sync {}
        for _ in 0..<6 { try step(small, small) }
        work.sync {}
        XCTAssertEqual(attempts.withLock { $0 }, 1)
        XCTAssertEqual(engine.encodedPasses, 0)
        try step(a, b)
        work.sync {}
        try step(a, b)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(engine.motionWidth, width)
        XCTAssertEqual(engine.encodedPasses, 1)
    }

    func testMetalFXUsesContinuousHistoryAndDoesNotCountWarmup() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { throw XCTSkip("Requires MetalFX interpolation") }
        let library = Renderer.loadShaderLibrary(device: device)
        let clear = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "clearDepthKernel")))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let interpolator = FrameInterpolator(device: device, pixelFormat: .rgba16Unorm)
        for divisor in [1, 2, 4] {
            let flow = try motion(device, divisor: divisor)
            var previous = try stripe(device, index: 0)
            // Initial construction and a reset of an already active
            // interpolator have different pass-through intervals.
            let warmup = divisor == 1 ? 2 : 3
            for index in 1...8 {
                let current = try stripe(device, index: index)
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                let mid = interpolator.interpolate(previous: previous, current: current, motionTexture: flow,
                                                   serials: (UInt64(index - 1), UInt64(index)),
                                                   deltaTime: 1.0 / 24, clearDepthPipeline: clear, commandBuffer: commands)
                if index <= warmup {
                    XCTAssertNil(mid, "Warm-up outputs must go through the warp fallback")
                    commands.commit()
                    commands.waitUntilCompleted()
                    XCTAssertEqual(commands.status, .completed)
                } else {
                    try check(try XCTUnwrap(mid), commands: commands, expected: left + shift * index - shift / 2)
                }
                previous = current
            }
            // Same texture object, now recycled for an unrelated pair.
            let afterGap = try XCTUnwrap(queue.makeCommandBuffer())
            let stale = interpolator.interpolate(previous: previous,
                current: try stripe(device, index: 1), motionTexture: flow, serials: (40, 41), deltaTime: 1.0 / 24,
                clearDepthPipeline: clear, commandBuffer: afterGap)
            XCTAssertNil(stale)
            afterGap.commit()
            afterGap.waitUntilCompleted()
            XCTAssertEqual(afterGap.status, .completed)
        }
    }

    func testUHDNativeMotionGridPreservesFineMovingTextureAndCaption() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { throw XCTSkip("Requires MetalFX") }
        let library = Renderer.loadShaderLibrary(device: device)
        let clear = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "clearDepthKernel")))
        let protection = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "protectCaptionKernel")))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let width = 3840, height = 2160, edge = 640
        func image(_ format: MTLPixelFormat, factor: Int = 1) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width / factor,
                                                            height: height / factor, mipmapped: false)
            d.storageMode = .shared
            d.usage = .shaderRead
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        let inputs = try [image(.rgba16Unorm), image(.rgba16Unorm)]
        let motion = try image(.rg32Float, factor: 6)
        fill(motion, Array(repeating: SIMD2<Float>(4, 0), count: edge * 360))
        func value(_ x: Int) -> UInt16 {
            if (2050..<2310).contains(x) { return (2240..<2246).contains(x) ? 62000 : 1000 }
            var bits = UInt32((x + 1600) / 7)
            bits ^= bits >> 16
            bits &*= 0x7f4a7c15
            bits ^= bits >> 15
            return bits & 1 == 0 ? 1000 : 62000
        }
        func frame(_ index: Int) -> MTLTexture {
            let texture = inputs[index % 2]
            let row = (0..<width).map { x -> SIMD4<UInt16> in
                let code = value(x - index * 24)
                return SIMD4(code, code, code, 65535)
            }
            row.withUnsafeBytes { bytes in
                for y in 0..<height {
                    texture.replace(region: MTLRegionMake2D(0, y, width, 1), mipmapLevel: 0,
                                    withBytes: bytes.baseAddress!, bytesPerRow: bytes.count)
                }
            }
            let text = [SIMD4<UInt16>](repeating: .init(65535, 65535, 65535, 65535), count: 4 * 20)
            text.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(1200, 1800, 4, 20), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!, bytesPerRow: 32)
            }
            return texture
        }
        let interpolator = FrameInterpolator(device: device, pixelFormat: .rgba16Unorm)
        let buffer = try XCTUnwrap(device.makeBuffer(length: width * 16, options: .storageModeShared))
        var previous = frame(0)
        for index in 1...6 {
            let current = frame(index)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let mid = interpolator.interpolate(previous: previous, current: current, motionTexture: motion,
                                               serials: (UInt64(index - 1), UInt64(index)), deltaTime: 1 / 60,
                                               clearDepthPipeline: clear, captionPipeline: protection,
                                               compactMotion: true, commandBuffer: command)
            if let mid {
                let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
                for (line, y) in [height / 2, 1810].enumerated() {
                    blit.copy(from: mid, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: y, z: 0),
                              sourceSize: .init(width: width, height: 1, depth: 1), to: buffer,
                              destinationOffset: line * width * 8, destinationBytesPerRow: width * 8,
                              destinationBytesPerImage: width * 8)
                }
                blit.endEncoding()
            }
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            if index <= 2 { XCTAssertNil(mid); previous = current; continue }
            XCTAssertNotNil(mid)
            let row = buffer.contents().assumingMemoryBound(to: SIMD4<UInt16>.self)
            var error = 0
            for x in 1600..<3500 { error += abs(Int(row[x].x) - Int(value(x - index * 24 + 12))) }
            XCTAssertLessThan(error / 1900, 500)
            var bandError = 0
            for x in 1600..<3500 { bandError += abs(Int(row[width + x].x) - Int(value(x - index * 24 + 12))) }
            XCTAssertLessThan(bandError / 1900, 500, "Caption protection must not freeze moving detail in the same row")
            XCTAssertGreaterThan(row[width + 1202].x, 65000)
            XCTAssertGreaterThan(row[width + 2243 + index * 24 - 12].x, 56000)
            print("NATIVE 4K grid=\(interpolator.motionWidth ?? 0) MAE16=\(error / 1900) gpuMs=\((command.gpuEndTime - command.gpuStartTime)*1000)")
            previous = current
        }
    }

    func testVisionMotionUnitsAndResetOnSameTimestamps() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let target = DispatchQueue(label: "test.motion")
        let estimator = OpticalFlowEstimator(device: device, targetQueue: target)
        let width = 1920, height = 1080
        func frame(at x: Int) throws -> CVPixelBuffer {
            var pixelBuffer: CVPixelBuffer?
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                              kCVPixelBufferMetalCompatibilityKey as String: true]
            let result = CVPixelBufferCreate(nil, width, height, PipelineFormat.coreVideo,
                                             attributes as CFDictionary, &pixelBuffer)
            XCTAssertEqual(result, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var line = [SIMD4<UInt16>](repeating: .zero, count: width)
            for y in 0..<height {
                if y.isMultiple(of: 11) {
                    for i in line.indices {
                        var n = UInt32((i - x + 96) / 10 * 1247 + y / 11 * 35447)
                        n ^= n >> 16
                        n &*= 0x7feb352d
                        n ^= n >> 15
                        line[i] = SIMD4(UInt16(truncatingIfNeeded: n), UInt16(truncatingIfNeeded: n >> 8),
                                       UInt16(truncatingIfNeeded: n >> 16), 65535)
                    }
                }
                line.withUnsafeBytes { bytes in
                    base.advanced(by: y * stride).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
                }
            }
            return buffer
        }
        let a = try frame(at: 0), b = try frame(at: 12), c = try frame(at: 24)
        func checkPair(_ previous: CVPixelBuffer, _ current: CVPixelBuffer,
                       time: Double, direction: Double, highRate: Bool = false) async throws {
            estimator.requestFlow(previous: previous, current: current, previousTime: time, currentTime: time + 1,
                                  highRate: highRate)
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while estimator.latestResult?.currentTime != time + 1 && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let result = try XCTUnwrap(estimator.latestResult)
            XCTAssertEqual(result.previousTime, time)
            XCTAssertEqual(result.currentTime, time + 1)
            let flow = result.flowBuffer
            let w = CVPixelBufferGetWidth(flow), h = CVPixelBufferGetHeight(flow)
            XCTAssertEqual(w, highRate ? 640 : 960)
            XCTAssertEqual(w * height, h * width)
            CVPixelBufferLockBaseAddress(flow, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(flow, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(flow))
            var errors: [Double] = []
            for y in 1..<8 {
                let row = base.advanced(by: y * h / 8 * CVPixelBufferGetBytesPerRow(flow))
                    .assumingMemoryBound(to: SIMD2<Float>.self)
                for x in 1..<8 {
                    let v = row[x * w / 8]
                    errors.append(abs(Double(v.x) * Double(width) / Double(w) - direction * 12)
                                  + abs(Double(v.y) * Double(height) / Double(h)))
                }
            }
            XCTAssertLessThan(errors.sorted()[errors.count / 2], 1)
        }
        try await checkPair(a, b, time: 0, direction: 1)
        try await checkPair(b, c, time: 1, direction: 1)
        estimator.reset()
        XCTAssertNil(estimator.latestResult)
        try await checkPair(b, a, time: 2, direction: -1)

        // Hold the serial work immediately after submission. Reset while
        // busy, then drain the old generation before reusing its timestamps.
        target.suspend()
        estimator.requestFlow(previous: a, current: b, previousTime: 3, currentTime: 4)
        estimator.reset(releaseBuffers: true)
        target.resume()
        await withCheckedContinuation { done in target.async { done.resume() } }
        XCTAssertNil(estimator.latestResult)
        try await checkPair(b, a, time: 3, direction: -1)
        try await checkPair(a, b, time: 4, direction: 1, highRate: true)
    }

    func testWarpProtectsStaticCaptionsAndRejectsConflictingSamples() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = Renderer.loadShaderLibrary(device: device)
        let kernel = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "warpBlendKernel")))
        let previous = try texture(device, .rgba16Unorm), current = try texture(device, .rgba16Unorm)
        let output = try texture(device, .rgba16Unorm)
        let flow = try motion(device, divisor: 1)
        let dark = SIMD4<UInt16>(1000, 1000, 1000, 65535)
        let light = SIMD4<UInt16>(62000, 62000, 62000, 65535)
        var a = [SIMD4<UInt16>](repeating: dark, count: width * height)
        var b = a
        for y in 430..<450 {
            for x in 350..<354 { a[y * width + x] = light; b[y * width + x] = light }
        }
        // The same dark pixels at both endpoints belong to a moving
        // highlight at the midpoint. Do not freeze the whole caption band.
        for y in [30, 440] {
            for x in 600..<606 {
                a[y * width + x] = light
                b[y * width + x + shift] = light
            }
        }
        // Uncovered background and an unrelated new foreground. A naive
        // 50/50 blend places a gray ghost at x=500.
        for y in 80..<150 {
            for x in 460..<550 { b[y * width + x] = light }
        }
        fill(previous, a)
        fill(current, b)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        for step in [Float(1) / 3, 0.5, Float(2) / 3] {
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
            encoder.setComputePipelineState(kernel)
            for (i, image) in [previous, current, flow, output].enumerated() { encoder.setTexture(image, index: i) }
            var t = step
            encoder.setBytes(&t, length: MemoryLayout<Float>.stride, index: 0)
            encoder.dispatchThreads(.init(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            XCTAssertEqual(commands.status, .completed)
            func pixel(_ x: Int, _ y: Int) -> Int {
                var item = SIMD4<UInt16>.zero
                output.getBytes(&item, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                return Int(item.x)
            }
            for y in [30, 440] {
                XCTAssertGreaterThan(pixel(603 + Int(Float(shift) * t), y), 56000)
            }
            XCTAssertGreaterThan(pixel(352, 440), 56000)
            XCTAssertLessThan(pixel(352 - Int(Float(shift) * (1 - t)), 440), 6000)
            XCTAssertLessThan(pixel(352 + Int(Float(shift) * t), 440), 6000)
            if t <= 0.5 { XCTAssertLessThan(pixel(500, 100), 6000) }
            else { XCTAssertGreaterThan(pixel(500, 100), 56000) }
        }
    }

    func testWarpConvertsReducedFlowBackToSourcePixels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = Renderer.loadShaderLibrary(device: device)
        let warp = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "warpBlendKernel")))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let previous = try stripe(device, index: 0), current = try stripe(device, index: 1)
        let output = try texture(device, .rgba16Unorm)
        for divisor in [1, 2, 4] {
            let flow = try motion(device, divisor: divisor)
            for step in [Float(1) / 3, 0.5, Float(2) / 3] {
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
                encoder.setComputePipelineState(warp)
                for (i, image) in [previous, current, flow, output].enumerated() { encoder.setTexture(image, index: i) }
                var t = step
                encoder.setBytes(&t, length: MemoryLayout<Float>.stride, index: 0)
                encoder.dispatchThreads(.init(width: width, height: height, depth: 1),
                                        threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
                encoder.endEncoding()
                try check(output, commands: commands, expected: left + Int((Float(shift) * step).rounded()))
            }
        }
    }
}
