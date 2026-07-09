import SwiftUI
#if os(iOS)
import CoreHaptics
import UIKit
#elseif os(macOS)
import AppKit
#endif

// 🤖 The native "goes to eleven" create-a-space instrument — a SwiftUI twin of
// home's web/static/fader.js, shared by iOS (full-screen cover) and Mac (sheet).
// Same choreography: drag the cap to 10, keep pulling past the gap to build
// pressure for ~900ms, and the snap to 11 fires the real create; a 950ms wild
// window overlaps the network wait, then the "Building your space" pane holds
// (shake + dust cranked) until the provisioner settles. Success rains confetti
// and asks for the space's name; failure resets the fader with inline copy.
// Pure math lives in FaderMath (SpaceCreate.swift) so tests pin it to the web.
//
// On iOS the drag is a real gesture and the instrument is haptic: a detent tick
// per notch (rising with the volume), a pressure ramp through the hold, a thud
// at the snap, and irregular "sputtering" transients for as long as the space
// is building — the phone strains along with the meter.

@MainActor
public final class CreateSpaceModel: ObservableObject, Identifiable {
    // Identifiable so presentation is ITEM-based (sheet(item:)/cover(item:)):
    // isPresented + an optional model raced — the sheet could present a beat
    // before the model state landed, showing an empty white square.
    public let id = UUID()
    public enum Stage: Equatable {
        case slide                      // the instrument (also hosts snap/build)
        case ready(host: String)        // claimed — the confetti beat, then straight in
    }

    @Published public private(set) var stage: Stage = .slide
    @Published public var status: String?     // inline error line, never a toast
    // From the snap until the app has switched into the new space, the sheet
    // must not be escapable (published so interactiveDismissDisabled tracks it).
    @Published private var creating = false
    // The render heartbeat: bumped ~60Hz by the driver timer. Any @Published
    // change invalidates the view, so this alone re-renders everything the sim
    // moves. (TimelineView(.animation) silently stopped ticking on device —
    // frozen smoke, a slider that ignored drags — hence an explicit driver.)
    @Published private var tick = 0

    // The full pipeline run at the snap: provision + claim (SavedInstance ready).
    let create: () async throws -> SavedInstance
    // Name + open: platform persists/selects the instance and dismisses.
    let finish: (SavedInstance, String) async -> Void
    let cancel: () -> Void

    public init(create: @escaping () async throws -> SavedInstance,
                finish: @escaping (SavedInstance, String) async -> Void,
                cancel: @escaping () -> Void) {
        self.create = create
        self.finish = finish
        self.cancel = cancel
    }

    // ---- fader simulation (non-published: stepped by the driver, read by render)

    var phase: FaderPhase = .slide
    var value = 1.0
    var pressure = 0.0
    var overpull = false
    var dragging = false
    var lastT: TimeInterval?
    var phaseT0: TimeInterval = 0
    var shakeX = 0.0, shakeY = 0.0, shakeRot = 0.0
    var dust = DustField()
    var confetti = ConfettiField()
    var ambient = AmbientField()
    let haptics = CreateHaptics()
    var stageSize: CGSize = .zero      // the screen, reported by the view
    var reduceMotion = false           // env flag, reported by the view
    var renderTick: Int { tick }       // forces the Canvases to redraw by value
    private var driver: Timer?
    private var lastDetent = 1
    private var winddownT0: TimeInterval?  // failure ramp-down start
    // Assistive overpull is armed per-increment with a short deadline: holding
    // the increment (repeated calls) sustains it toward the snap, a single
    // flick lapses harmlessly — the web's key-held semantics (fader.js clears
    // overpull on keyup), not a one-tap space creation.
    private var a11yOverpullUntil: TimeInterval?
    private var settled: Result<SavedInstance, Error>?
    private(set) var claimed: SavedInstance?

    public var busy: Bool { creating }

    // Backing out is only offered before the snap — once the create has fired
    // the space is real, and it opens on its own moments later. The ONE gate
    // shared by the Cancel button and the Mac Esc key, so they can never
    // disagree about when leaving is safe.
    public var canCancel: Bool { phase == .slide && stage == .slide }

