import SwiftUI
import CoreMotion
import UIKit
import ARKit
import AVFoundation
import simd

struct Duck: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
}


struct SightSample {
    let at: CFTimeInterval
    let raw: SIMD2<Double>
}

// A TV flash is accepted only when the camera observes BOTH a rising
// and a falling edge, each sustained over >= 2 consecutive camera frames.
// We reject pulses with implausible width or inconsistent ON/OFF latency.
private struct VerifiedFlash {
    let pulse: Int
    let onDelayMS: Double
    let offDelayMS: Double
    var latencyMS: Double { (onDelayMS + offDelayMS) / 2 }
}

// Diagnostic modes deliberately preserve the existing aiming implementation.
enum AimDiagnosticMode: String, CaseIterable {
    case normal = "Обычный"
    case gyroOnly = "Гироскоп"
    case autoSweep = "Автотест"
}

// Calibrates the player's subjective physical sight line to TV coordinates.
// The four outer points determine scale, skew and rotation; the center
// anchors the transform. No hardcoded room distance or television size.

// Derived from the bounded angular-rate prediction idea documented by
// maximgladkov/gyro-aim (MIT). This is a Swift implementation for CoreMotion,
// not the browser orientation-fusion pipeline. No heading correction is applied.
enum AimResponseProfile: String, CaseIterable {
    case baseline = "Исходный"
    case sharp = "Резкий"
    case experimental = "Максимум"

    var leadMs: Double {
        switch self {
        case .baseline: return 0
        case .sharp: return 12
        case .experimental: return 24
        }
    }

    var gain: Double {
        switch self {
        case .baseline: return 1
        case .sharp: return 1.12
        case .experimental: return 1.24
        }
    }
}

private struct MotionAngleSample {
    let time: CFTimeInterval
    let yaw: Double
    let pitch: Double
}

private struct AngularPrediction {
    let yawRate: Double
    let pitchRate: Double
    let quality: Double
    let newestTime: CFTimeInterval
}

private struct AngularRatePredictor {
    private var history: [MotionAngleSample] = []
    private var previousWrappedYaw: Double?
    private var continuousYaw = 0.0
    private(set) var prediction: AngularPrediction?

    mutating func reset() {
        history.removeAll(keepingCapacity: true)
        previousWrappedYaw = nil
        continuousYaw = 0
        prediction = nil
    }

    mutating func ingest(yaw: Double, pitch: Double, time: CFTimeInterval) {
        guard yaw.isFinite, pitch.isFinite, time.isFinite else {
            reset()
            return
        }
        if let last = history.last, (time <= last.time || time - last.time > 0.09) {
            reset()
        }
        if let previous = previousWrappedYaw {
            continuousYaw += atan2(sin(yaw - previous), cos(yaw - previous))
        } else {
            continuousYaw = yaw
        }
        previousWrappedYaw = yaw
        history.append(MotionAngleSample(time: time, yaw: continuousYaw, pitch: pitch))
        if history.count > 3 { history.removeFirst() }
        guard history.count >= 3 else {
            prediction = nil
            return
        }

        let a = history[0], b = history[1], c = history[2]
        let dtA = b.time - a.time
        let dtB = c.time - b.time
        guard dtA >= 0.004, dtB >= 0.004, dtA <= 0.06, dtB <= 0.06 else {
            prediction = nil
            return
        }

        // Quadratic interpolation's derivative at the newest sample,
        // rather than an average rate lagging one or two samples behind.
        // The finite differences are bounded so a noisy sample cannot
        // throw the reticle across the screen.
        func newestRate(_ v0: Double, _ v1: Double, _ v2: Double) -> (Double, Double) {
            let oldRate = (v1 - v0) / dtA
            let newRate = (v2 - v1) / dtB
            let instant = newRate + (newRate - oldRate) * dtB / (dtA + dtB)
            return (max(-7, min(7, instant)), abs(newRate - oldRate))
        }

        let (yawRate, yawChange) = newestRate(a.yaw, b.yaw, c.yaw)
        let (pitchRate, pitchChange) = newestRate(a.pitch, b.pitch, c.pitch)
        let jitter = max(yawChange, pitchChange)
        let quality = max(0.3, min(1, 1 - jitter / 20))
        prediction = AngularPrediction(
            yawRate: yawRate,
            pitchRate: pitchRate,
            quality: quality,
            newestTime: time
        )
    }

    func predictedAngles(yaw: Double, pitch: Double,
                         now: CFTimeInterval, extraMs: Double,
                         quietPrediction: Bool = false) -> (Double, Double, Double) {
        guard let estimate = prediction, extraMs > 0 else { return (yaw, pitch, 0) }
        let age = now - estimate.newestTime
        guard age >= 0, age <= 0.06 else { return (yaw, pitch, 0) }

        // Do not lead when the phone is essentially motionless.
        if max(abs(estimate.yawRate), abs(estimate.pitchRate)) < 0.10 {
            return (yaw, pitch, 0)
        }

        // Experimental custom mode permits up to 60ms, with estimate
        // quality and abrupt-motion gating. The measured ~136ms includes
        // camera exposure and must NOT be used as a prediction horizon.
        let horizon = min(0.060, (extraMs + min(age, 0.015) * 1000) / 1000)
                      * estimate.quality

        // Quiet lead attenuates ONLY the extrapolated component on slow,
        // tremulous wrist movement. Raw Core Motion attitude stays untouched,
        // so there is no extra aiming latency or positional dead zone.
        // Smoothstep prevents a sudden on/off jump at the threshold.
        func leadGain(_ speed: Double) -> Double {
            guard quietPrediction else { return 1.0 }
            let t = min(1.0, max(0.0, (abs(speed) - 0.12) / 0.43))
            return t * t * (3.0 - 2.0 * t)
        }
        let yawLead = estimate.yawRate * horizon * leadGain(estimate.yawRate)
        let pitchLead = estimate.pitchRate * horizon * leadGain(estimate.pitchRate)
        return (
            yaw + yawLead,
            pitch + pitchLead,
            horizon * 1000
        )
    }
}

struct FivePointSight {
    let center: SIMD2<Double>
    let right: SIMD2<Double>
    let down: SIMD2<Double>
    let determinant: Double

    func project(_ reading: SIMD2<Double>) -> CGPoint {
        let delta = reading - center
        let rightUnits = (delta.x * down.y - delta.y * down.x) / determinant
        let downUnits = (right.x * delta.y - right.y * delta.x) / determinant
        return CGPoint(x: 0.5 + rightUnits * 0.36,
                       y: 0.5 + downUnits * 0.36)
    }

    static func fit(_ input: [SIMD2<Double>]) -> (model: FivePointSight, maxError: Double)? {
        guard input.count == 5 else { return nil }
        // Ordered: center, upper-left, upper-right, lower-left, lower-right.
        let right = (input[2] + input[4] - input[1] - input[3]) / 4.0
        let down  = (input[3] + input[4] - input[1] - input[2]) / 4.0
        let lengthRight = simd_length(right)
        let lengthDown = simd_length(down)
        let det = right.x * down.y - right.y * down.x
        guard lengthRight > 0.025, lengthDown > 0.025,
              det.isFinite,
              abs(det) / (lengthRight * lengthDown) > 0.18 else {
            return nil
        }
        let model = FivePointSight(center: input[0], right: right,
                                   down: down, determinant: det)
        let targets: [CGPoint] = [
            CGPoint(x: 0.5, y: 0.5),
            CGPoint(x: 0.14, y: 0.14),
            CGPoint(x: 0.86, y: 0.14),
            CGPoint(x: 0.14, y: 0.86),
            CGPoint(x: 0.86, y: 0.86)
        ]
        var maxError = 0.0
        for i in 0..<5 {
            let predicted = model.project(input[i])
            let dx = Double(predicted.x - targets[i].x)
            let dy = Double(predicted.y - targets[i].y)
            maxError = max(maxError, hypot(dx, dy))
        }
        guard maxError.isFinite else { return nil }
        return (model, maxError)
    }
}

@MainActor final class Game: NSObject, ObservableObject, ARSessionDelegate {
    @Published var ducks: [Duck] = []
    // The reticle is a native Core Animation layer by default. Updating the
    // aim must not invalidate the entire SwiftUI television scene 120x/sec.
    private(set) var aim = CGPoint(x: 0.5, y: 0.5)
    @Published var swiftUIAim = CGPoint(x: 0.5, y: 0.5)
    @Published var useNativeReticle = true
    private var reticleViews: [WeakAimReticle] = []
    @Published var score = 0
    @Published var round = 1
    @Published var hits = 0
    @Published var ammo = 3
    @Published var playing = false
    @Published var calibrated = false
    @Published var calibrationStep: Int? = nil
    @Published var calibrationMessage = "Пяти-точечная калибровка под правую руку"
    @Published var calibrationQuality = ""
    @Published var smoothingMilliseconds: Double = 0
    @Published var stabilizeLateralMotion = false
    @Published var fired = false
    @Published var trackingStatus = "6DoF готов к запуску"
    @Published var positionReady = false
    @Published var positionXcm = 0
    @Published var positionYcm = 0
    @Published var translationSensitivity = 1.6
    @Published var horizontalSensitivity = 2.4
    @Published var horizontalYawSensitivity = 0.75
    @Published var invertHorizontalTranslation = false
    @Published var testHorizontalOnly = false
    @Published var yawDegrees = 0.0
    @Published var lateralCm = 0.0
    @Published var trackingLossCount = 0
    @Published var gameLoopFPS = 0
    @Published var gameLoopTargetFPS = 120
    @Published var diagnosticMode: AimDiagnosticMode = .normal
    @Published var responseProfile: AimResponseProfile = .sharp
    @Published private(set) var customAimEnabled = false
    @Published private(set) var customAimGain = 1.0
    @Published private(set) var customLeadMS = 0.0
    @Published private(set) var quietPredictionEnabled = true
    @Published var diagnosticControlRevision = 0
    @Published var measuredMotionHz = 0
    @Published var measuredARHz = 0
    @Published var motionAgeMS = 0

