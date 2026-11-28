//
//  OnboardingPigeon.swift
//  Pidgy
//
//  The pigeon that hosts onboarding. It arrives with the flock and sits on
//  the wordmark as the dot of the i, lifts off and settles on the voice
//  panel's top edge, reacts while you set up (looks at the code you scan,
//  hops when something connects, shakes its head at a typo) and finally
//  flies into the menu bar.
//
//  Every property is plain animatable state; `PigeonSprite` draws it.
//

import AppKit
import SwiftUI

@MainActor
final class PigeonActor: ObservableObject {
    /// The feet, in stage points.
    @Published var x: CGFloat = 0
    @Published var y: CGFloat = 0
    /// Side of the 100-unit art box.
    @Published var size: CGFloat = 104
    @Published var flying = false
    /// Open-wing angle while flying: -15 up … 55 down.
    @Published var wing: CGFloat = 10
    /// Folded-wing lift while perched (a hop raises it).
    @Published var foldedWing: CGFloat = 0
    @Published var showFeet = true
    @Published var opacity: Double = 0
    @Published var tilt: Double = 0
    @Published var headRot: CGFloat = 0
    @Published var headDipY: CGFloat = 0
    @Published var bob: CGFloat = 0
    @Published var hopY: CGFloat = 0
    /// Arc height of the current flight.
    @Published var lift: CGFloat = 0
    /// Vertical squash on landing and take-off.
    @Published var crouch: CGFloat = 1
    /// 1 = facing left (the art's own direction), -1 = facing right.
    @Published var facing: CGFloat = 1
    @Published var shadow: Double = 0
    /// True once the bird is sitting on the panel.
    @Published private(set) var hasLanded = false

    /// Where it sits on the panel.
    private(set) var perch = CGPoint.zero
    /// Where the bird looks while perched, e.g. down at a QR code.
    private var gaze: CGFloat = 0
    private var wingTask: Task<Void, Never>?
    private var reactionTask: Task<Void, Never>?
    private var flightTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?

    static let perchSize: CGFloat = 104

    var point: CGPoint { CGPoint(x: x, y: y) }

    private func move(to point: CGPoint) {
        x = point.x
        y = point.y
    }