    // Cancel with the gate folded in — what a host's Esc handler calls (the
    // raw `cancel` closure stays internal, reachable only past the gate).
    public func requestCancel() {
        if canCancel { cancel() }
    }

    /// Start the 60Hz sim driver. Timer fires on the main run loop (.common,
    /// so it keeps ticking through gesture tracking), OUTSIDE view evaluation —
    /// stepping here may touch @Published state freely.
    func start() {
        guard driver == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.step(now: Date().timeIntervalSinceReferenceDate,
                          size: self.stageSize, reduceMotion: self.reduceMotion)
                self.tick &+= 1
            }
        }
        RunLoop.main.add(t, forMode: .common)
        driver = t
    }

    func stop() {
        driver?.invalidate()
        driver = nil
    }

    func dragChanged(x: CGFloat, trackWidth: CGFloat) {
        guard phase == .slide, winddownT0 == nil, trackWidth > 0 else { return }
        dragging = true
        value = FaderMath.value(fraction: x / trackWidth)
        // Arm only when the value has bottomed out at 10 AND the pointer has
        // physically crossed into the dead gap past the run (fader.js onMove).
        overpull = value >= 9.99 && x > trackWidth * FaderMath.runEnd + 14
        let notch = Int(value.rounded())
        if notch != lastDetent {
            haptics.detent(notch)
            lastDetent = notch
        }
    }

    func dragEnded() {
        dragging = false
        overpull = false
        a11yOverpullUntil = nil
    }

    /// The assistive increment: step the dial; at the top, arm the hold with a
    /// deadline so only a SUSTAINED series of increments reaches eleven.
    func a11yIncrement(now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        guard phase == .slide, winddownT0 == nil else { return }
        if value >= 9.99 {
            overpull = true
            a11yOverpullUntil = now + 0.4
        } else {
            value = min(10, value.rounded() + 1)
        }
    }

    func a11yDecrement() {
        guard phase == .slide, winddownT0 == nil else { return }
        value = max(1, value.rounded() - 1)
        dragEnded()
    }

    /// One simulation step, fired by the driver timer at display rate — a
    /// plain event context, so @Published transitions are safe inline.
    func step(now: TimeInterval, size: CGSize, reduceMotion: Bool) {
        let dt = min(0.1, max(0, now - (lastT ?? now)))
        lastT = now

        if phase == .slide {
            if let t0 = winddownT0 {
                // A failed create is the power dying: the dial falls from
                // eleven on a slow exponential curve — meter, shake, dust and
                // the haptic mess all following it down. The error line is
                // already up (shown the moment the wind-down began).
                value = 1 + 9 * exp(-(now - t0) / 0.55)
                let notch = Int(value.rounded())
                if notch != lastDetent {
                    haptics.detent(notch)
                    lastDetent = notch
                }
                haptics.chaos(drive: (value - 1) / 9, now: now)
                if value <= 1.06 {
                    value = 1
                    winddownT0 = nil
                }
            } else {
                // A lapsed assistive hold disarms (the finger path clears via
                // dragEnded instead — a live drag never carries a deadline).
                if let until = a11yOverpullUntil, now > until {
                    overpull = false
                    a11yOverpullUntil = nil
                }
                if overpull && value >= 9.99 {
                    pressure = min(1, pressure + dt * 1000 / FaderMath.holdMS)
                    haptics.holdPulse(pressure: pressure, now: now)
                } else {
                    pressure = max(0, pressure - dt * 1000 / 300)
                }
                // The volume in your hand: a random mess of taps — busier and
                // harder as the slider climbs, straining through the hold —
                // with the notch detents punching through.
                haptics.chaos(drive: min(1, pow(max(0, value - 1) / 9, 1.4) * 0.9
                                            + pressure * 0.35), now: now)
                if pressure >= 1 { snapToEleven(now: now) }
            }
        }

        if phase == .snap {
            haptics.sputterTick(now: now)
            if (now - phaseT0) * 1000 >= FaderMath.snapMS { phase = .build }
        }
        if phase == .build {
            haptics.sputterTick(now: now)
            if let settled {
                self.settled = nil
                switch settled {
                case .success(let inst):
                    claimed = inst
                    phase = .done
                    haptics.success()
                    if !reduceMotion { confetti.spawn(in: size) }
                    stage = .ready(host: URL(string: inst.origin)?.host ?? inst.origin)
                    // The confetti beat, then straight into the space — no
                    // naming step (the admin console renames any time).
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        self.open()
                    }
                case .failure(let error):
                    resetToSlide()
                    // Start the wind-down at eleven with the error line up
                    // immediately — the ramp is the mood, not a delay on
                    // finding out what happened.
                    value = 10
                    lastDetent = 10
                    winddownT0 = now
                    status = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't create a space."
                    creating = false
                }
            }
        }

        // Loudness drives the theatre. Past the snap it's CRANKED (fader.js).
        let level = FaderMath.level(phase: phase, value: value, pressure: pressure)
        if reduceMotion || level <= 0 {
            shakeX = 0; shakeY = 0; shakeRot = 0
        } else {
            let mult = (phase == .snap || phase == .build) ? FaderMath.cranked : 1
            let a = FaderMath.shake * level * mult
            shakeX = (Double.random(in: -1...1)) * a
            shakeY = (Double.random(in: -1...1)) * a
            shakeRot = (Double.random(in: -0.5...0.5)) * 1.6 * level * mult
        }
        if !reduceMotion {
            ambient.step(dt: dt, size: size)
            dust.step(dt: dt, level: level, size: size, fading: phase == .done)
            confetti.step(dt: dt, size: size)
        }
    }

    private func snapToEleven(now: TimeInterval) {
        phase = .snap
        phaseT0 = now
        value = 10
        pressure = 0
        haptics.snap()
        // Fire the real create NOW — the wild window overlaps the network time.
        Task { @MainActor in
            self.creating = true
            self.status = nil
            do { self.settled = .success(try await self.create()) }
            catch { self.settled = .failure(error) }
        }
    }

    private func resetToSlide() {
        phase = .slide
        value = 1
        pressure = 0
        overpull = false
        lastDetent = 1
        haptics.stopSputter()
    }

    private var opening = false

    func open() {
        guard let inst = claimed, !opening else { return }
        opening = true
        Task { @MainActor in
            await finish(inst, "")
            creating = false
        }
    }

    /// The cap's position along the track (fraction of width): pinned past the
    /// gap at eleven; a small pressure "give" creeps into the gap while held.
    var capFraction: Double {
        if phase == .snap || phase == .build || phase == .done { return 1 }
        return ((value - 1) / 9) * FaderMath.runEnd
            + (pressure > 0 ? pressure * (1 - FaderMath.runEnd) * 0.35 : 0)
    }
}