    // Photon timing lab: synchronized native CALayer flash commands.
    // Results require a camera recording both physical screens; they cannot
    // be inferred from CADisplayLink or the commanded timestamps alone.
    @Published private(set) var lagTestActive = false
    @Published private(set) var lagTestPulseIndex = 0
    private var lagTestStartTime: CFTimeInterval = 0
    private var lagTestBright = false
    private var lagFlashViews: [WeakLagFlash] = []
    @Published private(set) var lagCameraBrightness = 0.0
    @Published private(set) var lagCameraDarkness = 0.0
    @Published private(set) var lagCameraSampleCount = 0
    @Published private(set) var lagCameraMedianMS = 0.0
    @Published private(set) var lagCameraRangeMS = ""
    @Published private(set) var lagCameraIQRMS = ""
    @Published private(set) var lagCameraOnMedianMS = 0.0
    @Published private(set) var lagCameraOffMedianMS = 0.0
    @Published private(set) var lagCameraRejected = 0
    @Published private(set) var lagCameraQuality = "СОБИРАЮ ДАННЫЕ"
    @Published private(set) var lagCameraRecentPulses = ""
    @Published private(set) var lagCameraMessage = "Направь заднюю камеру iPhone на центр телевизора"
    private var lagCameraBaseline: Double?
    private var lagCameraLastBright = 0.0
    private var lagCameraLastUpdateAt: CFTimeInterval = 0
    private var lagCameraPendingPulse: Int?
    private var lagCameraCommandAt: CFTimeInterval = 0
    private var lagCameraOffAt: CFTimeInterval = 0
    private var lagCameraValidDelays: [Double] = []
    private var lagCameraVerified: [VerifiedFlash] = []
    private var lagCameraObservedFrames = 0
    private var lagCameraPulseId: Int?
    private var lagCameraRiseAt: CFTimeInterval?
    private var lagCameraRiseFirstAt: CFTimeInterval?
    private var lagCameraFallFirstAt: CFTimeInterval?
    private var lagCameraBrightFrames = 0
    private var lagCameraDarkFrames = 0
    private var lagCameraPeakLuminance = 0.0
    private var lagCameraPreviousFrameTime: CFTimeInterval?

    private var generated = 0
    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    private var fpsSampleStart: CFTimeInterval?
    private var fpsFrames = 0
    private var motionWindowStart: CFTimeInterval?
    private var motionWindowCount = 0
    private var arWindowStart: CFTimeInterval?
    private var arWindowCount = 0
    private var latestMotionAt: CFTimeInterval?
    private var lastMotionAgeUpdate: CFTimeInterval = 0
    private var sweepStartTime: CFTimeInterval?
    private let motion = CMMotionManager()
    private let arSession = ARSession()
    private var sessionStarted = false
    private var trackingWasNormal = false
    private var centerYaw: Double?
    private var centerPitch: Double?
    private var yawOffset = 0.0
    private var pitchOffset = 0.0
    private var responseEstimator = AngularRatePredictor()
    private var arReferencePosition: simd_float3?
    private var arReferenceRight: simd_float3?
    private var physicalOffset = CGPoint.zero
    private var smoothedLateralMeters: Double?
    private var previousARFrameTime: TimeInterval?
    private var rawAim = CGPoint(x: 0.5, y: 0.5)
    private var fivePointSight: FivePointSight?
    private var sightReadings: [SIMD2<Double>] = []
    private var recentSightReadings: [SightSample] = []
    private let angleSensitivity = 0.75

    func begin() {
        guard calibrated, !playing, calibrationStep == nil, !lagTestActive else { return }
        testHorizontalOnly = false
        // Keep the chosen diagnostic mode when starting a round.
        // Aim Lab is meant to allow live 60/120 and normal/gyro/auto comparisons.
        updateAim()
        score = 0
        round = 1
        trackingLossCount = 0
        restartRound()
    }

    func startLagTest() {
        guard !playing, calibrationStep == nil else { return }
        lagTestPulseIndex = 0
        lagTestBright = false
        // Allow both native views to appear before the first flash.
        lagTestStartTime = CACurrentMediaTime() + 4
        lagCameraBaseline = nil
        lagCameraLastBright = 0
        lagCameraLastUpdateAt = 0
        lagCameraPendingPulse = nil
        lagCameraCommandAt = 0
        lagCameraOffAt = 0
        lagCameraValidDelays.removeAll()
        lagCameraVerified.removeAll()
        lagCameraPulseId = nil
        lagCameraRiseAt = nil
        lagCameraRiseFirstAt = nil
        lagCameraFallFirstAt = nil
        lagCameraBrightFrames = 0
        lagCameraDarkFrames = 0
        lagCameraPeakLuminance = 0
        lagCameraPreviousFrameTime = nil
        lagCameraRejected = 0
        lagCameraOnMedianMS = 0
        lagCameraOffMedianMS = 0
        lagCameraIQRMS = ""
        lagCameraRecentPulses = ""
        lagCameraQuality = "СОБИРАЮ ДАННЫЕ"
        lagCameraObservedFrames = 0
        lagCameraSampleCount = 0
        lagCameraMedianMS = 0
        lagCameraRangeMS = ""
        lagCameraBrightness = 0
        lagCameraDarkness = 0
        lagCameraMessage = "Наведи ЗАДНЮЮ камеру на центр ТВ, держи iPhone неподвижно"
        lagTestActive = true
        sendLagFlashToViews()
    }

    func stopLagTest() {
        guard lagTestActive else { return }
        lagTestActive = false
        lagTestPulseIndex = 0
        lagTestBright = false
        lagCameraPendingPulse = nil
        lagCameraPulseId = nil
        sendLagFlashToViews()
        lagFlashViews.removeAll()
    }

    func registerLagFlashView(_ view: NativeLagFlashView) {
        lagFlashViews.removeAll { $0.view == nil || $0.view === view }
        lagFlashViews.append(WeakLagFlash(view))
        view.setBright(lagTestBright)
    }

    private func sendLagFlashToViews() {
        lagFlashViews.removeAll { $0.view == nil }
        for reference in lagFlashViews {
            reference.view?.setBright(lagTestBright)
        }
    }

    private func driveLagTest(at time: CFTimeInterval) {
        guard lagTestActive else { return }
        let elapsed = time - lagTestStartTime
        var newPulse = 0
        var newBright = false
        if elapsed >= 0 {
            let cycle = floor(elapsed)
            newPulse = min(100000, Int(cycle) + 1)
            let phase = elapsed - cycle
            // One 300 ms white pulse per second, from 0.3 to 0.6 seconds.
            // Phone and AirPlay receive the very same command in one call.
            newBright = phase >= 0.30 && phase < 0.60
        }
        if newPulse != lagTestPulseIndex {
            lagTestPulseIndex = newPulse
        }
        if newBright != lagTestBright {
            lagTestBright = newBright
            if newBright {
                if lagCameraPulseId != nil {
                    lagCameraRejected += 1
                }
                lagCameraPendingPulse = newPulse
                lagCameraPulseId = newPulse
                lagCameraCommandAt = time
                lagCameraOffAt = 0
                lagCameraRiseAt = nil
                lagCameraRiseFirstAt = nil
                lagCameraFallFirstAt = nil
                lagCameraBrightFrames = 0
                lagCameraDarkFrames = 0
                lagCameraPeakLuminance = 0
            } else {
                lagCameraOffAt = time
                // Keep the pulse pending until the white->black camera edge.
                // Clearing it here caused one-frame false positives in v1.7.
            }
            sendLagFlashToViews()
        }
    }

