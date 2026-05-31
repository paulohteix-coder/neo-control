import Foundation
import GameController
import CoreHaptics
import AVFoundation
import Observation

/// Reads a PS5 DualSense (or any extended gamepad) via Apple's GameController
/// framework. Pair the controller in iOS Settings > Bluetooth first.
///
/// Console-style mapping:
///   left stick  X -> roll (strafe)   left stick  Y -> pitch (fwd/back)
///   right stick X -> yaw (rotate)
///   R2 -> climb, L2 -> descend  (throttle = R2 - L2; neither = hover)
@Observable final class Gamepad {
    var connected = false
    var roll = 0.0       // -1 left .. +1 right
    var pitch = 0.0      // -1 back .. +1 forward
    var throttle = 0.0   // -1 down .. +1 up
    var yaw = 0.0        // -1 left .. +1 right
    var takeoffPressed = false
    // L1 is a double-tap button: a single tap bumps landTrigger (land), two taps
    // within doubleTapWindow bump forceLandTrigger (force-land). They're counters
    // so the UI's onChange fires reliably on every gesture.
    var landTrigger = 0
    var forceLandTrigger = 0

    @ObservationIgnored private var l1Down = false
    @ObservationIgnored private var lastL1Press: TimeInterval = 0
    @ObservationIgnored private var pendingLand: DispatchWorkItem?
    private let doubleTapWindow = 0.35
    @ObservationIgnored private var hapticEngine: CHHapticEngine?
    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private let tonePlayer = AVAudioPlayerNode()
    @ObservationIgnored private lazy var toneFmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    /// Per-action feedback so you know a command registered: a tone on the phone
    /// (DualSense's own speaker isn't reachable from iOS) + controller rumble.
    /// Called from DroneLink so both on-screen buttons and R1/L1 trigger it.
    enum Action { case takeoff, land, forceLand }
    func feedback(_ kind: Action) {
        playTone(kind)
        playHaptic(kind)
    }

    private func setupAudio() {
        audioEngine.attach(tonePlayer)
        audioEngine.connect(tonePlayer, to: audioEngine.mainMixerNode, format: toneFmt)
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        try? audioEngine.start()
        tonePlayer.play()
    }

    /// Render a freq/duration pattern (freq 0 = silent gap) and play it.
    private func playTone(_ kind: Action) {
        let segs: [(Double, Double)]
        switch kind {
        case .takeoff:   segs = [(660, 0.09), (0, 0.04), (880, 0.11)]                 // two rising beeps
        case .land:      segs = [(520, 0.16)]                                          // one low beep
        case .forceLand: segs = [(900, 0.07), (0, 0.05), (900, 0.07), (0, 0.05), (900, 0.10)]  // alert ×3
        }
        let total = segs.reduce(0.0) { $0 + $1.1 }
        let n = AVAudioFrameCount(toneFmt.sampleRate * total)
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: toneFmt, frameCapacity: n) else { return }
        buf.frameLength = n
        let ch = buf.floatChannelData![0]
        var idx = 0
        for (freq, dur) in segs {
            let cnt = Int(toneFmt.sampleRate * dur)
            let w = 2 * Double.pi * freq / toneFmt.sampleRate
            for i in 0..<cnt where idx < Int(n) {
                let env = sin(Double.pi * Double(i) / Double(max(cnt, 1)))   // fade in/out, no clicks
                ch[idx] = freq == 0 ? 0 : Float(sin(w * Double(i)) * env * 0.5)
                idx += 1
            }
        }
        if !audioEngine.isRunning { try? audioEngine.start() }
        tonePlayer.scheduleBuffer(buf, completionHandler: nil)
        if !tonePlayer.isPlaying { tonePlayer.play() }
    }

    private func playHaptic(_ kind: Action) {
        guard let engine = hapticEngine else { return }
        func ev(_ t: TimeInterval, _ intensity: Float, _ sharpness: Float) -> CHHapticEvent {
            CHHapticEvent(eventType: .hapticTransient, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ], relativeTime: t)
        }
        let events: [CHHapticEvent]
        switch kind {
        case .takeoff:   events = [ev(0, 0.9, 0.5), ev(0.11, 0.9, 0.5)]
        case .land:      events = [ev(0, 0.7, 0.3)]
        case .forceLand: events = [ev(0, 1, 0.9), ev(0.09, 1, 0.9), ev(0.18, 1, 0.9)]
        }
        do {
            try engine.start()
            let player = try engine.makePlayer(with: CHHapticPattern(events: events, parameters: []))
            try player.start(atTime: 0)
        } catch { }
    }

    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(connect),
            name: .GCControllerDidConnect, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(disconnect),
            name: .GCControllerDidDisconnect, object: nil)
        setupAudio()
        GCController.startWirelessControllerDiscovery {}
        if let c = GCController.controllers().first { bind(c) }
    }

    @objc private func connect(_ n: Notification) {
        if let c = n.object as? GCController { bind(c) }
    }
    @objc private func disconnect() {
        connected = false
        // Safety: a gone controller must read as centered so no stale stick
        // value keeps being sent. Also clear button edge state.
        roll = 0; pitch = 0; throttle = 0; yaw = 0
        takeoffPressed = false
        pendingLand?.cancel(); pendingLand = nil; l1Down = false
        hapticEngine?.stop(); hapticEngine = nil
    }

    private func bind(_ c: GCController) {
        guard let gp = c.extendedGamepad else { return }
        connected = true
        // Set up controller haptics (DualSense supports CoreHaptics via GC).
        if let h = c.haptics {
            hapticEngine = try? h.createEngine(withLocality: .default)
            hapticEngine?.resetHandler = { [weak self] in try? self?.hapticEngine?.start() }
            try? hapticEngine?.start()
        }
        gp.valueChangedHandler = { [weak self] pad, _ in
            guard let self else { return }
            self.roll = Double(pad.leftThumbstick.xAxis.value)        // strafe L/R
            self.pitch = Double(pad.leftThumbstick.yAxis.value)       // fwd/back
            self.yaw = Double(pad.rightThumbstick.xAxis.value)        // rotate
            self.throttle = Double(pad.rightTrigger.value) - Double(pad.leftTrigger.value)  // R2 up / L2 down
            // R1 = takeoff. L1 = land (single tap) / force-land (double tap).
            self.takeoffPressed = pad.rightShoulder.isPressed
            let l1 = pad.leftShoulder.isPressed
            if l1 && !self.l1Down { self.l1Down = true; self.onL1Press() }
            else if !l1 && self.l1Down { self.l1Down = false }
        }
    }

    /// Single L1 tap → land (fired after doubleTapWindow if no 2nd tap);
    /// two taps within the window → force-land immediately, single canceled.
    private func onL1Press() {
        let now = ProcessInfo.processInfo.systemUptime
        if pendingLand != nil, now - lastL1Press < doubleTapWindow {
            pendingLand?.cancel(); pendingLand = nil
            forceLandTrigger += 1
        } else {
            lastL1Press = now
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.landTrigger += 1
                self.pendingLand = nil
            }
            pendingLand = work
            DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
        }
    }
}
