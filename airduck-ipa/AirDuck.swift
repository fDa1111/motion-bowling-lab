import SwiftUI
import CoreMotion
import UIKit

struct Duck: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
}

@MainActor final class Game: NSObject, ObservableObject {
    @Published var ducks: [Duck] = []
    @Published var aim = CGPoint(x: 0.5, y: 0.5)
    @Published var score = 0
    @Published var round = 1
    @Published var hits = 0
    @Published var ammo = 3
    @Published var playing = false
    @Published var fired = false
    private var generated = 0
    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    private let motion = CMMotionManager()
    private var centerYaw: Double?
    private var centerPitch: Double?
    var sensitivity = 0.75

    func begin() {
        score = 0; round = 1; restartRound()
        guard displayLink == nil else { return }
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
            motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
                guard let self, let m else { return }
                if self.centerYaw == nil { self.centerYaw = m.attitude.yaw; self.centerPitch = m.attitude.pitch }
                let dx = atan2(sin(m.attitude.yaw - (self.centerYaw ?? 0)), cos(m.attitude.yaw - (self.centerYaw ?? 0)))
                let dy = m.attitude.pitch - (self.centerPitch ?? 0)
                self.aim = CGPoint(x: min(0.98,max(0.02,0.5 - dx * self.sensitivity)), y: min(0.94,max(0.06,0.5 - dy * self.sensitivity)))
            }
        }
    }
    func recenter() {
        guard let m = motion.deviceMotion else { return }
        centerYaw = m.attitude.yaw; centerPitch = m.attitude.pitch
        aim = CGPoint(x: 0.5, y: 0.5)
    }
    private func restartRound() {
        playing = true; hits = 0; generated = 0; ammo = 3; ducks = []
    }
    func fire() {
        guard playing && ammo > 0 else { return }
        ammo -= 1
        fired = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if let i = ducks.firstIndex(where: { abs($0.x - aim.x) < 0.08 && abs($0.y - aim.y) < 0.10 }) {
            ducks.remove(at: i); score += 100 * round; hits += 1
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in self?.fired = false }
    }
    @objc private func onDisplayFrame(_ displayLink: CADisplayLink) {
        let now = displayLink.targetTimestamp
        defer { lastFrameTime = now }
        guard let last = lastFrameTime else { return }
        let delta = CGFloat(min(max(now - last, 0), 1.0 / 15.0))
        tick(delta: delta)
    }
    private func tick(delta: CGFloat) {
        guard playing else { return }
        for i in ducks.indices { ducks[i].x += ducks[i].vx * delta }
        ducks.removeAll { $0.x < -0.13 || $0.x > 1.13 }
        if ducks.isEmpty {
            if generated >= 10 {
                if hits >= 6 { round += 1; restartRound() } else { playing = false }
            } else {
                let right = Bool.random()
                ducks = [Duck(x: right ? -0.1 : 1.1, y: CGFloat.random(in: 0.2...0.65), vx: right ? 0.2 + CGFloat(round) * 0.02 : -0.2 - CGFloat(round) * 0.02)]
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
                        Text("НАЖМИ ИГРАТЬ НА IPHONE").font(.system(size: 34, weight: .black)).foregroundStyle(.white).padding(20).background(.black.opacity(0.65))
                    }
                }.padding(24)
            }.clipped()
        }
    }
}

struct Phone: View {
    @StateObject private var game = Game()
    var body: some View {
        VStack(spacing: 20) {
            Text("DUCK AIRPLAY").font(.system(size: 29, weight: .black))
            Text("Подключи AirPlay и используй iPhone как пистолет").multilineTextAlignment(.center)
            TVGame(game: game).frame(height: 185).clipShape(RoundedRectangle(cornerRadius: 16))
            HStack { Text("Раунд: \(game.round)"); Spacer(); Text("Очки: \(game.score)"); Spacer(); Text("Патроны: \(game.ammo)") }.font(.headline)
            Button("НАЧАТЬ ИГРУ") { game.begin() }.font(.headline).buttonStyle(.borderedProminent)
            Button { game.fire() } label: {
                Text("ОГОНЬ").font(.system(size: 29, weight: .black)).frame(width: 165, height: 165).background(.red, in: Circle()).foregroundColor(.white)
            }.disabled(!game.playing)
            Button("ЦЕНТРОВАТЬ ПРИЦЕЛ") { game.recenter() }.buttonStyle(.bordered)
            Text("Наведи верх iPhone на центр ТВ, нажми калибровку и стреляй.").font(.footnote).multilineTextAlignment(.center)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(red: 0.07, green: 0.09, blue: 0.12))
        .foregroundColor(.white).preferredColorScheme(.dark)
        .sceneAccessory { ExternalNonInteractiveAccessory { TVGame(game: game) } }
    }
}

@main struct AirDuckApp: App {
    var body: some Scene { WindowGroup { Phone() } }
}