    // Read only the camera's Y/luma plane. A sparse central ROI avoids the
    // cost of decoding/painting a camera preview. Camera frame timestamps are
    // sensor timestamps, not AirPlay or TV timestamps.
    private func centerCameraLuminance(_ pixelBuffer: CVPixelBuffer) -> Double? {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 128 && height > 128 && rowBytes >= width else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        var count = 0
        // Center 40% of sensor image. Aim rear camera at the large white TV patch.
        let dx = max(1, width / 36)
        let dy = max(1, height / 36)
        for y in stride(from: height * 3 / 10, to: height * 7 / 10, by: dy) {
            for x in stride(from: width * 3 / 10, to: width * 7 / 10, by: dx) {
                sum += Int(ptr[y * rowBytes + x])
                count += 1
            }
        }
        return count > 0 ? Double(sum) / Double(count) : nil
    }

    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = max(0, min(Double(sorted.count - 1), Double(sorted.count - 1) * fraction))
        let low = Int(floor(index))
        let high = Int(ceil(index))
        return sorted[low] * (1 - (index - Double(low)))
             + sorted[high] * (index - Double(low))
    }

    private func registerVerifiedFlash(_ flash: VerifiedFlash) {
        lagCameraVerified.append(flash)
        if lagCameraVerified.count > 32 {
            lagCameraVerified.removeFirst()
        }
        let vals = lagCameraVerified.map(\.latencyMS)
        lagCameraValidDelays = vals
        lagCameraSampleCount = vals.count
        lagCameraMedianMS = percentile(vals, 0.5)
        let p25 = percentile(vals, 0.25), p75 = percentile(vals, 0.75)
        lagCameraIQRMS = String(format: "%.0f–%.0f", p25, p75)
        lagCameraRangeMS = String(
            format: "%.0f–%.0f", vals.min() ?? 0, vals.max() ?? 0
        )
        lagCameraOnMedianMS = percentile(lagCameraVerified.map(\.onDelayMS), 0.5)
        lagCameraOffMedianMS = percentile(lagCameraVerified.map(\.offDelayMS), 0.5)
        let iqr = p75 - p25
        if vals.count < 8 {
            lagCameraQuality = "МАЛО ДАННЫХ"
            lagCameraMessage = "Есть полные импульсы. Набери хотя бы 8–12."
        } else if iqr <= 20 && lagCameraRejected <= max(3, vals.count / 3) {
            lagCameraQuality = "СТАБИЛЬНО"
            lagCameraMessage = "Измерение относительно команды, не абсолютный input lag"
        } else if iqr <= 38 {
            lagCameraQuality = "СРЕДНИЙ РАЗБРОС"
            lagCameraMessage = "Есть вариации задержки, смотри диапазон 25–75%"
        } else {
            lagCameraQuality = "НЕСТАБИЛЬНО"
            lagCameraMessage = "Сильный разброс. Удерживай камеру и повтори."
        }
        lagCameraRecentPulses = lagCameraVerified.suffix(6)
            .map { "#\($0.pulse) \(Int($0.latencyMS.rounded()))" }
            .joined(separator: " · ")
    }

    private func finishCameraPulse(with fallTime: CFTimeInterval) {
        defer {
            lagCameraPulseId = nil
            lagCameraPendingPulse = nil
            lagCameraRiseAt = nil
            lagCameraRiseFirstAt = nil
            lagCameraFallFirstAt = nil
            lagCameraBrightFrames = 0
            lagCameraDarkFrames = 0
        }
        guard let pulse = lagCameraPulseId, let riseTime = lagCameraRiseAt,
              lagCameraOffAt > lagCameraCommandAt else {
            lagCameraRejected += 1
            return
        }
        let onDelay = (riseTime - lagCameraCommandAt) * 1000
        let offDelay = (fallTime - lagCameraOffAt) * 1000
        let expectedDuration = (lagCameraOffAt - lagCameraCommandAt) * 1000
        let observedDuration = (fallTime - riseTime) * 1000
        let brightEnough = lagCameraPeakLuminance - (lagCameraBaseline ?? 0) >= 65

        // Two independently observed transitions should imply nearly the
        // same transport delay. Reject flicker, exposure jumps and partial
        // flashes instead of letting one lucky camera frame skew the median.
        guard onDelay >= 0, onDelay <= 350,
              offDelay >= 0, offDelay <= 350,
              abs(offDelay - onDelay) <= 55,
              abs(observedDuration - expectedDuration) <= 55,
              brightEnough else {
            lagCameraRejected += 1
            lagCameraMessage = "Отброшен импульс: края вспышки не совпали"
            return
        }
        registerVerifiedFlash(VerifiedFlash(
            pulse: pulse, onDelayMS: onDelay, offDelayMS: offDelay
        ))
    }

    private func sampleLagCamera(_ frame: ARFrame, arrival: CFTimeInterval) {
        guard lagTestActive, let brightness = centerCameraLuminance(frame.capturedImage) else {
            return
        }
        let frameTime: CFTimeInterval =
            abs(arrival - frame.timestamp) < 5 ? frame.timestamp : arrival
        guard let previous = lagCameraPreviousFrameTime.map({ $0 }),
              frameTime > previous else {
            lagCameraPreviousFrameTime = frameTime
            return
        }
        let gap = frameTime - previous
        lagCameraPreviousFrameTime = frameTime
        lagCameraObservedFrames += 1

        // A temporary camera stall invalidates a half-observed flash.
        if gap > 0.075 && lagCameraPulseId != nil {
            lagCameraRejected += 1
            lagCameraPulseId = nil
            lagCameraPendingPulse = nil
            lagCameraRiseAt = nil
        }

        let safelyDark = !lagTestBright
            && (lagCameraOffAt == 0 || arrival - lagCameraOffAt > 0.35)
        if safelyDark {
            if let dark = lagCameraBaseline {
                lagCameraBaseline = dark * 0.94 + brightness * 0.06
            } else {
                lagCameraBaseline = brightness
            }
        }
        let dark = lagCameraBaseline ?? brightness
        let contrast = brightness - dark
        let brightThreshold = max(35, dark * 0.40)
        let darkThreshold = max(12, dark * 0.18)

        if lagCameraPulseId != nil && frameTime >= lagCameraCommandAt {
            if lagCameraRiseAt == nil {
                // A valid rising edge must persist for two camera frames.
                if contrast >= brightThreshold
                    && frameTime - lagCameraCommandAt <= 0.45 {
                    if lagCameraBrightFrames == 0 {
                        lagCameraRiseFirstAt = frameTime
                    }
                    lagCameraBrightFrames += 1
                    lagCameraPeakLuminance = max(lagCameraPeakLuminance, brightness)
                    if lagCameraBrightFrames >= 2 {
                        lagCameraRiseAt = lagCameraRiseFirstAt
                        lagCameraDarkFrames = 0
                    }
                } else {
                    lagCameraBrightFrames = 0
                    lagCameraRiseFirstAt = nil
                }
            } else {
                lagCameraPeakLuminance = max(lagCameraPeakLuminance, brightness)
                // The other edge is observed AFTER the command to go black.
                if lagCameraOffAt > lagCameraCommandAt
                    && frameTime >= lagCameraOffAt {
                    if contrast <= darkThreshold {
                        if lagCameraDarkFrames == 0 {
                            lagCameraFallFirstAt = frameTime
                        }
                        lagCameraDarkFrames += 1
                        if lagCameraDarkFrames >= 2,
                           let fall = lagCameraFallFirstAt {
                            finishCameraPulse(with: fall)
                        }
                    } else {
                        lagCameraDarkFrames = 0
                        lagCameraFallFirstAt = nil
                    }
                }
            }
        }

        if arrival - lagCameraLastUpdateAt >= 0.25 {
            lagCameraLastUpdateAt = arrival
            lagCameraBrightness = brightness
            lagCameraDarkness = dark
            if lagCameraSampleCount == 0 {
                if lagTestPulseIndex >= 6 {
                    lagCameraMessage = "Нет подтверждённых импульсов. Наведи камеру на большой белый прямоугольник."
                } else if lagCameraObservedFrames < 10 {
                    lagCameraMessage = "Камера запускается"
                } else if lagTestPulseIndex == 0 {
                    lagCameraMessage = "Подготовка: держи камеру на центре телевизора"
                } else {
                    lagCameraMessage = "Ищу белую вспышку и её спад"
                }
            }
        }
    }

    func setResponseProfile(_ profile: AimResponseProfile) {
        if responseProfile == profile && !customAimEnabled { return }
        customAimEnabled = false
        responseProfile = profile
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
        updateAim()
    }

    // These two dimensions are intentionally independent: v1.5 had
    // confounded gain and prediction in each preset, so no improvement
    // could be attributed reliably to one or the other.
    func setCustomGain(_ gain: Double) {
        customAimGain = min(1.5, max(1, gain))
        customAimEnabled = true
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setCustomLead(_ ms: Double) {
        customLeadMS = min(60, max(0, ms))
        customAimEnabled = true
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setQuietPrediction(_ enabled: Bool) {
        guard quietPredictionEnabled != enabled else { return }
        quietPredictionEnabled = enabled
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setNativeReticle(_ native: Bool) {
        guard useNativeReticle != native else { return }
        useNativeReticle = native
        swiftUIAim = aim
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
        pushAimToNativeViews()
    }

    func registerReticle(_ view: NativeAimReticleView) {
        reticleViews.removeAll { $0.view == nil || $0.view === view }
        reticleViews.append(WeakAimReticle(view))
        view.setAim(aim, fired: fired)
    }

    private func pushAimToNativeViews() {
        reticleViews.removeAll { $0.view == nil }
        for reference in reticleViews {
            reference.view?.setAim(aim, fired: fired)
        }
    }

    private func setVisualAim(_ point: CGPoint) {
        guard aim != point else { return }
        aim = point
        if useNativeReticle {
            pushAimToNativeViews()
        } else if swiftUIAim != point {
            swiftUIAim = point
        }
    }

    // Direct actions remain available even during gameplay.
    func setAimDiagnosticMode(_ mode: AimDiagnosticMode) {
        guard diagnosticMode != mode else { return }
        diagnosticMode = mode
        if mode == .gyroOnly { testHorizontalOnly = false }
        sweepStartTime = CACurrentMediaTime()
        updateAim()
        if mode == .autoSweep {
            setVisualAim(CGPoint(x: 0.12, y: 0.5))
        } else {
            setVisualAim(rawAim)
        }
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setGameLoopTargetFPS(_ fps: Int) {
        let requested = (fps == 60) ? 60 : 120
        guard gameLoopTargetFPS != requested else { return }
        gameLoopTargetFPS = requested
        let capped = min(requested, max(1, UIScreen.main.maximumFramesPerSecond))
        if let link = displayLink {
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(capped), maximum: Float(capped), preferred: Float(capped)
            )
        }
        lastFrameTime = nil
        fpsSampleStart = nil
        fpsFrames = 0
        gameLoopFPS = 0
        diagnosticControlRevision += 1
        UISelectionFeedbackGenerator().selectionChanged()
    }

    var canCalibrate: Bool {
        guard motion.deviceMotion != nil else { return false }
        if positionReady { return true }
        if !ARWorldTrackingConfiguration.isSupported { return true }
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        return authorization == .denied || authorization == .restricted
    }

    func prepareTracking() {
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(onDisplayFrame(_:)))
            let maximumFPS = min(gameLoopTargetFPS, max(1, UIScreen.main.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(maximumFPS),
                maximum: Float(maximumFPS),
                preferred: Float(maximumFPS)
            )
            link.add(to: .main, forMode: .common)
            displayLink = link

            if motion.isDeviceMotionAvailable {
                motion.deviceMotionUpdateInterval = 1.0 / 120.0
                motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
                    guard let self, let sample else { return }
                    let arrival = CACurrentMediaTime()
                    self.latestMotionAt = arrival
                    if let start = self.motionWindowStart {
                        self.motionWindowCount += 1
                        let elapsed = arrival - start
                        if elapsed >= 0.9 {
                            self.measuredMotionHz = Int((Double(self.motionWindowCount) / elapsed).rounded())
                            self.motionWindowStart = arrival
                            self.motionWindowCount = 0
                        }
                    } else {
                        self.motionWindowStart = arrival
                    }
                    if self.centerYaw == nil {
                        self.centerYaw = sample.attitude.yaw
                        self.centerPitch = sample.attitude.pitch
                    }
                    self.yawOffset = atan2(
                        sin(sample.attitude.yaw - (self.centerYaw ?? 0)),
                        cos(sample.attitude.yaw - (self.centerYaw ?? 0))
                    )
                    self.pitchOffset = sample.attitude.pitch - (self.centerPitch ?? 0)
                    self.responseEstimator.ingest(
                        yaw: self.yawOffset,
                        pitch: self.pitchOffset,
                        time: arrival
                    )
                    if !self.playing {
                        self.yawDegrees = self.yawOffset * (180.0 / .pi)
                    }
                    self.updateAim()
                }
            }
        }
        if !sessionStarted {
            startPositionTracking()
        }
    }

    // Both the gyroscope reference and the 3D position reference are reset
    // together, so the TV crosshair returns to the screen center.
    func recenter() {
        guard !playing, canCalibrate else { return }
        if let sample = motion.deviceMotion {
            centerYaw = sample.attitude.yaw
            centerPitch = sample.attitude.pitch
        }
        yawOffset = 0
        pitchOffset = 0
        responseEstimator.reset()
        yawDegrees = 0
        lateralCm = 0
        smoothedLateralMeters = nil
        previousARFrameTime = nil
        arReferencePosition = nil
        arReferenceRight = nil
        physicalOffset = .zero
        smoothedLateralMeters = nil
        previousARFrameTime = nil
        positionXcm = 0
        positionYcm = 0
        if let frame = arSession.currentFrame,
           case .normal = frame.camera.trackingState {
            setPositionReference(frame.camera.transform)
        }
        updateAim()
        // Quick centering is a fallback and invalidates an older 5-point map.
        fivePointSight = nil
        sightReadings.removeAll()
        recentSightReadings.removeAll()
        calibrationQuality = ""
        rawAim = CGPoint(x: 0.5, y: 0.5)
        setVisualAim(rawAim)
        calibrated = true
    }

    var calibrationPointName: String {
        let names = ["ЦЕНТР", "ЛЕВЫЙ ВЕРХ", "ПРАВЫЙ ВЕРХ", "ЛЕВЫЙ НИЗ", "ПРАВЫЙ НИЗ"]
        guard let step = calibrationStep, step >= 0, step < names.count else { return "" }
        return names[step]
    }

    var calibrationPoint: CGPoint? {
        let points = [
            CGPoint(x: 0.5, y: 0.5),
            CGPoint(x: 0.14, y: 0.14),
            CGPoint(x: 0.86, y: 0.14),
            CGPoint(x: 0.14, y: 0.86),
            CGPoint(x: 0.86, y: 0.86)
        ]
        guard let step = calibrationStep, step >= 0, step < points.count else { return nil }
        return points[step]
    }

    func startFivePointCalibration() {
        guard !playing, canCalibrate else {
            calibrationMessage = "Нет данных датчиков. Дождись 6DoF или разреши камеру."
            return
        }
        calibrated = false
        fivePointSight = nil
        calibrationQuality = ""
        sightReadings.removeAll()
        recentSightReadings.removeAll()
        calibrationStep = 0
        calibrationMessage = "Направь iPhone ВИЗУАЛЬНО на центр ТВ и коснись спуска большим пальцем."
    }

    func cancelFivePointCalibration() {
        guard !playing else { return }
        calibrationStep = nil
        sightReadings.removeAll()
        recentSightReadings.removeAll()
        calibrationMessage = "Калибровка отменена. Можно начать заново."
    }

    private func rawSightVector(yaw: Double? = nil, pitch: Double? = nil) -> SIMD2<Double> {
        let side = invertHorizontalTranslation ? -1.0 : 1.0
        let horizontalMove = diagnosticMode == .gyroOnly
            ? 0.0 : Double(physicalOffset.x) * horizontalSensitivity * side
        let verticalMove = diagnosticMode == .gyroOnly
            ? 0.0 : Double(physicalOffset.y) * translationSensitivity
        return SIMD2<Double>(
            -(yaw ?? yawOffset) * horizontalYawSensitivity + horizontalMove,
            -(pitch ?? pitchOffset) * angleSensitivity - verticalMove
        )
    }

    // Called from the display-link, not the button callback. This lets
    // the thumb press be ignored as a source of accidental phone rotation.
    private func accumulateSightReading(at now: CFTimeInterval) {
        guard calibrationStep != nil else { return }
        recentSightReadings.append(SightSample(at: now, raw: rawSightVector()))
        recentSightReadings.removeAll { now - $0.at > 0.8 }
    }

    func captureCalibrationPoint() {
        guard let step = calibrationStep, !playing else { return }
        guard canCalibrate else {
            calibrationMessage = "Отслеживание недоступно. Необходимо нормальное положение ARKit."
            return
        }
        if step == 0 {
            recenter()
            calibrated = false
            fivePointSight = nil
            sightReadings = [SIMD2<Double>(0, 0)]
            recentSightReadings.removeAll()
            calibrationStep = 1
            calibrationMessage = "Центр записан. Наведи телефон на ЛЕВЫЙ ВЕРХ экрана, не глядя на прицел."
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }

        // Average 100–420 ms before the press, excluding the last 80 ms.
        // The average, plus a stability gate, prevents thumb-induced aim shift.
        let now = CACurrentMediaTime()
        let samples = recentSightReadings.filter {
            let age = now - $0.at
            return age >= 0.08 && age <= 0.43
        }
        guard samples.count >= 8 else {
            calibrationMessage = "Подержи телефон неподвижно на точке хотя бы полсекунды."
            return
        }
        let mean = samples.reduce(SIMD2<Double>(repeating: 0)) { $0 + $1.raw }
                    / Double(samples.count)
        let maxDeviation = samples.map { simd_length($0.raw - mean) }.max() ?? 0
        guard maxDeviation < 0.055 else {
            calibrationMessage = "Телефон ещё движется. Наведи визуально, удержи и нажми."
            return
        }
        sightReadings.append(mean)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if step < 4 {
            calibrationStep = step + 1
            recentSightReadings.removeAll()
            calibrationMessage = "Точка \(step + 1) из 5 записана. Наведи визуально на следующую."
            return
        }
        guard let fit = FivePointSight.fit(sightReadings) else {
            calibrationStep = 0
            sightReadings.removeAll()
            calibrationMessage = "Точки получились почти на одной линии. Повтори калибровку, не меняя хват."
            return
        }
        guard fit.maxError <= 0.19 else {
            calibrationStep = 0
            sightReadings.removeAll()
            calibrationMessage = "Измерения не согласуются (ошибка \(Int((fit.maxError * 100).rounded()))%). Повтори, удерживая один хват."
            return
        }
        fivePointSight = fit.model
        calibrationQuality = String(format: "5 точек · максимальное отклонение %.0f%% экрана", fit.maxError * 100)
        calibrationStep = nil
        calibrated = true
        recentSightReadings.removeAll()
        calibrationMessage = "Готово. Проверь движения по экрану перед игрой."
        updateAim()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func startPositionTracking() {
        guard ARWorldTrackingConfiguration.isSupported else {
            trackingStatus = "ARKit недоступен, работает гироскоп"
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            runARSession()
        case .notDetermined:
            trackingStatus = "Разреши камеру для перемещения прицела"
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if granted {
                        self.runARSession()
                    } else {
                        self.trackingStatus = "Доступ к камере выключен. Только гироскоп"
                        self.positionReady = false
                    }
                }
            }
        default:
            trackingStatus = "Разреши камеру в настройках iOS. Только гироскоп"
            positionReady = false
        }
    }

    private func runARSession() {
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        configuration.planeDetection = []
        arSession.delegate = self
        arSession.delegateQueue = .main
        trackingStatus = "ARKit: ищу ориентиры комнаты..."
        positionReady = false
        trackingWasNormal = false
        arReferencePosition = nil
        arReferenceRight = nil
        sessionStarted = true
        arSession.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    // ARKit's gravity-aligned world Y is real vertical height.
    // The horizontal right vector is frozen at calibration and calculated
    // from the rear camera's forward direction, not camera local X:
    // ARCamera's local axes are landscape-based, even in portrait.
    private func setPositionReference(_ transform: simd_float4x4) {
        arReferencePosition = simd_float3(
            transform.columns.3.x, transform.columns.3.y, transform.columns.3.z
        )
        let cameraBackward = simd_float3(
            transform.columns.2.x, transform.columns.2.y, transform.columns.2.z
        )
        let horizontalForward = simd_float3(-cameraBackward.x, 0, -cameraBackward.z)
        let normalizedForward: simd_float3 = simd_length(horizontalForward) > 0.05
            ? simd_normalize(horizontalForward)
            : simd_float3(0, 0, -1)
        arReferenceRight = simd_normalize(
            simd_cross(normalizedForward, simd_float3(0, 1, 0))
        )
        physicalOffset = .zero
        smoothedLateralMeters = 0
        previousARFrameTime = nil
        positionXcm = 0
        positionYcm = 0
        lateralCm = 0
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let arrival = CACurrentMediaTime()
        if lagTestActive {
            sampleLagCamera(frame, arrival: arrival)
            return
        }
        if let start = arWindowStart {
            arWindowCount += 1
            let elapsed = arrival - start
            if elapsed >= 0.9 {
                measuredARHz = Int((Double(arWindowCount) / elapsed).rounded())
                arWindowStart = arrival
                arWindowCount = 0
            }
        } else {
            arWindowStart = arrival
        }
        switch frame.camera.trackingState {
        case .normal:
            trackingWasNormal = true
            if arReferencePosition == nil {
                setPositionReference(frame.camera.transform)
            }
            guard let origin = arReferencePosition, let right = arReferenceRight else { return }
            let transform = frame.camera.transform
            let currentPosition = simd_float3(
                transform.columns.3.x, transform.columns.3.y, transform.columns.3.z
            )
            let movement = currentPosition - origin
            let rightMeters = Double(simd_dot(movement, right))
            let upMeters = Double(movement.y)

            // Adaptive low-pass filter: suppress tiny AR visual-position noise,
            // while keeping deliberate sideways movements responsive.
            let now = frame.timestamp
            let dt = previousARFrameTime.map { min(max(now - $0, 1.0 / 120.0), 0.1) } ?? (1.0 / 60.0)
            previousARFrameTime = now
            let filteredRight: Double
            if stabilizeLateralMotion {
                let old = smoothedLateralMeters ?? rightMeters
                let difference = abs(rightMeters - old)
                let timeConstant = difference > 0.025 ? 0.012 : 0.045
                let alpha = 1.0 - exp(-dt / timeConstant)
                filteredRight = old + (rightMeters - old) * alpha
            } else {
                // Do not low-pass ARKit position by default.
                filteredRight = rightMeters
            }
            smoothedLateralMeters = filteredRight
            physicalOffset = CGPoint(x: filteredRight, y: upMeters)
            if !playing {
                lateralCm = rightMeters * 100
                positionXcm = Int((filteredRight * 100).rounded())
                positionYcm = Int((upMeters * 100).rounded())
            }
            if !positionReady {
                positionReady = true
                trackingStatus = "6DoF активен: повороты + перемещение"
            }
            updateAim()

        case .limited(let reason):
            if trackingWasNormal { trackingLossCount += 1 }
            trackingWasNormal = false
            positionReady = false
            switch reason {
            case .initializing:
                trackingStatus = "ARKit: калибровка окружения..."
            case .insufficientFeatures:
                trackingStatus = "ARKit: мало деталей в кадре, добавь свет"
            case .excessiveMotion:
                trackingStatus = "ARKit: движение слишком быстрое"
            case .relocalizing:
                trackingStatus = "ARKit: восстанавливаю положение..."
            @unknown default:
                trackingStatus = "ARKit: временно нет точного положения"
            }
        case .notAvailable:
            if trackingWasNormal { trackingLossCount += 1 }
            trackingWasNormal = false
            positionReady = false
            trackingStatus = "ARKit: положение недоступно, гироскоп работает"
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        positionReady = false
        trackingStatus = "ARKit недоступен, гироскоп работает"
        sessionStarted = false
    }

    func sessionWasInterrupted(_ session: ARSession) {
        positionReady = false
        trackingStatus = "ARKit приостановлен"
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        sessionStarted = false
        startPositionTracking()
    }

    private func projectAim(_ reading: SIMD2<Double>, gain: Double = 1) -> CGPoint {
        let projected: CGPoint
        if let sight = fivePointSight {
            projected = sight.project(reading)
        } else if testHorizontalOnly {
            projected = CGPoint(x: 0.5 + Double(physicalOffset.x) * horizontalSensitivity,
                                y: 0.5 + reading.y)
        } else {
            projected = CGPoint(x: 0.5 + reading.x, y: 0.5 + reading.y)
        }
        let x = 0.5 + (Double(projected.x) - 0.5) * gain
        let y = 0.5 + (Double(projected.y) - 0.5) * gain
        return CGPoint(
            x: min(0.98, max(0.02, x)),
            y: min(0.94, max(0.06, y))
        )
    }

    private func updateAim() {
        // Calibration and sampling always use the unmodified physical pose.
        rawAim = projectAim(rawSightVector())
    }

    private func responsiveAim(at now: CFTimeInterval) -> CGPoint {
        let leadMilliseconds = customAimEnabled ? customLeadMS : responseProfile.leadMs
        let gain = customAimEnabled ? customAimGain : responseProfile.gain
        if leadMilliseconds <= 0 && gain == 1 { return rawAim }
        let lead = responseEstimator.predictedAngles(
            yaw: yawOffset, pitch: pitchOffset,
            now: now, extraMs: leadMilliseconds,
            quietPrediction: quietPredictionEnabled
        )
        return projectAim(
            rawSightVector(yaw: lead.0, pitch: lead.1),
            gain: gain
        )
    }

    private func restartRound() {
        playing = true
        hits = 0
        generated = 0
        ammo = 3
        ducks = []
    }

    func fire() {
        guard playing && ammo > 0 else { return }
        ammo -= 1
        fired = true
        pushAimToNativeViews()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if let i = ducks.firstIndex(where: {
            abs($0.x - aim.x) < 0.08 && abs($0.y - aim.y) < 0.10
        }) {
            ducks.remove(at: i)
            score += 100 * round
            hits += 1
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            self?.fired = false
            self?.pushAimToNativeViews()
        }
    }

    @objc private func onDisplayFrame(_ displayLink: CADisplayLink) {
        accumulateSightReading(at: CACurrentMediaTime())
        let now = displayLink.targetTimestamp
        let wallNow = CACurrentMediaTime()
        driveLagTest(at: wallNow)
        if wallNow - lastMotionAgeUpdate >= 0.25 {
            if let latestMotionAt {
                motionAgeMS = Int((max(0, wallNow - latestMotionAt) * 1000).rounded())
            }
            lastMotionAgeUpdate = wallNow
        }
        if let start = fpsSampleStart {
            fpsFrames += 1
            let period = now - start
            if period >= 0.85 {
                let measured = Int((Double(fpsFrames) / period).rounded())
                if gameLoopFPS != measured { gameLoopFPS = measured }
                fpsSampleStart = now
                fpsFrames = 0
            }
        } else {
            fpsSampleStart = now
        }
        defer { lastFrameTime = now }
        guard let last = lastFrameTime else {
            setVisualAim(rawAim)
            return
        }
        let delta = CGFloat(min(max(now - last, 0), 1.0 / 15.0))
        // Low-latency mode: no interpolator and no extra frame of intentional lag.
        // Optional smoothing is still available, but never forced.
        let smoothingSeconds = smoothingMilliseconds / 1000.0
        if diagnosticMode == .autoSweep {
            let start = sweepStartTime ?? now
            if sweepStartTime == nil { sweepStartTime = now }
            // Constant-speed horizontal triangle wave; independent of motion/ARKit.
            let cycles = max(0, now - start) / 2.4
            let phase = cycles - floor(cycles)
            let x = phase < 0.5
                ? 0.12 + phase * 1.52
                : 0.88 - (phase - 0.5) * 1.52
            let candidate = CGPoint(x: x, y: 0.5)
            setVisualAim(candidate)
        } else {
            let target = responsiveAim(at: wallNow)
            if smoothingSeconds <= 0 {
                setVisualAim(target)
            } else {
                let weight = 1.0 - exp(-Double(delta) / smoothingSeconds)
                let smoothedAim = CGPoint(
                    x: aim.x + (target.x - aim.x) * CGFloat(weight),
                    y: aim.y + (target.y - aim.y) * CGFloat(weight)
                )
                setVisualAim(smoothedAim)
            }
        }
        tick(delta: delta)
    }

    private func tick(delta: CGFloat) {
        guard playing else { return }
        for i in ducks.indices {
            ducks[i].x += ducks[i].vx * delta
        }
        ducks.removeAll { $0.x < -0.13 || $0.x > 1.13 }
        if ducks.isEmpty {
            if generated >= 10 {
                if hits >= 6 {
                    round += 1
                    restartRound()
                } else {
                    playing = false
                }
            } else {
                let right = Bool.random()
                ducks = [Duck(
                    x: right ? -0.1 : 1.1,
                    y: CGFloat.random(in: 0.2...0.65),
                    vx: right
                        ? 0.2 + CGFloat(round) * 0.02
                        : -0.2 - CGFloat(round) * 0.02
                )]
                generated += 1
                ammo = 3
            }
        }
    }
}
struct DuckArt: View {
    let right: Bool
    var body: some View {
        ZStack {
            Ellipse().fill(.brown).frame(width: 47, height: 31).offset(x: -8, y: 8)
            Ellipse().fill(.orange).frame(width: 27, height: 15).offset(x: -13, y: 5).rotationEffect(.degrees(-25))
            Circle().fill(.green).frame(width: 25, height: 25).offset(x: 21, y: -7)
            Circle().fill(.white).frame(width: 6, height: 6).offset(x: 28, y: -12)
            Ellipse().fill(.yellow).frame(width: 18, height: 8).offset(x: 39, y: 1)
        }
        .scaleEffect(x: right ? 1 : -1, y: 1)
    }
}


struct DisplayRateSample: Equatable {
    var fps = 0
    var screenMaximum = 0
    var isExternal = false
}

final class SceneFrameRateSensor: UIView {
    var onReading: ((DisplayRateSample) -> Void)?
    private var displayLink: CADisplayLink?
    private var attachedScene: UIWindowScene?
    private var firstFrameTime: CFTimeInterval?
    private var count = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        firstFrameTime = nil
        count = 0
        attachedScene = nil
        attachIfPossible()
        // UIWindow and UIWindowScene may not become associated in the same pass.
        DispatchQueue.main.async { [weak self] in self?.attachIfPossible() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if displayLink == nil { attachIfPossible() }
    }

    private func attachIfPossible() {
        guard let scene = window?.windowScene else { return }
        if attachedScene === scene && displayLink != nil { return }
        displayLink?.invalidate()
        displayLink = nil
        attachedScene = scene
        let screen = scene.screen
        let status = DisplayRateSample(
            fps: 0,
            screenMaximum: screen.maximumFramesPerSecond,
            isExternal: screen !== UIScreen.main
        )
        DispatchQueue.main.async { [weak self] in self?.onReading?(status) }

        // This counts display-link callbacks for the UIWindowScene.
        // It does NOT measure unique decoded AirPlay frames on the receiver.
        guard let link = scene.displayLink(target: self,
                                           selector: #selector(onVSync(_:))) else {
            return
        }
        let requested = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: Float(min(30, Int(requested))),
            maximum: requested,
            preferred: requested
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func onVSync(_ link: CADisplayLink) {
        let now = link.timestamp
        guard now.isFinite, now > 0 else { return }
        guard let first = firstFrameTime else {
            firstFrameTime = now
            return
        }
        count += 1
        let elapsed = now - first
        guard elapsed >= 0.85 else { return }
        let measured = Int((Double(count) / elapsed).rounded())
        let screen = attachedScene?.screen
        let sample = DisplayRateSample(
            fps: measured,
            screenMaximum: screen?.maximumFramesPerSecond ?? 0,
            isExternal: screen.map { $0 !== UIScreen.main } ?? false
        )
        onReading?(sample)
        firstFrameTime = now
        count = 0
    }

    deinit {
        displayLink?.invalidate()
    }
}

struct SceneFrameRateProbe: UIViewRepresentable {
    let onReading: (DisplayRateSample) -> Void

    func makeUIView(context: Context) -> SceneFrameRateSensor {
        let view = SceneFrameRateSensor(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onReading = onReading
        return view
    }

    func updateUIView(_ uiView: SceneFrameRateSensor, context: Context) {
        uiView.onReading = onReading
    }
}


@MainActor final class WeakAimReticle {
    weak var view: NativeAimReticleView?
    init(_ view: NativeAimReticleView) { self.view = view }
}

// No SwiftUI state changes, implicit Core Animation motion or layout
// recomputation during the 120 Hz aim update. The iPhone + AirPlay surfaces
// each get their own reticle layer, driven directly from the same game loop.
@MainActor final class NativeAimReticleView: UIView {
    private let cross = CAShapeLayer()
    private var normalizedAim = CGPoint(x: 0.5, y: 0.5)
    private var lastFired = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        let path = UIBezierPath(
            arcCenter: CGPoint(x: 32, y: 32), radius: 20,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        )
        path.move(to: CGPoint(x: 3, y: 32))
        path.addLine(to: CGPoint(x: 61, y: 32))
        path.move(to: CGPoint(x: 32, y: 3))
        path.addLine(to: CGPoint(x: 32, y: 61))
        cross.path = path.cgPath
        cross.fillColor = UIColor.clear.cgColor
        cross.strokeColor = UIColor.white.cgColor
        cross.lineWidth = 3
        cross.contentsScale = UIScreen.main.scale
        cross.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        cross.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.addSublayer(cross)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLayerLocation()
    }

    private func updateLayerLocation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cross.position = CGPoint(
            x: bounds.width * normalizedAim.x,
            y: bounds.height * normalizedAim.y
        )
        cross.strokeColor = (lastFired ? UIColor.systemRed : UIColor.white).cgColor
        CATransaction.commit()
    }

    func setAim(_ aim: CGPoint, fired: Bool) {
        normalizedAim = aim
        lastFired = fired
        updateLayerLocation()
    }
}

struct NativeAimReticle: UIViewRepresentable {
    @ObservedObject var game: Game

    func makeUIView(context: Context) -> NativeAimReticleView {
        let view = NativeAimReticleView(frame: .zero)
        game.registerReticle(view)
        return view
    }

    func updateUIView(_ uiView: NativeAimReticleView, context: Context) {
        game.registerReticle(uiView)
    }
}


// The white patch on the iPhone and on the AirPlay surface uses the same
// instantaneous command, with implicit Core Animation animations disabled.
// No screen's actual photon timing is measured inside this application.
@MainActor final class WeakLagFlash {
    weak var view: NativeLagFlashView?
    init(_ view: NativeLagFlashView) { self.view = view }
}

@MainActor final class NativeLagFlashView: UIView {
    private var lastBright: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.borderColor = UIColor(white: 0.35, alpha: 1).cgColor
        layer.borderWidth = 2
        isUserInteractionEnabled = false
        isOpaque = true
    }

    required init?(coder: NSCoder) { fatalError("Storyboard is unsupported") }

    func setBright(_ bright: Bool) {
        guard lastBright != bright else { return }
        lastBright = bright
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = (bright ? UIColor.white : UIColor.black).cgColor
        CATransaction.commit()
    }
}

