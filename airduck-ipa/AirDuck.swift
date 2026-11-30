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

@MainActor final class Game: NSObject, ObservableObject, ARSessionDelegate {
    @Published var ducks: [Duck] = []
    @Published var aim = CGPoint(x: 0.5, y: 0.5)
    @Published var score = 0
    @Published var round = 1
    @Published var hits = 0
    @Published var ammo = 3
    @Published var playing = false
    @Published var calibrated = false
    @Published var smoothingMilliseconds: Double = 24
    @Published var fired = false
    @Published var trackingStatus = "6DoF готов к запуску"
    @Published var positionReady = false
    @Published var positionXcm = 0
    @Published var positionYcm = 0
    @Published var translationSensitivity = 1.6
    @Published var horizontalSensitivity = 2.4
    @Published var invertHorizontalTranslation = false
    @Published var testHorizontalOnly = false
    @Published var yawDegrees = 0.0
    @Published var lateralCm = 0.0

    private var generated = 0
    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    private let motion = CMMotionManager()
    private let arSession = ARSession()
    private var sessionStarted = false
    private var centerYaw: Double?
    private var centerPitch: Double?
    private var yawOffset = 0.0
    private var pitchOffset = 0.0
    private var arReferencePosition: simd_float3?
    private var arReferenceRight: simd_float3?
    private var physicalOffset = CGPoint.zero
    private var smoothedLateralMeters: Double?
    private var previousARFrameTime: TimeInterval?
    private var rawAim = CGPoint(x: 0.5, y: 0.5)
    private let angleSensitivity = 0.75

    func begin() {
        guard calibrated, !playing else { return }
        testHorizontalOnly = false
        updateAim()
        score = 0
        round = 1
        restartRound()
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
            let maximumFPS = min(120, max(60, UIScreen.main.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(min(60, maximumFPS)),
                maximum: Float(maximumFPS),
                preferred: Float(maximumFPS)
            )
            link.add(to: .main, forMode: .common)
            displayLink = link

            if motion.isDeviceMotionAvailable {
                motion.deviceMotionUpdateInterval = 1.0 / 120.0
                motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
                    guard let self, let sample else { return }
                    if self.centerYaw == nil {
                        self.centerYaw = sample.attitude.yaw
                        self.centerPitch = sample.attitude.pitch
                    }
                    self.yawOffset = atan2(
                        sin(sample.attitude.yaw - (self.centerYaw ?? 0)),
                        cos(sample.attitude.yaw - (self.centerYaw ?? 0))
                    )
                    self.pitchOffset = sample.attitude.pitch - (self.centerPitch ?? 0)
                    self.yawDegrees = self.yawOffset * (180.0 / .pi)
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
        // Snap immediately to the exact reference at calibration time.
        rawAim = CGPoint(x: 0.5, y: 0.5)
        aim = rawAim
        calibrated = true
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
        switch frame.camera.trackingState {
        case .normal:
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
            let old = smoothedLateralMeters ?? rightMeters
            let difference = abs(rightMeters - old)
            let timeConstant = difference > 0.025 ? 0.012 : 0.045
            let alpha = 1.0 - exp(-dt / timeConstant)
            let filteredRight = old + (rightMeters - old) * alpha
            smoothedLateralMeters = filteredRight

            physicalOffset = CGPoint(x: filteredRight, y: upMeters)
            lateralCm = rightMeters * 100
            positionXcm = Int((filteredRight * 100).rounded())
            positionYcm = Int((upMeters * 100).rounded())
            if !positionReady {
                positionReady = true
                trackingStatus = "6DoF активен: повороты + перемещение"
            }
            updateAim()

        case .limited(let reason):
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

    private func updateAim() {
        let lateralDirection = invertHorizontalTranslation ? -1.0 : 1.0
        let yawContribution = testHorizontalOnly ? 0.0 : yawOffset * angleSensitivity
        let x = 0.5 - yawContribution
            + Double(physicalOffset.x) * horizontalSensitivity * lateralDirection
        let y = 0.5 - pitchOffset * angleSensitivity
            - Double(physicalOffset.y) * translationSensitivity
        rawAim = CGPoint(
            x: min(0.98, max(0.02, x)),
            y: min(0.94, max(0.06, y))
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
        }
    }

    @objc private func onDisplayFrame(_ displayLink: CADisplayLink) {
        let now = displayLink.targetTimestamp
        defer { lastFrameTime = now }
        guard let last = lastFrameTime else {
            aim = rawAim
            return
        }
        let delta = CGFloat(min(max(now - last, 0), 1.0 / 15.0))
        // Frame-rate-independent low-pass filter. Zero is immediate;
        // positive values smooth micro-jitter at the cost of slight latency.
        let smoothingSeconds = smoothingMilliseconds / 1000.0
        let weight = smoothingSeconds <= 0
            ? 1.0
            : 1.0 - exp(-Double(delta) / smoothingSeconds)
        aim = CGPoint(
            x: aim.x + (rawAim.x - aim.x) * CGFloat(weight),
            y: aim.y + (rawAim.y - aim.y) * CGFloat(weight)
        )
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

struct TVGame: View {
    @ObservedObject var game: Game
    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: [.cyan, Color(red: 0.25, green: 0.62, blue: 0.87)], startPoint: .top, endPoint: .bottom)
                Circle().fill(.white.opacity(0.85)).frame(width: 120, height: 40).position(x: geo.size.width * 0.2, y: geo.size.height * 0.2)
                Circle().fill(.white.opacity(0.8)).frame(width: 160, height: 46).position(x: geo.size.width * 0.73, y: geo.size.height * 0.3)
                Ellipse().fill(Color(red: 0.08, green: 0.42, blue: 0.19)).frame(width: geo.size.width * 1.6, height: geo.size.height * 0.6).position(x: geo.size.width * 0.5, y: geo.size.height * 1.03)
                ForEach(game.ducks) { duck in
                    DuckArt(right: duck.vx > 0).position(x: geo.size.width * duck.x, y: geo.size.height * duck.y)
                }
                ZStack {
                    Circle().stroke(game.fired ? .red : .white, lineWidth: 3).frame(width: 41, height: 41)
                    Rectangle().fill(.white).frame(width: 58, height: 2)
                    Rectangle().fill(.white).frame(width: 2, height: 58)
                }.position(x: geo.size.width * game.aim.x, y: geo.size.height * game.aim.y)
                VStack {
                    HStack {
                        Text("DUCK AIRPLAY")
                        Spacer()
                        Text("РАУНД \(game.round)     ПОПАДАНИЯ \(game.hits)/10     ОЧКИ \(game.score)")
                    }.font(.system(size: 22, weight: .black, design: .monospaced)).foregroundColor(.white).shadow(radius: 3)
                    Spacer()
                    if !game.playing {
                        Text(game.calibrated ? "ГОТОВО · НАЧНИ ИГРУ НА iPHONE" : "НАСТРОЙ ПРИЦЕЛ НА iPHONE")
                            .font(.system(size: 22, weight: .black))
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.65))
                    }
                }.padding(24)
            }.clipped()
        }
    }
}

