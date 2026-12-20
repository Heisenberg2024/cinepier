import XCTest
import CinePierCore

final class PicturePolicyTests: XCTestCase {
    private let hd = PixelSize(1920, 1080)
    private let fiveK = PixelSize(5120, 2880)
    private let automatic = PictureRequest(image: .auto, scale: .auto, strength: 1)

    func testPlaybackFitsNativePixelsEvenBetweenOrBeyondFixedFactors() {
        func output(_ source: PixelSize, _ canvas: PixelSize) -> PixelSize {
            PicturePlan.resolve(automatic, source: source, canvas: canvas, fps: 30).output(for: source)
        }
        XCTAssertEqual(output(hd, fiveK), fiveK)
        XCTAssertEqual(output(PixelSize(3840, 2160), fiveK), fiveK)
        XCTAssertEqual(output(hd, PixelSize(3456, 2234)), PixelSize(3456, 1944))
        XCTAssertEqual(output(hd, PixelSize(6016, 3384)), fiveK)
        XCTAssertEqual(output(PixelSize(1920, 800), fiveK), PixelSize(5120, 2132))
        XCTAssertEqual(output(PixelSize(1080, 1920), PixelSize(2880, 5120)), PixelSize(2880, 5120))
        XCTAssertEqual(output(fiveK, hd), fiveK)
    }

    func testFixedTargetsFitTheSourceAndRespectEffectRestrictions() {
        let small = PixelSize(854, 480)
        let fourK = PictureRequest(image: .off, scale: .fourK, strength: 0)
        let plan = PicturePlan.resolve(fourK, source: small, canvas: fiveK)
        XCTAssertEqual(plan.output(for: small), PixelSize(3840, 2158))
        let target = PictureRequest(image: .off, scale: .fiveK, strength: 0)
        let uhd = PixelSize(3840, 2160)
        let manual = PicturePlan.resolve(target, source: uhd, canvas: hd, fps: 60, load: 3, motionLoad: 3)
        XCTAssertEqual(manual.output(for: uhd), fiveK)
        XCTAssertEqual(PicturePlan.resolve(target, source: hd, canvas: fiveK, hdr: true), .original)
        XCTAssertEqual(PicturePlan.resolve(target, source: hd, canvas: fiveK, metalFX: false), .original)
        XCTAssertEqual(PicturePlan.resolve(target, source: fiveK, canvas: fiveK), .original)
        XCTAssertEqual(PicturePlan.resolve(target, source: PixelSize(1, 1), canvas: fiveK), .original)
    }

    func testMotionLoadTrimsAutoScaleBeforeTheAutomaticEngine() {
        func plan(_ motion: Int, picture: Int = 0) -> PicturePlan {
            PicturePlan.resolve(automatic, source: hd, canvas: fiveK, fps: 60, load: picture, motionLoad: motion)
        }
        XCTAssertEqual(plan(1).output(for: hd), fiveK)
        XCTAssertEqual(plan(2).scale, 2)
        XCTAssertEqual(plan(2).engine, .neural)
        XCTAssertEqual(plan(2, picture: 1).engine, .classic)
        XCTAssertEqual(plan(3).scale, 1)
        let fixed = PictureRequest(image: .neural, scale: .x2, strength: 0.5)
        let manual = PicturePlan.resolve(fixed, source: hd, canvas: fiveK, fps: 60, load: 3, motionLoad: 3)
        XCTAssertEqual(manual.scale, 2)
        XCTAssertEqual(manual.engine, .neural)
        var quality = QualityLoad()
        quality.observe(now: 0, gpuMilliseconds: nil, targetFPS: 120, missed: 0, pressure: .elevated)
        for tick in 1...7 {
            quality.observe(now: Double(tick), gpuMilliseconds: 10, targetFPS: 120,
                            missed: 3, pressure: .normal, allowReduction: false)
        }
        XCTAssertEqual(quality.level, 1)
        for tick in 8...14 {
            quality.observe(now: Double(tick), gpuMilliseconds: 1, targetFPS: 120,
                            missed: 0, pressure: .normal, allowReduction: false)
        }
        XCTAssertEqual(quality.level, 0)
    }