    /// Throws when the surrounding task is cancelled, so an interrupted
    /// flight or reaction stops where it is instead of fast-forwarding.
    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .milliseconds(Int(max(0, seconds) * 1000)))
    }

    // MARK: - Film

    /// Among the flock, a short hop to the dot of the wordmark's i.
    /// Runs one flight; starting another cancels it where it is, and the
    /// new one carries on from there.
    private func flight(_ body: @escaping @MainActor (PigeonActor) async throws -> Void) async {
        flightTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await body(self)
        }
        flightTask = task
        await task.value
    }

    func arriveOnWordmark(from start: CGPoint, to tittle: CGPoint, size: CGFloat, duration: Double) async {
        await flight { try await $0.arrive(from: start, to: tittle, size: size, duration: duration) }
    }

    private func arrive(from start: CGPoint, to tittle: CGPoint, size: CGFloat, duration: Double) async throws {
        hasLanded = false
        move(to: start)
        self.size = size
        flying = true
        showFeet = false
        facing = -1
        shadow = 0
        opacity = 0
        withAnimation(.linear(duration: 0.22)) { opacity = 1 }
        startWings(hz: 7)
        withAnimation(.easeInOut(duration: duration)) { move(to: tittle) }
        withAnimation(.easeOut(duration: duration / 2)) { lift = -70 }
        try await pause(duration / 2)
        withAnimation(.easeIn(duration: duration / 2)) { lift = 0 }
        try await pause(duration / 2 - 0.12)
        stopWings(at: 10)
        try await pause(0.1)
        land()
    }

    /// Off the wordmark, up and over, flip at the top, down onto the panel.
    func liftToPerch(_ perch: CGPoint, apex: CGPoint, rise: Double, descend: Double) async {
        await flight { try await $0.lift(to: perch, apex: apex, rise: rise, descend: descend) }
    }

    private func lift(to perch: CGPoint, apex: CGPoint, rise: Double, descend: Double) async throws {
        self.perch = perch
        withAnimation(.easeOut(duration: 0.1)) { crouch = 0.9 }
        try await pause(0.1)
        withAnimation(.easeOut(duration: 0.08)) { crouch = 1 }
        flying = true
        showFeet = false
        shadow = 0
        startWings(hz: 5)
        withAnimation(.timingCurve(0.35, 0, 0.3, 1, duration: rise)) {
            move(to: apex)
            size = Self.perchSize
        }
        withAnimation(.easeOut(duration: rise * 0.6)) { lift = -60 }
        try await pause(rise * 0.6)
        withAnimation(.easeInOut(duration: rise * 0.4)) { lift = 0 }
        try await pause(rise * 0.4 - 0.1)
        // Wings up for the flip, then face the panel.
        stopWings(at: -15)
        withAnimation(.easeInOut(duration: 0.05)) { tilt = 7 }
        try await pause(0.1)
        withAnimation(.easeInOut(duration: 0.07)) { facing = 1 }
        withAnimation(.easeInOut(duration: 0.1).delay(0.08)) { tilt = 0 }
        try await pause(0.12)
        startWings(hz: 6, up: -10, down: 40)
        withAnimation(.easeInOut(duration: descend)) { move(to: perch) }
        try await pause(descend - 0.06)
        stopWings(at: 10)
        land()
        hasLanded = true
        startIdle()
    }

    /// Straight onto the perch: the film was skipped before the bird got
    /// there, or motion is reduced.
    func flyIn(from start: CGPoint, to perch: CGPoint, reduceMotion: Bool) async {
        await flight { try await $0.glide(from: start, to: perch, reduceMotion: reduceMotion) }
    }

    private func glide(from start: CGPoint, to perch: CGPoint, reduceMotion: Bool) async throws {
        self.perch = perch
        reactionTask?.cancel()
        if reduceMotion {
            stopWings(at: 10)
            move(to: perch)
            size = Self.perchSize
            facing = 1
            flying = false
            showFeet = true
            shadow = 1
            opacity = 1
            hasLanded = true
            return
        }
        // Visible already (on the wordmark, or mid-flight): go from there.
        if opacity < 0.5 {
            move(to: start)
            size = Self.perchSize
            facing = 1
            opacity = 0
        }
        tilt = 0
        crouch = 1
        flying = true
        showFeet = false
        shadow = 0
        withAnimation(.easeOut(duration: 0.25)) { opacity = 1 }
        startWings(hz: 6)
        withAnimation(.timingCurve(0.3, 0.6, 0.35, 1, duration: 1.05)) {
            move(to: perch)
            size = Self.perchSize
        }
        withAnimation(.easeOut(duration: 0.5)) { lift = -50; facing = 1 }
        try await pause(0.5)
        withAnimation(.easeIn(duration: 0.5)) { lift = 0 }
        try await pause(0.5)
        stopWings(at: 10)
        land()
        hasLanded = true
        startIdle()
    }

    // MARK: - Reactions

    /// Where to look while perched (degrees; negative = down toward the
    /// content under the panel).
    func look(_ degrees: CGFloat) {
        gaze = degrees
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, reactionTask == nil else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { headRot = degrees }
    }

    /// A small nod — an answer just landed.
    func nod() {
        react { actor in
            withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.09)) { actor.headDipY = 3 }
            try await actor.pause(0.09)
            withAnimation(.easeInOut(duration: 0.09)) { actor.headDipY = 0 }
            try await actor.pause(0.09)
        }
    }

    /// Delighted hop, wing up.
    func hop() {
        guard hasLanded else { return }
        react { actor in
            withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.17)) { actor.hopY = -12; actor.shadow = 0.3 }
            withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.1)) { actor.foldedWing = -30 }
            OnboardingSound.shared.play(.flutter, volume: 0.3)
            try await actor.pause(0.17)
            withAnimation(.timingCurve(0.42, 0, 1, 1, duration: 0.17)) { actor.hopY = 0 }
            try await actor.pause(0.08)
            withAnimation(.easeInOut(duration: 0.15)) { actor.foldedWing = 0 }
            try await actor.pause(0.09)
            withAnimation(.linear(duration: 0.1)) { actor.shadow = 1 }
            withAnimation(.linear(duration: 0.03)) { actor.crouch = 0.92 }
            try await actor.pause(0.03)
            withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) { actor.crouch = 1 }
        }
    }

    /// Head shake — "nope".
    func shake() {
        react { actor in
            for degrees in [-9.0, 9, -7, 6, 0] {
                withAnimation(.easeInOut(duration: 0.08)) { actor.headRot = actor.gaze + CGFloat(degrees) }
                try await actor.pause(0.08)
            }
        }
    }

    /// Look up and away — something is happening in the browser.
    func glance() {
        react { actor in
            withAnimation(.easeOut(duration: 0.3)) { actor.headRot = 14; actor.headDipY = -2 }
            try await actor.pause(1.4)
        }
    }

    private func react(_ body: @escaping @MainActor (PigeonActor) async throws -> Void) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        reactionTask?.cancel()
        reactionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await body(self) } catch { return }
            guard !Task.isCancelled else { return }
            self.reactionTask = nil
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                self.headRot = self.gaze
                self.headDipY = 0
            }
        }
    }

    // MARK: - Finale

    /// Crouch, hop, turn and fly into the menu bar item, shrinking to its
    /// size on the way.
    func flyOut(to target: CGPoint, reduceMotion: Bool) async {
        reactionTask?.cancel()
        stopIdle()
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.3)) { opacity = 0 }
            return
        }
        await flight { try await $0.takeOff(to: target) }
    }

    private func takeOff(to target: CGPoint) async throws {
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.1)) { crouch = 0.9; headRot = 0 }
        try await pause(0.1)
        // Hop with the wings up, turn toward the menu bar.
        flying = true
        stopWings(at: -15)
        withAnimation(.linear(duration: 0.08)) { showFeet = false; shadow = 0 }
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.06)) { crouch = 1 }
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.11)) { hopY = -14 }
        withAnimation(.easeInOut(duration: 0.07).delay(0.06)) { facing = -1 }
        withAnimation(.easeInOut(duration: 0.05).delay(0.04)) { tilt = -7 }
        try await pause(0.12)
        // Take off along an arc toward the item; most of the shrink comes late.
        let duration = 0.9
        startWings(hz: 5)
        withAnimation(.timingCurve(0.3, 0, 0.2, 1, duration: duration)) {
            move(to: target)
            hopY = 0
            tilt = -14
        }
        withAnimation(.timingCurve(0.55, 0, 0.8, 0.6, duration: duration)) { size = 19 }
        withAnimation(.easeOut(duration: duration * 0.45)) { lift = -40 }
        try await pause(duration * 0.45)
        withAnimation(.easeInOut(duration: duration * 0.55)) { lift = 0 }
        try await pause(duration * 0.2)
        stopWings(at: 6)
        try await pause(duration * 0.2)
        withAnimation(.linear(duration: 0.14)) { opacity = 0 }
        try await pause(0.2)
    }

    func stopAnimations() {
        reactionTask?.cancel()
        reactionTask = nil
        stopIdle()
        wingTask?.cancel()
        wingTask = nil
    }

    /// Setup closed: stop everything, mid-air included.
    func stopAll() {
        flightTask?.cancel()
        flightTask = nil
        stopAnimations()
    }

    func resumeIdle() {
        guard hasLanded else { return }
        startIdle()
    }

    // MARK: - Pieces

    private func land() {
        flying = false
        withAnimation(.linear(duration: 0.12)) {
            showFeet = true
            shadow = 1
        }
        withAnimation(.linear(duration: 0.04)) { crouch = 0.92 }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) { self?.crouch = 1 }
        }
    }

    private func startWings(hz: Double, up: CGFloat = -15, down: CGFloat = 55) {
        wingTask?.cancel()
        let half = 0.5 / hz
        wingTask = Task { @MainActor [weak self] in
            var raised = false
            while !Task.isCancelled, let self {
                withAnimation(.easeInOut(duration: half)) { self.wing = raised ? up : down }
                raised.toggle()
                try? await Task.sleep(for: .milliseconds(Int(half * 1000)))
            }
        }
    }

    private func stopWings(at angle: CGFloat) {
        wingTask?.cancel()
        wingTask = nil
        withAnimation(.easeInOut(duration: 0.1)) { wing = angle }
    }

    /// A gentle 1.5 pt breath while perched; no fidgeting. A loop of finite
    /// animations, so stopping it really stops it.
    private func startIdle() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        idleTask?.cancel()
        idleTask = Task { @MainActor [weak self] in
            var down = true
            while !Task.isCancelled, let self {
                withAnimation(.easeInOut(duration: 1.3)) { self.bob = down ? -1.5 : 0 }
                down.toggle()
                try? await Task.sleep(for: .milliseconds(1300))
            }
        }
    }

    private func stopIdle() {
        idleTask?.cancel()
        idleTask = nil
        withAnimation(.easeOut(duration: 0.2)) { bob = 0 }
    }
}
