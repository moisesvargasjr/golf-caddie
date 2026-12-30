import Combine
import Foundation
import SwiftUI
import WatchKit

/// A detected swing awaiting confirmation on the watch (drives the DetectCard).
struct DetectedSwing: Identifiable, Equatable {
    let id = UUID()
    let detectionUptime: Double
    let impactPeakG: Double
    let arcGyro: Double
    /// Watch GPS when the swing was detected (the card may be confirmed later).
    let fix: WatchFix?
}

/// The watch's round-session brain. Runs a workout session (keeps Core Motion
/// alive) feeding ONE motion path into the live swing detector; each detection
/// fires a haptic and emits a SwingEvent to the phone. In validation mode it
/// ALSO records the raw binary files + ground-truth marks and transfers them,
/// for continued FP/FN measurement against the offline detector.
@MainActor
final class LiveSessionController: ObservableObject {
    @Published private(set) var running = false
    #if DEBUG
    @Published var validationMode = false
    #endif
    @Published private(set) var deliveredHz: Double = 0
    /// Live peak impact (g) for the "listening" meter; 0 when idle.
    @Published private(set) var liveImpact: Double = 0
    @Published private(set) var detectionCount = 0

    /// Impact threshold a real ball-strike crosses — the meter's full-scale mark.
    let impactThreshold = LiveSwingDetector.Params().impactThreshG
    @Published private(set) var lastDetectionAt: Date?
    @Published private(set) var startedAt: Date?
    @Published private(set) var lastError: String?

    /// A detected swing awaiting on-watch confirmation (the DetectCard). nil
    /// when no card is showing.
    @Published private(set) var pending: DetectedSwing?

    #if DEBUG
    /// Validation-mode ground-truth labelling (spike-only, B20).
    @Published var selectedLabel: RepLabel = .fullShot
    @Published private(set) var repCounts: [RepLabel: Int] = [:]
    #endif

    /// On-wrist yardage (watch GPS + cached catalog).
    let caddie = WatchCaddie()

    private let workout = WorkoutKeeper()
    private let recorder = MotionRecorder()
    private let location = WatchLocationProvider()
    /// GPS/battery log for the standalone spike (step 6).
    let telemetry = WatchTelemetryRecorder()
    private var cancellables: Set<AnyCancellable> = []
    private var detector: LiveSwingDetector?

    // Club state: the effective club is whichever of {phone, local Crown} has
    // the higher epoch (resolves the cross-device race without clock compares).
    @Published private(set) var localClub: (short: String, epoch: Int)?

    #if DEBUG
    private var meta: SessionMeta?
    private var sessionDir: URL?
    private var anchorTimer: Timer?
    private var batteryTimer: Timer?
    #endif