/// The sheet/cover wrapper BOTH platforms present: it observes the model, so
/// the escape gate actually re-evaluates when the create starts (a plain
/// .interactiveDismissDisabled at an unobserving call site froze at its
/// presentation-time value — Escape could kill the sheet mid-create).
public struct CreateSpaceSheet: View {
    @ObservedObject var model: CreateSpaceModel

    public init(model: CreateSpaceModel) { self.model = model }

    public var body: some View {
        CreateSpaceView(model: model)
            .interactiveDismissDisabled(model.busy)
    }
}

public struct CreateSpaceView: View {
    @ObservedObject var model: CreateSpaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: CreateSpaceModel) { self.model = model }

    public var body: some View {
        // Rendering is pure: the model's driver timer steps the sim at 60Hz
        // and bumps a published tick, which re-evaluates this body.
        content(now: Date().timeIntervalSinceReferenceDate)
            .onAppear {
                model.reduceMotion = reduceMotion
                model.haptics.prepare()
                model.start()
            }
            .onChange(of: reduceMotion) { _, r in model.reduceMotion = r }
            .onDisappear {
                model.stop()
                model.haptics.stopAll()
            }
    }

    // Solid, not material: the card should sit WHITE on the hazy room in
    // light mode (grey-on-grey read muddy), and properly elevated in dark.
    private var cardColor: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(nsColor: .textBackgroundColor)
        #endif
    }

    private func content(now: TimeInterval) -> some View {
        ZStack {
            // Home's ambient haze — drifting smoke puffs + rising motes —
            // behind everything, theme-aware (bootscene.js's quiet sibling).
            // Every canvas carries the tick: the field is a class (identical
            // reference frame-to-frame), so without a changing value SwiftUI
            // would skip the redraw and the scene freezes. The whole particle
            // stage is FULL-BLEED (ignoresSafeArea) and the sim runs on that
            // size, so dust genuinely enters from below the physical screen
            // edge — not from the safe-area line above the home indicator.
            if !reduceMotion {
                ZStack {
                    AmbientCanvas(field: model.ambient, tick: model.renderTick)
                    DustCanvas(field: model.dust, tick: model.renderTick)
                    // Measured INSIDE the safe-area-ignoring container so the
                    // sim's floor is the physical screen bottom. (Measuring
                    // via .overlay outside reported the safe-area size — the
                    // dust's "below the edge" rest line floated ~70pt up,
                    // visible as a straight row of dots.)
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { model.stageSize = geo.size }
                            .onChange(of: geo.size) { _, s in model.stageSize = s }
                    }
                }
                .allowsHitTesting(false)
                .ignoresSafeArea()
            }
            // The instrument sits on a card, like home's main.card — the card
            // is what shakes.
            card(now: now)
                .background(cardColor,
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 18, y: 8)
                .padding(.horizontal, 16)
                .offset(x: model.shakeX, y: model.shakeY)
                .rotationEffect(.degrees(model.shakeRot))
            if !reduceMotion {
                ConfettiCanvas(field: model.confetti, tick: model.renderTick)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
            }
        }
        // Backing out is only offered before the snap (canCancel — the same
        // gate the Mac Esc key uses).
        .overlay(alignment: .topLeading) {
            if model.canCancel {
                Button("Cancel") { model.cancel() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(20)
            }
        }
        // Esc closes the takeover (never mid-create) — an invisible button
        // carrying the cancel action, so it works without any focus dance.
        .background(
            Button("") { if !model.busy { model.cancel() } }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        )
    }

    @ViewBuilder private func card(now: TimeInterval) -> some View {
        VStack(spacing: 22) {
            switch model.stage {
            case .slide:
                if model.phase == .build {
                    buildingPane
                } else {
                    VStack(spacing: 6) {
                        Text("Slide to create")
                            .font(.title2.weight(.semibold))
                        Text("Your new space will be created immediately.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                meter(now: now)
                fader
                if let status = model.status {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            case .ready(let host):
                readyPane(host: host)
            }
        }
        .padding(28)
        .frame(maxWidth: 440)
    }

    private var buildingPane: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
            Text("Hold on…")
                .font(.title3.weight(.semibold))
            Text("Building your space")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 6)
    }

    // The confetti beat: no forms, no buttons — the space opens on its own a
    // moment later (naming lives in the admin console whenever they want it).
    private func readyPane(host: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text("Your space is ready")
                .font(.title2.weight(.semibold))
            Text(host)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            ProgressView()
                .controlSize(.small)
                .padding(.top, 6)
        }
    }

    // ---- the instrument ------------------------------------------------------

    /// The 11-segment LED meter: green 1–7, amber 8–9, red 10–11 (desk
    /// vernacular); every LED lights through the snap/build, with #11 in a
    /// 140ms "fury" flicker for the whole window.
    private func meter(now: TimeInterval) -> some View {
        let hot = model.phase == .snap || model.phase == .build
        let lit = hot ? 11 : Int(model.value.rounded())
        return HStack(spacing: 3) {
            ForEach(1...11, id: \.self) { n in
                let color: Color = n <= 7 ? .green : n <= 9 ? .orange : .red
                let on = n <= lit
                let fury = hot && n == 11 && Int(now / 0.14) % 2 == 1
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(on ? color : Color.secondary.opacity(0.12))
                    .frame(height: 7)
                    .opacity(fury ? 0.25 : 1)
                    .shadow(color: on ? color.opacity(0.55) : .clear, radius: on ? 2.5 : 0)
            }
        }
        .padding(.bottom, 2)
    }

    /// A scale mark's fractional x: 1..10 across the run, 11 pinned past the gap.
    private func markX(_ n: Int) -> Double {
        n == 11 ? 1.0 : (Double(n - 1) / 9) * FaderMath.runEnd
    }

    private var fader: some View {
        VStack(spacing: 8) {
            // The instrument: slot + ticks + cap. The drag lives on the WHOLE
            // track (local coordinates — grab the cap or land anywhere), which
            // is also what fixed dragging: a named coordinate space under the
            // per-frame TimelineView rebuild resolved wrong on device.
            GeometryReader { geo in
                let w = geo.size.width
                let midY = geo.size.height / 2
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.22))
                        .frame(height: 6)
                        .overlay(RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                        .frame(maxHeight: .infinity, alignment: .center)
                    ForEach(1...11, id: \.self) { n in
                        Rectangle()
                            .fill(Color.secondary.opacity(0.55))
                            .frame(width: 1.5, height: n == 1 || n == 11 ? 14 : 9)
                            .position(x: markX(n) * w, y: midY)
                    }
                    cap
                        .position(x: min(max(model.capFraction * w, 14), w), y: midY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in model.dragChanged(x: v.location.x, trackWidth: w) }
                        .onEnded { _ in model.dragEnded() }
                )
            }
            .frame(height: 48)
            // The scale, on its own row so the cap never sits on the numbers.
            GeometryReader { geo in
                let hot = model.phase == .snap || model.phase == .build
                ForEach(1...11, id: \.self) { n in
                    let arming = n == 11 && (model.overpull || hot)
                    Text("\(n)")
                        .font(.system(size: 11, weight: n == 11 ? .heavy : .semibold))
                        .foregroundStyle(arming ? Color.red
                            : (Int(model.value.rounded()) >= n ? Color.primary : Color.secondary))
                        .scaleEffect(hot && n == 11 ? 1.4 : 1)
                        .position(x: markX(n) * geo.size.width, y: 8)
                }
            }
            .frame(height: 16)
        }
        .accessibilityElement()
        .accessibilityLabel("Volume slider — slide to eleven to create your space")
        .accessibilityAdjustableAction { direction in
            // The assistive path: step to 10, then KEEP incrementing to hold
            // toward eleven (each arm lapses in 0.4s — fader.js's key-held
            // overpull, never a one-tap create).
            switch direction {
            case .increment: model.a11yIncrement()
            case .decrement: model.a11yDecrement()
            @unknown default: break
            }
        }
    }

    /// The mixing-console cap: gradient body, two grooves, a quiet accent stripe.
    private var cap: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.36)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.25), lineWidth: 0.5))
                .frame(width: 28, height: 44)
                .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
            VStack {
                Rectangle().fill(Color.black.opacity(0.3)).frame(width: 18, height: 1)
                Spacer()
                Rectangle().fill(Color.black.opacity(0.3)).frame(width: 18, height: 1)
            }
            .frame(width: 28, height: 24)
            Rectangle()
                .fill(Color.accentColor.opacity(0.9))
                .frame(width: 2, height: 24)
        }
        .allowsHitTesting(false) // the track owns the gesture
    }
}