    func testFiveKAutoAndHighRateHeadroom() {
        func plan(_ w: Int, _ h: Int, fps: Double = 24) -> PicturePlan {
            PicturePlan.resolve(automatic, source: PixelSize(w,h), canvas: fiveK, fps: fps)
        }
        let low = plan(1280,720)
        XCTAssertEqual(low.scale, 4)
        XCTAssertEqual(low.engine, .classic)
        let normal = plan(1920,1080)
        XCTAssertEqual(normal.engine, .neural)
        XCTAssertGreaterThan(normal.strength, 0.3)
        XCTAssertLessThan(normal.strength, 0.8)
        XCTAssertEqual(normal.output(for: hd), fiveK)
        XCTAssertEqual(plan(2560,1440, fps: 30).scale, 2)
        XCTAssertLessThan(plan(2560,1440, fps: 60).scale, 2)
        let uhd = plan(3840,2160, fps: 30)
        XCTAssertEqual(uhd.engine, .off)
        XCTAssertEqual(uhd.scale, 4.0 / 3)
        XCTAssertEqual(uhd.output(for: PixelSize(3840,2160)), fiveK)
        XCTAssertEqual(plan(3840,2160, fps: 60).scale, 1)
        XCTAssertEqual(plan(7680,4320).scale, 1)
    }

    func testDrawableAndRetinaLimitsUseAspectFit() {
        let screen = DisplayGeometry(screen: fiveK, points: CGSize(width: 1920, height: 1080),
                                     backing: 2, fullScreen: false, maximumFPS: 180)
        XCTAssertEqual(screen.canvas(drawable: fiveK), PixelSize(3840,2160))
        XCTAssertEqual(screen.canvas(drawable: PixelSize(1600,900)), PixelSize(1600,900))
        let sdr = DisplayGeometry(screen: hd, points: CGSize(width: 2048, height: 1440),
                                  backing: 2, fullScreen: true, maximumFPS: 60)
        XCTAssertEqual(sdr.canvas(drawable: fiveK), hd)
        let scaled = DisplayGeometry(screen: fiveK, points: CGSize(width: 1920, height: 1080),
                                     backing: 2, fullScreen: true)
        XCTAssertEqual(scaled.canvas(drawable: PixelSize(3840, 2160)), fiveK)
        func scale(_ canvas: PixelSize) -> Double {
            PicturePlan.resolve(automatic, source: hd, canvas: canvas).scale
        }
        XCTAssertEqual(scale(PixelSize(5120,960)), 1)
        XCTAssertEqual(scale(PixelSize(1400,2400)), 1)
        XCTAssertEqual(scale(PixelSize(2560,1440)), 4.0 / 3)
        XCTAssertEqual(scale(PixelSize(2880,1620)), 1.5)
        XCTAssertEqual(scale(PixelSize(0,0)), 1)
        let portrait = PicturePlan.resolve(automatic, source: PixelSize(1080,1920), canvas: fiveK)
        XCTAssertEqual(portrait.scale, 1.5)
    }

    func testEngineAndScaleChoicesAreIndependent() {
        let lines = PicturePlan.resolve(automatic, source: hd, canvas: fiveK, lineArt: true)
        XCTAssertTrue(lines.lineArt)
        XCTAssertEqual(lines.engine, .classic)
        XCTAssertLessThan(lines.strength, 0.6)
        var request = PictureRequest(image: .neural, scale: .auto, strength: 0.81)
        var plan = PicturePlan.resolve(request, source: hd, canvas: fiveK, load: 3)
        XCTAssertEqual(plan.engine, .neural)
        XCTAssertEqual(plan.strength, 0.81)
        XCTAssertEqual(plan.scale, 1)
        request = PictureRequest(image: .auto, scale: .x15, strength: 1)
        plan = PicturePlan.resolve(request, source: hd, canvas: hd, load: 3)
        XCTAssertEqual(plan.engine, .off)
        XCTAssertEqual(plan.scale, 1.5)
        XCTAssertEqual(PicturePlan.resolve(automatic, source: hd, canvas: fiveK, hdr: true), .original)
        let noFX = PicturePlan.resolve(automatic, source: hd, canvas: fiveK, metalFX: false)
        XCTAssertEqual(noFX.engine, .classic)
        XCTAssertEqual(noFX.scale, 1)
        XCTAssertEqual(PicturePlan.resolve(.init(image: .max, scale: .off, strength: 0.62),
                                           source: hd, canvas: fiveK).engine, .neural)
        for invalid in [0, -1, .nan, .infinity] as [Double] {
            let bad = PictureRequest(image: .classic, scale: .off, strength: invalid)
            XCTAssertEqual(PicturePlan.resolve(bad, source: hd, canvas: fiveK), .original)
        }
    }