    init() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        WatchSession.shared.activate()
        recorder.onRateSample = { [weak self] hz in self?.deliveredHz = hz }
        workout.onFailure = { [weak self] message in
            self?.lastError = "Workout: \(message)"
            WatchSession.shared.stopFixStream() // the session is dead; stop telling the phone where we are
        }
        workout.onUnexpectedEnd = { WatchSession.shared.stopFixStream() }
        location.onFix = { [weak self] fix in
            guard let self, self.running else { return }
            if fix.horizontalAccuracy > 0 {
                let watchFix = WatchFix(
                    latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                    horizontalAccuracy: fix.horizontalAccuracy, timestamp: fix.timestamp.timeIntervalSince1970)
                WatchSession.shared.latestFix = watchFix
                WatchSession.shared.recordTrailFix(watchFix)
            }
            self.caddie.ingest(fix)
            // Logged AFTER ingest so the row carries the yardage this fix produced,
            // and unfiltered — rejected fixes are part of the measurement.
            let phone = WatchSession.shared.phoneState
            self.telemetry.record(
                fix, reachable: WatchSession.shared.isPhoneReachable, hole: self.caddie.holeNumber,
                localYards: self.caddie.localYards, phoneYards: phone.isActive ? phone.distanceToGreenYards : nil)
            if fix.horizontalAccuracy > 0, fix.horizontalAccuracy <= WatchCaddie.maxAccuracyMeters {
                self.workout.addRoute([fix])
            }
        }
        WatchSession.shared.$phoneState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.phoneStateChanged(state) }
            .store(in: &cancellables)
        WatchCourseStore.shared.$courses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] courses in self?.caddie.update(courses: courses) }
            .store(in: &cancellables)
        caddie.$localYards
            .combineLatest(WatchSession.shared.$phoneState)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] yards, phone in self?.runAutoPilot(yards: yards, phone: phone) }
            .store(in: &cancellables)
        Task { await WatchCourseStore.shared.fetchIfStale() }
    }

    private var lastUnfinishedHole: Int?

    /// A tap on the wrist when the phone moved the round on because a hole was
    /// left without finishing it.
    private func phoneStateChanged(_ state: PhoneStateUpdate) {
        caddie.update(phoneState: state)
        if running, let left = state.unfinishedHole, left != lastUnfinishedHole {
            WKInterfaceDevice.current().play(.notification)
        }
        lastUnfinishedHole = state.unfinishedHole
    }

    /// A phone round owns hole, club and shots; without one the watch runs on
    /// its own (yardage + workout only — shot logging stays phone-side for now).
    var phoneLed: Bool { WatchSession.shared.phoneState.isActive }

    var batteryPercent: Int { Int((WKInterfaceDevice.current().batteryLevel * 100).rounded()) }

    /// Club to stamp on a SwingEvent — local Crown selection wins iff its epoch
    /// is higher than the phone's last-known, else the phone's.
    var effectiveClubShort: String? {
        let phone = WatchSession.shared.phoneState
        if let local = localClub, local.epoch >= phone.clubEpoch { return local.short }
        return phone.currentClubShortName
    }

    // MARK: - Finish Hole pre-fill

    /// Full shots the WATCH has sent on this hole (confirmed detections + MARKs).
    /// The phone's count is better (it collapses practice swings) — but with the
    /// phone out of range its state is frozen, so this is the fallback.
    @Published private(set) var localFullShots = 0
    private var tallyHole: Int?

    /// What the Finish Hole sheet pre-fills as the full-shot count.
    var fullShotsForFinish: Int {
        let phone = WatchSession.shared.phoneState
        let phoneCount = phone.holeFullShots ?? phone.strokes.count
        // Anything still queued means the phone hasn't seen this hole's strokes.
        return WatchSession.shared.outstandingMessages == 0 ? phoneCount : max(phoneCount, localFullShots)
    }

    /// Strokes on the hole the WATCH is on. The phone's list is the previous
    /// hole's while the watch is ahead of it, so a new tee would not look like one.
    var strokesOnHole: Int {
        let sentHere = tallyHole == caddie.holeNumber ? localFullShots : 0
        guard !caddie.holeIsAheadOfPhone else { return sentHere }
        let phoneCount = WatchSession.shared.phoneState.strokes.count
        return WatchSession.shared.outstandingMessages == 0 ? phoneCount : max(phoneCount, sentHere)
    }

    private func noteFullShotSent() {
        if tallyHole != caddie.holeNumber { tallyHole = caddie.holeNumber; localFullShots = 0 }
        localFullShots += 1
    }

    /// MARK key — a manual full shot with the current club.
    func sendMark() {
        WatchSession.shared.send(.command(.addShot(clubShortName: nil)))
        noteFullShotSent()
        WKInterfaceDevice.current().play(.success)
    }

    /// True while the club follows the suggestion for the current distance
    /// (ClubAutoPilot); false while a manual pick is being held for this shot.
    @Published private(set) var clubIsAuto = true
    private var autoPilot = ClubAutoPilot()

    /// Crown picker (M6) calls this — a manual pick, held until the shot is logged.
    func selectClub(short: String) {
        autoPilot.userPicked()
        clubIsAuto = false
        applyClub(short: short)
    }

    /// Hand the club back to the auto-pilot (tap on a manually held club).
    func resumeAutoClub() {
        autoPilot = ClubAutoPilot()
        clubIsAuto = true
        runAutoPilot(yards: caddie.localYards, phone: WatchSession.shared.phoneState)
    }

    private func runAutoPilot(yards localYards: Int?, phone: PhoneStateUpdate) {
        guard running, phone.isActive else { return }
        let clubs = phone.clubs.filter { !($0.isPutter ?? ($0.short == "Pt")) }
        let pick = autoPilot.update(
            hole: caddie.holeNumber, strokeCount: strokesOnHole, // the watch's hole: it may be ahead of the phone's
            yards: localYards ?? phone.distanceToGreenYards, clubs: clubs, currentShort: effectiveClubShort)
        if clubIsAuto != autoPilot.isAuto { clubIsAuto = autoPilot.isAuto }
        if let pick { applyClub(short: pick) }
    }

    /// Bumps the local epoch above the phone's so the change wins, and notifies
    /// the phone.
    private func applyClub(short: String) {
        let nextEpoch = max(WatchSession.shared.phoneState.clubEpoch, localClub?.epoch ?? 0) + 1
        localClub = (short, nextEpoch)
        WatchSession.shared.send(.command(.clubChange(shortName: short, epoch: nextEpoch)))
    }

    /// PUTT +1 key — logs one putt per tap. No debounce: putts are commonly
    /// batch-logged a few rapid taps at a time after the fact (you sink it, then
    /// tap to catch up), so consecutive same-spot taps are real putts, not
    /// accidental double-taps (field note 2026-06-30).
    func sendPutt() {
        WatchSession.shared.send(.command(.puttPlusOne, hole: caddie.holeNumber))
        WKInterfaceDevice.current().play(.success)
    }

    func toggle() async {
        if running { stop() } else { await start() }
    }

    func start() async {
        guard !running else { return }
        lastError = nil
        do {
            try await workout.requestAuthorization()

            let det = LiveSwingDetector()
            det.onDetection = { [weak self] detection in
                // Fires on the motion queue — hop to main for UI + WC.
                Task { @MainActor in self?.handleDetection(detection) }
            }
            det.onActivity = { [weak self] g in
                Task { @MainActor in self?.liveImpact = g }
            }
            detector = det
            recorder.onAccel = { [weak det] t, x, y, z in det?.ingestAccel(t: t, x: x, y: y, z: z) }
            recorder.onGyro = { [weak det] t, x, y, z in det?.ingestGyro(t: t, x: x, y: y, z: z) }

            #if DEBUG
            var dir: URL?
            if validationMode {
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let id = "spike-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(4).lowercased())"
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let d = docs.appendingPathComponent(id, isDirectory: true)
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                var m = SessionMeta(sessionId: id, device: .current())
                m.startedAtWallClock = Date().timeIntervalSince1970
                m.anchors.append(.now())
                m.battery.append(.now())
                meta = m
                sessionDir = d
                dir = d
            }
            #else
            let dir: URL? = nil // raw recording is validation-only (B20)
            #endif

            try workout.start()
            try recorder.start(recordRawTo: dir)
            telemetry.start()
            WatchSession.shared.activeTelemetrySessionId = telemetry.activeSessionId
            location.start()
            WatchSession.shared.startFixStream()

            detectionCount = 0
            startedAt = Date()
            running = true
            #if DEBUG
            repCounts = [:]
            scheduleTimers()
            #endif
            WKInterfaceDevice.current().play(.start)
        } catch {
            lastError = error.localizedDescription
            workout.stop()
            recorder.stop()
            location.stop()
            WatchSession.shared.stopFixStream()
            finishTelemetry()
            detector = nil
        }
    }

    private func handleDetection(_ detection: LiveSwingDetector.Detection) {
        detectionCount += 1
        lastDetectionAt = Date()
        WKInterfaceDevice.current().play(.notification)
        // Watch-only: there's no round to log into yet — count it, skip the card.
        guard phoneLed else { return }
        // Raise the confirm card (one at a time). Confirm/timeout emits the
        // event; "Not a shot" drops it. The phone-side step-gate is the backstop
        // for any practice swing that auto-logs before the user dismisses.
        guard pending == nil else { return }
        pending = DetectedSwing(
            detectionUptime: detection.t,
            impactPeakG: detection.impactPeakG,
            arcGyro: detection.arcGyro,
            fix: WatchSession.shared.latestFix
        )
    }

    /// DetectCard "Log it" / countdown timeout — emit the swing to the phone.
    func confirmPending() {
        guard let p = pending else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowWall = Date().timeIntervalSince1970
        let wallClock = nowWall - (nowUptime - p.detectionUptime)
        let event = SwingEvent(
            id: UUID(),
            watchWallClock: wallClock,
            watchUptime: p.detectionUptime,
            club: effectiveClubShort,
            confidence: min(1.0, p.impactPeakG / 20.0),
            source: .auto,
            impactPeakG: p.impactPeakG,
            arcGyro: p.arcGyro,
            fix: p.fix
        )
        WatchSession.shared.send(.swing(event))
        noteFullShotSent()
        pending = nil
    }

    /// DetectCard "Not a shot" — discard without emitting.
    func dismissPending() {
        pending = nil
    }

    private func finishTelemetry() {
        let finished = telemetry.stop()
        WatchSession.shared.activeTelemetrySessionId = nil
        if let finished {
            WatchSession.shared.sendTelemetry(sessionDir: finished.dir, sessionId: finished.sessionId)
        }
    }

    #if DEBUG
    /// Validation-mode ground-truth mark (spike-only, B20).
    func mark() {
        guard running, validationMode else { return }
        let label = selectedLabel
        let next = (repCounts[label] ?? 0) + 1
        repCounts[label] = next
        meta?.marks.append(GroundTruthMark(
            label: label.rawValue, repIndex: next,
            uptime: ProcessInfo.processInfo.systemUptime, wallClock: Date().timeIntervalSince1970
        ))
        WKInterfaceDevice.current().play(.success)
    }
    #endif

    func stop() {
        guard running else { return }
        #if DEBUG
        anchorTimer?.invalidate(); batteryTimer?.invalidate()
        anchorTimer = nil; batteryTimer = nil
        #endif

        #if DEBUG
        let counts = recorder.stop()
        #else
        recorder.stop()
        #endif
        workout.stop()
        location.stop()
        WatchSession.shared.stopFixStream()
        finishTelemetry()
        caddie.reset()
        detector = nil

        #if DEBUG
        // Validation/spike: finalize and ship the raw session (B20).
        if var m = meta, let dir = sessionDir {
            m.anchors.append(.now())
            m.battery.append(.now())
            m.endedAtWallClock = Date().timeIntervalSince1970
            m.counts = ["dm": counts.dm, "accel": counts.accel, "gyro": counts.gyro]
            m.gyroSource = recorder.gyroSource
            do {
                let data = try JSONEncoder().encode(m)
                try data.write(to: dir.appendingPathComponent("session.json"))
                WatchSession.shared.send(sessionDir: dir, sessionId: m.sessionId)
            } catch {
                lastError = "Save failed: \(error.localizedDescription)"
            }
        }
        meta = nil; sessionDir = nil
        #endif
        startedAt = nil
        deliveredHz = 0
        liveImpact = 0
        running = false
        WKInterfaceDevice.current().play(.stop)
    }

    #if DEBUG
    /// Force the play screens (no workout / motion) for simulator UI previews,
    /// with a fixed half-threshold impact so the listening meter is visible.
    func debugEnterPreview() {
        guard !running else { return }
        running = true
        startedAt = Date()
        liveImpact = impactThreshold * 0.5
    }
    #endif

    #if DEBUG
    /// Validation/spike telemetry sampling (anchors + battery into the session) — B20.
    private func scheduleTimers() {
        anchorTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.meta?.anchors.append(.now()) }
        }
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.meta?.battery.append(.now()) }
        }
    }
    #endif
}