// ---- dust + confetti (fader.js's stage-dust canvas, card-scoped) -------------

struct DustParticle {
    var x: Double, y: Double, vx: Double, vy: Double, r: Double, accent: Bool
}

/// Stage dust that lives OFFSTAGE, just below the bottom edge — the screen
/// starts clean, and turning the volume up kicks motes into view from below
/// (fader.js initDust, floor-shifted): gravity 0.62/frame, kick odds
/// 0.02 + level·0.2, bigger jumps past eleven. A settled mote rests below the
/// edge again, so silence always empties the stage.
final class DustField {
    var particles: [DustParticle] = []
    var fade = 1.0
    /// How far below the visible edge a resting mote sits — deep enough that
    /// the launch reads as coming from somewhere, not from the edge itself.
    static let restDepth = 26.0
    private var seeded = false

    func step(dt: TimeInterval, level: Double, size: CGSize, fading: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        let f = dt * 60 // web steps in ~frame units
        let floor = size.height + Self.restDepth
        if !seeded {
            seeded = true
            particles = (0..<70).map { _ in
                DustParticle(x: .random(in: 0...size.width), y: floor,
                             vx: 0, vy: 0,
                             r: .random(in: 0.8...2.2), accent: Double.random(in: 0...1) < 0.18)
            }
        }
        if fading { fade = max(0, fade - dt / 0.6) }
        let kickOdds = 0.02 + level * 0.2
        for i in particles.indices {
            var p = particles[i]
            // Only the volume lifts a resting mote into view. Jump height
            // scales hard with the dial: waist-high mid-scale, ~2/3 screen at
            // 10, and past eleven (level 1.2) they can clear the whole thing.
            if p.vy == 0, p.y >= floor, level > 0.02, Double.random(in: 0...1) < kickOdds * f {
                let peak = level > 1 ? Double.random(in: 0.65...1.05) * size.height
                                     : level * level * size.height * 0.85
                p.vy = -sqrt(max(0.1, 2 * 0.62 * (peak + Self.restDepth))) * .random(in: 0.6...1)
                p.vx = .random(in: -0.8...0.8)
            }
            p.vy += 0.62 * f
            p.x += p.vx * f
            p.y += p.vy * f
            if p.y >= floor {
                p.y = floor
                // Bounce while it still has energy; otherwise settle offstage.
                if p.vy > 1.2 { p.vy *= -0.42 } else { p.vy = 0; p.vx = 0 }
            }
            if p.x < 0 { p.x += size.width }
            if p.x > size.width { p.x -= size.width }
            particles[i] = p
        }
    }
}