    func testFirstReductionPreservesFullScreenSpatialDetailWhenDroppingNeural() {
        let source = PixelSize(2560, 1440)
        func reduced(_ request: PictureRequest, load: Int, fps: Double = 30) -> PicturePlan {
            PicturePlan.resolve(request, source: source, canvas: fiveK, fps: fps, load: load)
        }
        let first = reduced(automatic, load: 1)
        XCTAssertEqual(first.engine, .classic)
        XCTAssertEqual(first.output(for: source), fiveK)
        XCTAssertLessThan(reduced(automatic, load: 2).scale, first.scale)
        XCTAssertEqual(reduced(automatic, load: 3), .original)
        XCTAssertLessThan(reduced(automatic, load: 1, fps: 60).scale, 1.5)
        for choice in [ImageMode.off, .neural, .classic] {
            let request = PictureRequest(image: choice, scale: .auto, strength: 0.65)
            XCTAssertLessThan(reduced(request, load: 1).scale, first.scale)
        }
    }

    func testRejectsExcessiveSurfacesAndUnavailableScales() {
        let manual = PictureRequest(image: .neural, scale: .x2, strength: 2)
        let tiny = PixelSize(1,1)
        XCTAssertEqual(PicturePlan.resolve(manual, source: tiny, canvas: fiveK).scale, 1)
        XCTAssertEqual(PicturePlan.resolve(manual, source: PixelSize(Int.max,64), canvas: fiveK), .original)
        XCTAssertEqual(PicturePlan.resolve(manual, source: PixelSize(7680,4320), canvas: fiveK).scale, 1)
        XCTAssertEqual(PicturePlan.resolve(manual, source: hd, canvas: fiveK).strength, 1)
        XCTAssertEqual(hd.upscaled(by: 2.1), PixelSize(4032, 2268))
        for factor in [1.0, 0, -1, 2.7, .infinity, .nan] {
            XCTAssertNil(hd.upscaled(by: factor))
        }
        XCTAssertEqual(PixelSize(853,479).upscaled(by: 1.3), PixelSize(1108,622))
    }

    func testSustainedOverloadRecoveryAndEmergencyPressure() {
        var load = QualityLoad()
        func record(_ t: Double, _ gpu: Double = 2, drops: Int = 0, pressure: QualityLoad.Pressure = .normal) {
            load.observe(now: t, gpuMilliseconds: gpu, targetFPS: 60, missed: drops, pressure: pressure)
        }
        record(0,20)
        XCTAssertEqual(load.level, 0)
        record(1)
        record(2,20)
        record(3,20)
        XCTAssertEqual(load.level, 1)
        record(4,20)
        XCTAssertEqual(load.level, 1)
        for i in 5...14 { record(Double(i)) }
        XCTAssertEqual(load.level, 0)
        record(15,drops: 4)
        record(16,drops: 4)
        XCTAssertGreaterThan(load.level, 0)
        record(17,pressure: .critical)
        XCTAssertEqual(load.level, 3)
        record(18)
        XCTAssertEqual(load.level, 3)
        for i in 19...55 { record(Double(i)) }
        XCTAssertEqual(load.level, 0)
        record(56,pressure: .serious)
        XCTAssertGreaterThanOrEqual(load.level, 2)
    }

    func testScaleDebouncesRapidResizeWithoutDelayingManualChanges() {
        var state = ScaleStabilizer()
        XCTAssertEqual(state.choose(2, at: 0), 2)
        for i in 1...40 {
            XCTAssertEqual(state.choose(i % 2 == 0 ? 1.5 : 1.3, at: Double(i) / 40), 2)
        }
        XCTAssertEqual(state.choose(1.5, at: 1.4), 1.5)
        XCTAssertEqual(state.choose(1, at: 1.41, immediate: true), 1)
        XCTAssertEqual(state.choose(2, at: 1.42, immediate: true), 2)
    }
}
