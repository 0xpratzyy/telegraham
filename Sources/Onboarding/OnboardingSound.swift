//
//  OnboardingSound.swift
//  Pidgy
//
//  Onboarding's small sound set (plus a quiet ambient loop under setup): air for the flock, wingbeats for the
//  pigeon, ticks while the launcher types, pops as glass splits, a chime
//  when something connects. All original, synthesized by
//  scripts/generate_onboarding_sounds.py and mastered quiet.
//
//  On by default with a mute button on the stage. Starts muted when the
//  user has turned off "Play user interface sound effects" in macOS, and
//  stays silent inside unit tests.
//

import AVFoundation
import AppKit

@MainActor
final class OnboardingSound: ObservableObject {
    static let shared = OnboardingSound()

    enum Cue: String, CaseIterable {
        case whoosh, flutter, tick, pop, chime, error, keycap, swish, finale

        fileprivate var fileName: String { "onboarding-\(rawValue)" }

        /// Relative level on top of the file's own mastering.
        fileprivate var volume: Float {
            switch self {
            case .tick: return 0.55
            case .swish: return 0.7
            case .pop: return 0.8
            default: return 1
            }
        }

        /// Overlapping voices — ticks and pops stack, others don't need to.
        fileprivate var voices: Int {
            switch self {
            case .tick, .pop: return 4
            default: return 2
            }
        }

        /// Ignore re-triggers closer together than this.
        fileprivate var minimumGap: TimeInterval {
            switch self {
            case .tick: return 0.045
            case .pop: return 0.06
            default: return 0.12
            }
        }
    }

    @Published var isMuted: Bool {
        didSet {
            UserDefaults.standard.set(isMuted, forKey: Self.mutedKey)
            syncAmbient()
        }
    }

    private static let mutedKey = "pidgyOnboardingSoundMuted"
    private var pools: [Cue: [AVAudioPlayer]] = [:]
    private var nextVoice: [Cue: Int] = [:]
    private var lastPlayed: [Cue: Date] = [:]
    private let isSilent: Bool

    // The ambient bed: a seamless pad loop under setup, quiet, faded in and
    // out, and tied to the same mute button as the cues.
    private static let ambientLevel: Float = 0.7
    private var ambient: AVAudioPlayer?
    private var ambientWanted = false

    private init() {
        let defaults = UserDefaults.standard
        isSilent = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if let stored = defaults.object(forKey: Self.mutedKey) as? Bool {
            isMuted = stored
        } else {
            // Respect System Settings → Sound → "Play user interface sound effects".
            let uiSounds = defaults.object(forKey: "com.apple.sound.uiaudio.enabled") as? Int
            isMuted = uiSounds == 0
        }
    }

    /// Load every cue up front so the first play isn't late.
    func preload() {
        guard !isSilent else { return }
        for cue in Cue.allCases { _ = players(for: cue) }
    }

    func play(_ cue: Cue, volume scale: Float = 1) {
        guard !isSilent, !isMuted else { return }
        let now = Date()
        if let last = lastPlayed[cue], now.timeIntervalSince(last) < cue.minimumGap { return }
        lastPlayed[cue] = now
        let pool = players(for: cue)
        guard !pool.isEmpty else { return }
        let index = (nextVoice[cue] ?? 0) % pool.count
        nextVoice[cue] = index + 1
        let player = pool[index]
        player.currentTime = 0
        player.volume = max(0, min(1, cue.volume * scale))
        player.play()
    }

    /// Fade the ambient loop in (about 2.5 s) under setup.
    func startAmbient() {
        ambientWanted = true
        syncAmbient()
    }

    /// Fade it out, e.g. on finish.
    func stopAmbient(fade: TimeInterval = 1.5) {
        ambientWanted = false
        syncAmbient(fade: fade)
    }

    private func syncAmbient(fade: TimeInterval? = nil) {
        guard !isSilent else { return }
        if ambientWanted, !isMuted {
            if ambient == nil {
                let bundle = Bundle.main
                let url = bundle.url(forResource: "onboarding-ambient", withExtension: "wav")
                    ?? bundle.url(forResource: "onboarding-ambient", withExtension: "wav", subdirectory: "Sounds")
                guard let url, let player = try? AVAudioPlayer(contentsOf: url) else { return }
                player.numberOfLoops = -1
                player.volume = 0
                player.prepareToPlay()
                ambient = player
            }
            guard let player = ambient else { return }
            if !player.isPlaying { player.volume = 0; player.play() }
            player.setVolume(Self.ambientLevel, fadeDuration: fade ?? 2.5)
        } else if let player = ambient {
            let duration = fade ?? 0.4
            player.setVolume(0, fadeDuration: duration)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration + 0.1))
                guard let self, player === self.ambient, !(self.ambientWanted && !self.isMuted) else { return }
                player.stop()
                if !self.ambientWanted { self.ambient = nil }
            }
        }
    }

    func toggleMute() {
        isMuted.toggle()
        if !isMuted { play(.pop, volume: 0.8) }
    }

    private func players(for cue: Cue) -> [AVAudioPlayer] {
        if let pool = pools[cue] { return pool }
        let bundle = Bundle.main
        let url = bundle.url(forResource: cue.fileName, withExtension: "wav")
            ?? bundle.url(forResource: cue.fileName, withExtension: "wav", subdirectory: "Sounds")
        guard let url else {
            pools[cue] = []
            return []
        }
        let pool = (0..<cue.voices).compactMap { _ -> AVAudioPlayer? in
            guard let player = try? AVAudioPlayer(contentsOf: url) else { return nil }
            player.prepareToPlay()
            return player
        }
        pools[cue] = pool
        return pool
    }
}