struct DustCanvas: View {
    let field: DustField
    let tick: Int // changes every frame so the redraw is never skipped

    var body: some View {
        Canvas { ctx, size in
            for p in field.particles where p.y < size.height {
                let rect = CGRect(x: p.x - p.r, y: p.y - p.r, width: p.r * 2, height: p.r * 2)
                // Solid and dark on purpose — the kicked stage dust must read
                // as a different thing from the pale ambient motes behind it.
                let color: Color = p.accent ? .accentColor : .primary
                ctx.fill(Path(ellipseIn: rect),
                         with: .color(color.opacity(0.7 * field.fade)))
            }
        }
    }
}

// ---- ambient haze (home's bootscene, the quiet sibling) ----------------------

struct AmbientPuff {
    var x: Double, y: Double, vx: Double, r: Double, phase: Double, alpha: Double
}

struct AmbientMote {
    var x: Double, y: Double, vy: Double, sway: Double, r: Double, alpha: Double
}

/// Home's ambient background, ported small: soft smoke puffs drifting sideways
/// and dust motes rising through them. Runs the whole time the create screen
/// is up — the room the instrument lives in, not a volume effect.
final class AmbientField {
    var puffs: [AmbientPuff] = []
    var motes: [AmbientMote] = []
    var t = 0.0
    private var seeded = false