struct LagFlashPatch: UIViewRepresentable {
    @ObservedObject var game: Game

    func makeUIView(context: Context) -> NativeLagFlashView {
        let view = NativeLagFlashView(frame: .zero)
        game.registerLagFlashView(view)
        return view
    }

    func updateUIView(_ uiView: NativeLagFlashView, context: Context) {
        game.registerLagFlashView(uiView)
    }
}

struct LagFlashPanel: View {
    @ObservedObject var game: Game
    let screenName: String

    var body: some View {
        VStack(spacing: 12) {
            Text("AIRPLAY LATENCY LAB · \(screenName)")
                .font(.system(size: 18, weight: .black, design: .monospaced))
                .foregroundStyle(.yellow)
                .minimumScaleFactor(0.55)
                .lineLimit(1)
                .padding(.top, 14)
            Text(game.lagTestPulseIndex == 0
                 ? "ПОДГОТОВКА · 3 СЕК"
                 : "ИМПУЛЬС №\(game.lagTestPulseIndex)")
                .font(.system(size: 18, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
            LagFlashPatch(game: game)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("БЕЛАЯ ВСПЫШКА КАЖДУЮ СЕКУНДУ")
                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .padding(.bottom, 14)
        }
        .padding(.horizontal, 10)
        .background(Color.black)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TVGame: View {
    @ObservedObject var game: Game
    let isExternalSurface: Bool
    @State private var displayRate = DisplayRateSample()

    init(game: Game, isExternalSurface: Bool = false) {
        self.game = game
        self.isExternalSurface = isExternalSurface
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if game.lagTestActive && isExternalSurface {
                    LagFlashPanel(game: game, screenName: "ТЕЛЕВИЗОР")
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if let target = game.calibrationPoint,
                   let step = game.calibrationStep {
                    Color(red: 0.055, green: 0.085, blue: 0.13)

                    // High contrast target on the actual AirPlay television,
                    // not a software crosshair to aim with.
                    let diameter = max(18, min(84, geo.size.height * 0.17))
                    ZStack {
                        Circle()
                            .stroke(Color.yellow, lineWidth: 4)
                            .frame(width: diameter, height: diameter)
                        Circle()
                            .fill(.yellow)
                            .frame(width: diameter * 0.15, height: diameter * 0.15)
                        Rectangle()
                            .fill(.yellow)
                            .frame(width: diameter * 1.4, height: 2)
                        Rectangle()
                            .fill(.yellow)
                            .frame(width: 2, height: diameter * 1.4)
                    }
                    .shadow(color: .yellow.opacity(0.5), radius: 12)
                    .position(x: geo.size.width * target.x,
                              y: geo.size.height * target.y)

                    VStack(spacing: 8) {
                        Text("НАВОДИ IPHONE НА ЖЁЛТУЮ ТОЧКУ")
                            .font(.system(size: min(30, max(11, geo.size.height * 0.04)),
                                          weight: .black))
                            .foregroundStyle(.white)
                        Spacer()
                        Text("\(step + 1)/5 · \(game.calibrationPointName)")
                            .font(.system(size: min(28, max(12, geo.size.height * 0.036)),
                                          weight: .black))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .padding(max(8, geo.size.height * 0.035))
                } else {
                    LinearGradient(colors: [
                        .cyan, Color(red: 0.25, green: 0.62, blue: 0.87)
                    ], startPoint: .top, endPoint: .bottom)
                    Circle()
                        .fill(.white.opacity(0.85))
                        .frame(width: 120, height: 40)
                        .position(x: geo.size.width * 0.2, y: geo.size.height * 0.2)
                    Circle()
                        .fill(.white.opacity(0.8))
                        .frame(width: 160, height: 46)
                        .position(x: geo.size.width * 0.73, y: geo.size.height * 0.3)
                    Ellipse()
                        .fill(Color(red: 0.08, green: 0.42, blue: 0.19))
                        .frame(width: geo.size.width * 1.6,
                               height: geo.size.height * 0.6)
                        .position(x: geo.size.width * 0.5, y: geo.size.height * 1.03)
                    ForEach(game.ducks) { duck in
                        DuckArt(right: duck.vx > 0)
                            .position(x: geo.size.width * duck.x,
                                      y: geo.size.height * duck.y)
                    }
                    if game.useNativeReticle {
                        NativeAimReticle(game: game)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .allowsHitTesting(false)
                    } else {
                        ZStack {
                            Circle()
                                .stroke(game.fired ? .red : .white, lineWidth: 3)
                                .frame(width: 41, height: 41)
                            Rectangle().fill(.white).frame(width: 58, height: 2)
                            Rectangle().fill(.white).frame(width: 2, height: 58)
                        }
                        .position(x: geo.size.width * game.swiftUIAim.x,
                                  y: geo.size.height * game.swiftUIAim.y)
                    }

                    VStack {
                        HStack {
                            Text("DUCK AIRPLAY")
                            Spacer()
                            Text("РАУНД \(game.round)  ПОПАДАНИЯ \(game.hits)/10  ОЧКИ \(game.score)")
                        }
                        .font(.system(size: 22, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                        .shadow(radius: 3)
                        Spacer()
                        if !game.playing {
                            Text(game.calibrated
                                 ? "ПРОВЕРЬ ПРИЦЕЛ · НАЧНИ ИГРУ НА IPHONE"
                                 : "ВЫПОЛНИ КАЛИБРОВКУ НА IPHONE")
                                .font(.system(size: 22, weight: .black))
                                .foregroundStyle(.white)
                                .padding(12)
                                .background(.black.opacity(0.65))
                        }
                    }
                    .padding(24)
                }
            }
            .clipped()
            .background(alignment: .topLeading) {
                SceneFrameRateProbe { newRate in
                    if displayRate != newRate {
                        displayRate = newRate
                    }
                }
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if !game.lagTestActive {
                    VStack(alignment: .trailing, spacing: 2) {
                    Text("ЦИКЛ: \(game.gameLoopFPS) FPS · ЦЕЛЬ \(game.gameLoopTargetFPS)")
                    Text(displayRate.fps > 0
                         ? "VSYNC СЦЕНЫ: \(displayRate.fps) FPS"
                         : "VSYNC СЦЕНЫ: нет данных")
                    Text(displayRate.screenMaximum > 0
                         ? "ЛИМИТ СЦЕНЫ: \(displayRate.screenMaximum) Гц"
                         : "ЛИМИТ СЦЕНЫ: нет данных")
                    Text("MOTION: \(game.measuredMotionHz) Гц · \(game.motionAgeMS) мс")
                    Text("AR: \(game.measuredARHz) Гц")
                    Text("ПРИЦЕЛ: \(game.diagnosticMode.rawValue)")
                    Text(isExternalSurface ? "ПОВЕРХНОСТЬ: AIRPLAY" : "ПОВЕРХНОСТЬ: iPHONE")
                        .foregroundStyle(.yellow)
                    if isExternalSurface {
                        Text("ПОТОК AIRPLAY: не измеряется")
                            .foregroundStyle(.yellow)
                    }
                }
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 6))
                    .padding(5)
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

struct Phone: View {
    @StateObject private var game = Game()
    @State private var triggerHeld = false
    @State private var captureHeld = false
    @State private var showFineTuning = false

    private var shotTrigger: some View {
        RoundedRectangle(cornerRadius: 32)
            .fill(triggerHeld ? Color(red: 0.72, green: 0.07, blue: 0.07) : .red)
            .overlay {
                VStack(spacing: 12) {
                    Image(systemName: "scope")
                        .font(.system(size: 42, weight: .bold))
                    Text("ОГОНЬ")
                        .font(.system(size: 32, weight: .black))
                    Text("НАЖМИ БОЛЬШИМ ПАЛЬЦЕМ")
                        .font(.system(size: 10, weight: .bold))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
            }
            .contentShape(RoundedRectangle(cornerRadius: 32))
            .accessibilityLabel("Огонь")
            .accessibilityHint("Выстрел при касании")
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        // Fire immediately on touch-down, before the thumb
                        // can move the phone while depressing a normal button.
                        guard !triggerHeld else { return }
                        triggerHeld = true
                        game.fire()
                    }
                    .onEnded { _ in
                        triggerHeld = false
                    }
            )
    }


    private var calibrationControls: some View {
        VStack(spacing: 14) {
            Text("ШАГ \( (game.calibrationStep ?? 0) + 1) ИЗ 5")
                .font(.title2.bold())
                .foregroundStyle(.yellow)
            Text(game.calibrationPointName)
                .font(.title.bold())
            Text("Смотри на телевизор. Направь на точку сам телефон, как пистолет, а НЕ программный прицел.")
                .font(.footnote)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "hand.point.right.fill")
                        .font(.title2)
                    Text("ДЕРЖИ\nПРАВОЙ\nРУКОЙ")
                        .font(.caption.bold())
                    Text("Удержи\n~0,5 с")
                        .font(.caption2)
                }
                .frame(width: 82, alignment: .leading)
                RoundedRectangle(cornerRadius: 30)
                    .fill(captureHeld ? .orange : .yellow)
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "scope")
                                .font(.system(size: 38, weight: .bold))
                            Text("ЗАПИСАТЬ\nТОЧКУ")
                                .font(.title3.bold())
                                .multilineTextAlignment(.center)
                            Text("БОЛЬШИМ ПАЛЬЦЕМ")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(.black)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 30))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                guard !captureHeld else { return }
                                captureHeld = true
                                game.captureCalibrationPoint()
                            }
                            .onEnded { _ in
                                captureHeld = false
                            }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 210)
            Text(game.calibrationMessage)
                .font(.footnote.bold())
                .foregroundStyle(.yellow)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Button("ОТМЕНИТЬ КАЛИБРОВКУ") {
                game.cancelFivePointCalibration()
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var liveDiagnosticControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 5) {
                ForEach(AimDiagnosticMode.allCases, id: \.self) { mode in
                    Button {
                        game.setAimDiagnosticMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(game.diagnosticMode == mode ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                game.diagnosticMode == mode
                                    ? Color.cyan
                                    : Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 6) {
                ForEach([60, 120], id: \.self) { fps in
                    Button {
                        game.setGameLoopTargetFPS(fps)
                    } label: {
                        Text("\(fps) FPS")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(game.gameLoopTargetFPS == fps ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                game.gameLoopTargetFPS == fps
                                    ? Color.cyan
                                    : Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 6) {
                Button {
                    game.setNativeReticle(false)
                } label: {
                    Text("SwiftUI")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(game.useNativeReticle ? Color.white : Color.black)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(game.useNativeReticle
                                    ? Color.white.opacity(0.12) : Color.cyan,
                                    in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                Button {
                    game.setNativeReticle(true)
                } label: {
                    Text("Core Animation")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(game.useNativeReticle ? Color.black : Color.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(game.useNativeReticle
                                    ? Color.cyan : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("ОТКЛИК ПРИЦЕЛА")
                    .font(.system(size: 12, weight: .bold))
                HStack(spacing: 5) {
                    ForEach(AimResponseProfile.allCases, id: \.self) { profile in
                        Button {
                            game.setResponseProfile(profile)
                        } label: {
                            Text(profile.rawValue)
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(!game.customAimEnabled && game.responseProfile == profile ? Color.black : Color.white)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(
                                    !game.customAimEnabled && game.responseProfile == profile
                                        ? Color.cyan
                                        : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("ЭКСПЕРИМЕНТ: отдельная чувствительность и прогноз")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Чувствительность")
                    .font(.system(size: 11, weight: .bold))
                HStack(spacing: 5) {
                    ForEach([1.0, 1.12, 1.30, 1.50], id: \.self) { gain in
                        Button {
                            game.setCustomGain(gain)
                        } label: {
                            Text(String(format: "%.2f×", gain))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(game.customAimEnabled && game.customAimGain == gain ? Color.black : Color.white)
                                .frame(maxWidth: .infinity, minHeight: 37)
                                .background(
                                    game.customAimEnabled && game.customAimGain == gain ? Color.cyan : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("Упреждение, мс")
                    .font(.system(size: 11, weight: .bold))
                HStack(spacing: 4) {
                    ForEach([0.0, 15.0, 30.0, 45.0, 60.0], id: \.self) { ms in
                        Button {
                            game.setCustomLead(ms)
                        } label: {
                            Text(String(format: "%.0f", ms))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(game.customAimEnabled && game.customLeadMS == ms ? Color.black : Color.white)
                                .frame(maxWidth: .infinity, minHeight: 37)
                                .background(
                                    game.customAimEnabled && game.customLeadMS == ms ? Color.cyan : Color.white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(game.customAimEnabled
                     ? String(format: "Эксперимент: %.2f× · до %.0f мс", game.customAimGain, game.customLeadMS)
                     : String(format: "Пресет: %.2f× · до %.0f мс",
                              game.responseProfile.gain, game.responseProfile.leadMs))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.cyan)
                HStack(spacing: 5) {
                    Button {
                        game.setQuietPrediction(false)
                    } label: {
                        Text("Прямой прогноз")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(!game.quietPredictionEnabled ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                !game.quietPredictionEnabled ? Color.cyan : Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                    }
                    .buttonStyle(.plain)
                    Button {
                        game.setQuietPrediction(true)
                    } label: {
                        Text("Меньше дрожи")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(game.quietPredictionEnabled ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                game.quietPredictionEnabled ? Color.cyan : Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                    }
                    .buttonStyle(.plain)
                }
                Text("Антидрожание уменьшает только предсказанный сдвиг при медленных колебаниях. Реальное движение руки и калибровка не фильтруются.")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                Text("136 мс — измерение с камерой, а НЕ заданный прогноз. Упреждение уменьшается при неуверенной скорости и выключается при покое.")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Выбрано: \(game.diagnosticMode.rawValue) · \(game.gameLoopTargetFPS) FPS  |  Фактически: \(game.gameLoopFPS) FPS  |  Смен: \(game.diagnosticControlRevision)")
            Text(game.useNativeReticle
                 ? "Рендер: Core Animation · прямое обновление слоя"
                 : "Рендер: SwiftUI · обновление всего представления")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.cyan)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var setupControls: some View {
        ScrollView {
            VStack(alignment: .trailing, spacing: 12) {
                Text("Держи iPhone ПРАВОЙ рукой, как пистолет. Уложи большой палец на ту часть экрана, где будет спуск. Направь телефон на центр телевизора и откалибруй в этом же хвате.")
                    .font(.footnote)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    game.startFivePointCalibration()
                } label: {
                    Text("КАЛИБРОВКА ПО 5 ТОЧКАМ")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 62)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!game.canCalibrate)

                if !game.calibrationQuality.isEmpty {
                    Text(game.calibrationQuality)
                        .font(.footnote.bold())
                        .foregroundStyle(.green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if game.calibrated {
                    Text("Сбоев отслеживания ARKit: \(game.trackingLossCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button {
                    game.recenter()
                } label: {
                    Text("БЫСТРАЯ ЦЕНТРОВКА (1 ТОЧКА)")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.bordered)
                .disabled(!game.canCalibrate)

                Button {
                    game.startLagTest()
                } label: {
                    VStack(spacing: 5) {
                        Text("ИЗМЕРИТЬ ЗАДЕРЖКУ AIRPLAY")
                            .font(.subheadline.bold())
                        Text("Синхронные вспышки iPhone и ТВ")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 68)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)

                Button {
                    game.begin()
                } label: {
                    Text(game.calibrated ? "НАЧАТЬ ИГРУ" : "СНАЧАЛА КАЛИБРОВКА")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 62)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!game.calibrated)

                VStack(alignment: .leading, spacing: 8) {
                    Text("ЛАБОРАТОРИЯ ПЛАВНОСТИ")
                        .font(.subheadline.bold())
                    liveDiagnosticControls
                    Text("Core Motion: \(game.measuredMotionHz) Гц · возраст \(game.motionAgeMS) мс")
                        .font(.caption.monospacedDigit())
                    Text("ARKit: \(game.measuredARHz) Гц")
                        .font(.caption.monospacedDigit())
                    Text("Автотест двигает прицел без датчиков. Гироскоп исключает смещение ARKit, поэтому точность старой калибровки может измениться.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(11)
                .background(Color.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Сглаживание прицела")
                            .font(.subheadline.bold())
                        Spacer()
                        Text(game.smoothingMilliseconds == 0
                             ? "ВЫКЛ · 0 мс"
                             : String(format: "%.0f мс", game.smoothingMilliseconds))
                            .font(.subheadline.monospacedDigit().bold())
                            .foregroundStyle(game.smoothingMilliseconds == 0 ? .green : .yellow)
                    }
                    Slider(value: $game.smoothingMilliseconds, in: 0...75, step: 5)
                        .tint(.cyan)
                    Text("0 мс = без программной фильтрации прицела. Меняется даже после калибровки по пяти точкам.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Toggle("Дополнительная стабилизация ARKit по горизонтали",
                           isOn: $game.stabilizeLateralMotion)
                        .font(.caption)
                        .tint(.cyan)
                    Text("По умолчанию выключена. Включай только если горизонтальное положение заметно дрожит.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(11)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))

                DisclosureGroup(isExpanded: $showFineTuning) {
                    VStack(spacing: 14) {
                        HStack {
                            Text("Сдвиг руки вправо/влево")
                            Spacer()
                            Text(String(format: "%.1f", game.horizontalSensitivity))
                        }
                        .font(.caption)
                        Slider(value: $game.horizontalSensitivity, in: 0.5...5.0, step: 0.1)
                            .tint(.cyan)

                        HStack {
                            Text("Поворот запястья вправо/влево")
                            Spacer()
                            Text(String(format: "%.2f", game.horizontalYawSensitivity))
                        }
                        .font(.caption)
                        Slider(value: $game.horizontalYawSensitivity, in: 0...1.5, step: 0.05)
                            .tint(.cyan)

                        HStack {
                            Text("Сдвиг вверх/вниз")
                            Spacer()
                            Text(String(format: "%.1f", game.translationSensitivity))
                        }
                        .font(.caption)
                        Slider(value: $game.translationSensitivity, in: 0.6...3.0, step: 0.1)
                            .tint(.cyan)

                        Toggle("Инверсия бокового смещения", isOn: $game.invertHorizontalTranslation)
                            .font(.caption)
                            .tint(.cyan)
                        Toggle("Тест: только боковой сдвиг", isOn: $game.testHorizontalOnly)
                            .font(.caption)
                            .tint(.cyan)
                        Text("Тест отключает реакцию на поворот влево-вправо; он работает только до запуска игры.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        if game.positionReady {
                            Text(String(format: "ARKit: X %.1f см · Y %d см · поворот %.1f°",
                                        game.lateralCm, game.positionYcm, game.yawDegrees))
                                .font(.caption.monospacedDigit())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 8)
                    .disabled(!game.calibrationQuality.isEmpty)
                } label: {
                    Text("Тонкая настройка прицела")
                        .font(.subheadline.bold())
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .scrollIndicators(.hidden)
    }

    var body: some View {
        VStack(spacing: 12) {
            Text("DUCK AIRPLAY")
                .font(.system(size: 26, weight: .black))
            Text(game.playing ? "РЕЖИМ ПИСТОЛЕТА · ПРАВАЯ РУКА" : "КАЛИБРОВКА ПИСТОЛЕТА")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            // The live preview is shown on both iPhone and AirPlay.
            TVGame(game: game)
                .frame(height: game.playing ? 128 : 155)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            HStack {
                Text("Раунд \(game.round)")
                Spacer()
                Text("Очки \(game.score)")
                Spacer()
                Text("Патроны \(game.ammo)")
            }
            .font(.subheadline.bold())

            if game.calibrationStep != nil {
                calibrationControls
            } else if game.playing {
                VStack(spacing: 10) {
                    liveDiagnosticControls
                        .padding(10)
                        .background(Color.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                    HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 9) {
                        Image(systemName: "hand.point.right.fill")
                            .font(.title2)
                        Text("ПРАВАЯ\nРУКА")
                            .font(.caption.bold())
                        Text("Целься\nна ТВ")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .frame(width: 82, alignment: .leading)

                    // The entire large right-side surface is a trigger,
                    // so the thumb can fire without looking at the iPhone.
                    shotTrigger
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                setupControls
            }

            Text(game.trackingStatus)
                .font(.caption.bold())
                .foregroundColor(game.positionReady ? .green : .orange)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.07, green: 0.09, blue: 0.12))
        .overlay {
            if game.lagTestActive {
                VStack(spacing: 10) {
                    Text("АВТОИЗМЕРЕНИЕ КАМЕРОЙ IPHONE")
                        .font(.system(size: 16, weight: .black, design: .monospaced))
                        .foregroundStyle(.yellow)
                        .minimumScaleFactor(0.8)
                        .lineLimit(1)
                    Text("Держи ЗАДНЮЮ камеру направленной на центр телевизора. Никаких других устройств не нужно.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                    LagFlashPanel(game: game, screenName: "IPHONE")
                        .frame(maxWidth: .infinity, maxHeight: 145)
                    VStack(spacing: 5) {
                        Text("Подтверждено: \(game.lagCameraSampleCount) · отброшено: \(game.lagCameraRejected)")
                            .font(.headline.bold())
                            .font(.headline.bold())
                        Text(game.lagCameraSampleCount > 0
                             ? String(format: "ЗАДЕРЖКА ≈ %.0f мс", game.lagCameraMedianMS)
                             : "ЗАДЕРЖКА: НЕТ ДАННЫХ")
                            .font(.system(size: 28, weight: .black, design: .monospaced))
                            .foregroundStyle(game.lagCameraSampleCount > 0 ? .green : .orange)
                            .minimumScaleFactor(0.7)
                            .lineLimit(1)
                        Text("Качество: \(game.lagCameraQuality)")
                            .font(.subheadline.bold())
                            .foregroundStyle(game.lagCameraSampleCount >= 8 ? .green : .orange)
                        if game.lagCameraSampleCount > 1 {
                            Text("Центральные 50%: \(game.lagCameraIQRMS) мс")
                                .font(.caption.monospacedDigit())
                            Text("Полный диапазон: \(game.lagCameraRangeMS) мс")
                                .font(.caption.monospacedDigit())
                            Text(String(format: "Вкл %.0f мс · выкл %.0f мс",
                                         game.lagCameraOnMedianMS, game.lagCameraOffMedianMS))
                                .font(.caption.monospacedDigit())
                            Text("Последние (№ → мс): \(game.lagCameraRecentPulses)")
                                .font(.caption2.monospacedDigit())
                                .multilineTextAlignment(.center)
                        }
                        Text(String(format: "Камера: %.0f · фон: %.0f (яркость 0–255)",
                                    game.lagCameraBrightness, game.lagCameraDarkness))
                            .font(.caption.monospacedDigit())
                        Text(game.lagCameraMessage)
                            .font(.footnote.bold())
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.cyan)
                    }
                    .frame(maxWidth: .infinity)
                    Spacer(minLength: 0)
                    Button {
                        game.stopLagTest()
                    } label: {
                        Text("ОСТАНОВИТЬ ТЕСТ")
                            .font(.headline.bold())
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    Text("Показано время от команды приложения до обнаружения света камерой. Включает погрешность камеры и не равно задержке движения руки.")
                        .font(.system(size: 11, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                }
                .padding(12)
                .background(Color.black)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear { game.prepareTracking() }
        .onChange(of: game.playing) { _, playing in
            if !playing { triggerHeld = false }
        }
        .sceneAccessory {
            ExternalNonInteractiveAccessory { TVGame(game: game, isExternalSurface: true) }
        }
    }
}
@main struct AirDuckApp: App {
    var body: some Scene { WindowGroup { Phone() } }
}