struct Phone: View {
    @StateObject private var game = Game()

    var body: some View {
        VStack(spacing: 11) {
            Text("DUCK AIRPLAY")
                .font(.system(size: 27, weight: .black))
            Text(game.playing
                 ? "Режим стрельбы"
                 : "Настрой прицел перед началом игры")
                .font(.subheadline)

            // The live preview uses the same crosshair as the AirPlay scene.
            // Tracking is already active during calibration, before any ducks fly.
            TVGame(game: game)
                .frame(height: game.playing ? 160 : 190)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            HStack {
                Text("Раунд: \(game.round)")
                Spacer()
                Text("Очки: \(game.score)")
                Spacer()
                Text("Патроны: \(game.ammo)")
            }
            .font(.subheadline.bold())

            if game.playing {
                Spacer(minLength: 8)
                Button { game.fire() } label: {
                    Text("ОГОНЬ")
                        .font(.system(size: 29, weight: .black))
                        .frame(width: 170, height: 170)
                        .background(.red, in: Circle())
                        .foregroundColor(.white)
                }
                Spacer(minLength: 8)
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                Text(game.calibrated
                     ? "Прицел откалиброван. Проверь движение в предварительном просмотре."
                     : "Наведи iPhone на центр телевизора. Прицел уже движется, даже до запуска игры.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)

                Button("ЦЕНТРОВАТЬ ПРИЦЕЛ") { game.recenter() }
                    .buttonStyle(.bordered)
                    .disabled(!game.canCalibrate)

                Button("НАЧАТЬ ИГРУ") { game.begin() }
                    .font(.headline)
                    .buttonStyle(.borderedProminent)
                    .disabled(!game.calibrated)

                VStack(spacing: 8) {
                    HStack {
                        Text("Боковое перемещение")
                        Spacer()
                        Text(String(format: "%.1f", game.horizontalSensitivity))
                    }
                    .font(.caption)
                    Slider(value: $game.horizontalSensitivity, in: 0.5...5.0, step: 0.1)
                        .tint(.cyan)

                    HStack {
                        Text("Перемещение вверх / вниз")
                        Spacer()
                        Text(String(format: "%.1f", game.translationSensitivity))
                    }
                    .font(.caption)
                    Slider(value: $game.translationSensitivity, in: 0.6...3.0, step: 0.1)
                        .tint(.cyan)

                    Toggle("Инверсия бокового перемещения", isOn: $game.invertHorizontalTranslation)
                        .font(.caption)
                        .tint(.cyan)
                    Toggle("Тест: только боковое смещение", isOn: $game.testHorizontalOnly)
                        .font(.caption)
                        .tint(.cyan)
                    Text("В тесте повороты не двигают прицел по горизонтали.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("Сглаживание прицела")
                        Spacer()
                        Text(String(format: "%.0f мс", game.smoothingMilliseconds))
                    }
                    .font(.caption)
                    Slider(value: $game.smoothingMilliseconds, in: 0...75, step: 5)
                        .tint(.cyan)
                    Text("Меньше: быстрее отклик. Больше: меньше дрожание.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                    }
                }
                .scrollIndicators(.hidden)
            }

            Text(game.trackingStatus)
                .font(.footnote.bold())
                .foregroundColor(game.positionReady ? .green : .orange)
                .multilineTextAlignment(.center)
            if game.positionReady && !game.playing {
                Text(String(format: "ARKit: X %.1f см · Y %d см · поворот %.1f°",
                            game.lateralCm, game.positionYcm, game.yawDegrees))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.07, green: 0.09, blue: 0.12))
        .foregroundColor(.white)
        .preferredColorScheme(.dark)
        .onAppear { game.prepareTracking() }
        .sceneAccessory {
            ExternalNonInteractiveAccessory { TVGame(game: game) }
        }
    }
}
@main struct AirDuckApp: App {
    var body: some Scene { WindowGroup { Phone() } }
}