    func step(dt: TimeInterval, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        t += dt
        if !seeded {
            seeded = true
            puffs = (0..<18).map { _ in
                AmbientPuff(x: .random(in: -80...size.width + 80),
                            y: .random(in: size.height * 0.2...size.height * 1.05),
                            vx: .random(in: -6...6).clampedAwayFromZero(min: 2),
                            r: .random(in: 80...170),
                            phase: .random(in: 0...(2 * .pi)),
                            alpha: .random(in: 0.07...0.14))
            }
            motes = (0..<36).map { _ in
                AmbientMote(x: .random(in: 0...size.width),
                            y: .random(in: 0...size.height),
                            vy: .random(in: 8...22),
                            sway: .random(in: 0...(2 * .pi)),
                            r: .random(in: 1...2.4),
                            alpha: .random(in: 0.1...0.22))
            }
        }
        for i in puffs.indices {
            puffs[i].x += puffs[i].vx * dt
            if puffs[i].x < -160 { puffs[i].x = size.width + 160 }
            if puffs[i].x > size.width + 160 { puffs[i].x = -160 }
        }
        for i in motes.indices {
            motes[i].y -= motes[i].vy * dt
            motes[i].x += sin(t * 0.6 + motes[i].sway) * 6 * dt
            if motes[i].y < -4 {
                motes[i].y = size.height + 4
                motes[i].x = .random(in: 0...size.width)
            }
        }
    }
}

struct AmbientCanvas: View {
    let field: AmbientField
    let tick: Int // changes every frame so the redraw is never skipped
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Dark room: white smoke, light motes. Light room: grey smoke, soft
        // grey motes — bootscene.js's two-theme rule. Motes stay a smidge
        // lighter than the stage dust so the two read as different things.
        let smoke: Color = scheme == .dark ? .white : Color(white: 0.3)
        let mote: Color = scheme == .dark ? Color(white: 0.85) : Color(white: 0.45)
        ZStack {
            Canvas { ctx, _ in
                for p in field.puffs {
                    let bob = sin(field.t * 0.4 + p.phase) * 10
                    let rect = CGRect(x: p.x - p.r, y: p.y + bob - p.r * 0.6,
                                      width: p.r * 2, height: p.r * 1.2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(smoke.opacity(p.alpha)))
                }
            }
            .blur(radius: 28)
            Canvas { ctx, _ in
                for m in field.motes {
                    let rect = CGRect(x: m.x - m.r, y: m.y - m.r, width: m.r * 2, height: m.r * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(mote.opacity(m.alpha)))
                }
            }
        }
        .ignoresSafeArea()
    }
}

private extension Double {
    /// Keep a random drift speed from being visually dead-stopped.
    func clampedAwayFromZero(min m: Double) -> Double {
        abs(self) < m ? (self < 0 ? -m : m) : self
    }
}

struct ConfettiPiece {
    var x: Double, y: Double, vx: Double, vy: Double
    var w: Double, h: Double, spin: Double, angle: Double
    var hue: Double, delay: Double, life: Double
}

/// Success only: 75 corner-cannon pieces + 170 sky rain (fader.js spawnConfetti).
final class ConfettiField {
    var pieces: [ConfettiPiece] = []

    func spawn(in size: CGSize) {
        guard size.width > 0 else { return }
        var out: [ConfettiPiece] = []
        for i in 0..<75 { // corner cannons
            let left = i % 2 == 0
            out.append(ConfettiPiece(
                x: left ? -4 : size.width + 4, y: size.height * 0.9,
                vx: (left ? 1 : -1) * .random(in: 3...8), vy: -.random(in: 11...18),
                w: .random(in: 5...11), h: .random(in: 3...8),
                spin: .random(in: -0.2...0.2), angle: .random(in: 0...(2 * .pi)),
                hue: .random(in: 0...1), delay: 0, life: 4.6))
        }
        for _ in 0..<170 { // sky-wide rain
            out.append(ConfettiPiece(
                x: .random(in: 0...size.width), y: -.random(in: 0...30),
                vx: .random(in: -0.6...0.6), vy: .random(in: 1...3),
                w: .random(in: 5...11), h: .random(in: 3...8),
                spin: .random(in: -0.2...0.2), angle: .random(in: 0...(2 * .pi)),
                hue: .random(in: 0...1), delay: .random(in: 0...1.8), life: 4.6))
        }
        pieces = out
    }

    func step(dt: TimeInterval, size: CGSize) {
        guard !pieces.isEmpty else { return }
        let f = dt * 60
        for i in pieces.indices {
            var p = pieces[i]
            if p.delay > 0 { p.delay -= dt; pieces[i] = p; continue }
            p.life -= dt
            p.vy += 0.18 * f
            p.x += p.vx * f
            p.y += p.vy * f
            p.angle += p.spin * f
            pieces[i] = p
        }
        pieces.removeAll { $0.life <= 0 || $0.y > size.height + 20 }
    }
}

struct ConfettiCanvas: View {
    let field: ConfettiField
    let tick: Int // changes every frame so the redraw is never skipped

    var body: some View {
        Canvas { ctx, _ in
            for p in field.pieces where p.delay <= 0 {
                var c = ctx
                c.translateBy(x: p.x, y: p.y)
                c.rotate(by: .radians(p.angle))
                let rect = CGRect(x: -p.w / 2, y: -p.h / 2, width: p.w, height: p.h)
                let color = Color(hue: p.hue, saturation: 0.92, brightness: 0.85)
                c.fill(Path(rect), with: .color(color.opacity(min(1, p.life / 1.2))))
            }
        }
    }
}

// ---- haptics ------------------------------------------------------------------

/// The instrument's feel. iOS: CoreHaptics transients — a detent per notch
/// (rising with the volume), a pressure ramp through the hold, a thud at the
/// snap, and irregular "sputtering" ticks for the whole build wait. Falls back
/// to UIImpactFeedbackGenerator when the engine is unavailable. Mac: the
/// trackpad's alignment tick per notch (NSHapticFeedbackManager).
public final class CreateHaptics {
    #if os(iOS)
    private var engine: CHHapticEngine?
    private let impact = UIImpactFeedbackGenerator(style: .rigid)
    private let notify = UINotificationFeedbackGenerator()
    #endif
    private var nextHold: TimeInterval = 0
    private var nextSputter: TimeInterval = 0
    private var nextChaos: TimeInterval = 0
    private var sputtering = false

    public init() {}

    func prepare() {
        #if os(iOS)
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        engine = try? CHHapticEngine()
        engine?.resetHandler = { [weak self] in try? self?.engine?.start() }
        try? engine?.start()
        impact.prepare()
        #endif
    }

    /// One transient tap. Intensity/sharpness 0…1.
    private func tap(intensity: Double, sharpness: Double) {
        #if os(iOS)
        if let engine,
           let pattern = try? CHHapticPattern(events: [CHHapticEvent(
               eventType: .hapticTransient,
               parameters: [
                   CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(intensity)),
                   CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(sharpness)),
               ], relativeTime: 0)], parameters: []),
           let player = try? engine.makePlayer(with: pattern) {
            try? player.start(atTime: 0)
        } else {
            impact.impactOccurred(intensity: intensity)
        }
        #endif
    }

    /// A notch crossed: a tick that firms up as the volume climbs.
    func detent(_ n: Int) {
        tap(intensity: 0.25 + 0.75 * Double(n) / 11, sharpness: 0.5)
        #if os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        #endif
    }

    /// The hold: pulses every ~70ms, harder as pressure builds toward the snap.
    func holdPulse(pressure: Double, now: TimeInterval) {
        guard now >= nextHold else { return }
        nextHold = now + 0.07
        tap(intensity: 0.2 + 0.8 * pressure, sharpness: 0.7)
    }

    /// The volume itself, in the hand: a RANDOM MESS of taps — never a steady
    /// rhythm. `drive` (0…1) sets how busy and how hard: sparse light ticks
    /// low on the scale, a dense violent clatter by 10 and through the hold.
    func chaos(drive: Double, now: TimeInterval) {
        guard drive > 0.03, now >= nextChaos else { return }
        let gapLo = max(0.028, 0.16 - 0.12 * drive)
        let gapHi = max(gapLo + 0.02, 0.34 - 0.26 * drive)
        nextChaos = now + .random(in: gapLo...gapHi)
        tap(intensity: min(1, drive * .random(in: 0.35...1.25)),
            sharpness: .random(in: 0.15...1))
    }

    /// Eleven. A full-strength thud; the sputter starts on the next tick.
    func snap() {
        tap(intensity: 1, sharpness: 1)
        sputtering = true
        #if os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        #endif
    }

    /// The build wait: irregular "spitty" transients — random strength and
    /// spacing, like a machine straining — until success/failure stops it.
    func sputterTick(now: TimeInterval) {
        guard sputtering, now >= nextSputter else { return }
        nextSputter = now + .random(in: 0.05...0.19)
        tap(intensity: .random(in: 0.25...1), sharpness: .random(in: 0.3...1))
    }

    func stopSputter() { sputtering = false }

    func stopAll() {
        stopSputter()
        #if os(iOS)
        // The engine keeps a hardware session alive until stopped — dismissal
        // must actually shut it down, not just quiet the pattern flags.
        engine?.stop()
        engine = nil
        #endif
    }

    func success() {
        stopSputter()
        #if os(iOS)
        notify.notificationOccurred(.success)
        #endif
    }
}
