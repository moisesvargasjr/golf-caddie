import Foundation
import WatchConnectivity

/// Maps the live RoundController + repositories into a PhoneStateUpdate and
/// pushes it to the watch via `updateApplicationContext` (latest-wins). Runs on
/// a ~1 s cadence while active (distance-to-green changes as the golfer walks),
/// and only sends when the snapshot actually changed (bounds BLE chatter).
@MainActor
final class WatchStatePublisher {
    private weak var controller: RoundController?
    private weak var location: LocationManager?
    private var timer: Timer?
    /// The watch's streamed fix (B35). A seam so tests need no WatchConnectivity.
    var watchFixProvider: () -> WatchFix? = { WatchFixStore.shared.latest }
    private var lastSent: PhoneStateUpdate?

    // Phone-side club epoch: bumped above the watch's whenever the phone changes
    // club, so the watch adopts the phone's selection (and vice versa).
    private var phoneEpoch = 0
    private var lastClubShort: String?

    func start(controller: RoundController, location: LocationManager) {
        bind(controller: controller, location: location)
        timer?.invalidate()
        // 4 s, not 1 s: the per-second push (≈7,200 BLE wakes / round) was a
        // major battery drain on the watch (field test 2026-06-18). Still only
        // sends when the snapshot actually changed; distance-to-green updates
        // every few seconds is plenty for a glance.
        timer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        tick()
    }

    /// The sources `build()` reads. Split from `start` so tests can build a
    /// snapshot without the timer or WatchConnectivity.
    func bind(controller: RoundController, location: LocationManager) {
        self.controller = controller
        self.location = location
    }

    private func tick() {
        guard WCSession.isSupported() else { return }
        let state = build()
        guard state != lastSent else { return }
        if let data = try? state.encoded() {
            try? WCSession.default.updateApplicationContext([ShotContract.payloadKey: data])
            lastSent = state
        }
    }

    func build() -> PhoneStateUpdate {
        guard let controller, controller.isActive,
              let round = controller.currentRound,
              let hole = controller.currentHole
        else { return .inactive }

        let courseId = controller.curatedCourseId
        let holeNumber = hole.holeNumber

        // Club epoch: detect a phone-side club change and bump above the watch's.
        let club = controller.currentClub?.shortName
        if club != lastClubShort {
            lastClubShort = club
            phoneEpoch = max(phoneEpoch, LiveShotCoordinator.shared.lastWatchClubEpoch) + 1
        }
        let clubEpoch = max(phoneEpoch, LiveShotCoordinator.shared.lastWatchClubEpoch)

        let clubs = controller.clubsInPlay.map { c in
            WatchClub(short: c.shortName, name: c.name,
                      avgYards: ClubAverages.shared.yards(for: c),
                      isPutter: c.kind == .putter,
                      teeOnly: c.id == Club.driverID)
        }

        let strokes = controller.currentHoleShots.enumerated().map { idx, shot -> WatchStroke in
            let fromYards: Int? = {
                guard let lat = shot.latitude, let lng = shot.longitude else { return nil }
                return GlassesStateMapper.yardsToGreen(
                    from: .init(latitude: lat, longitude: lng), courseId: courseId, holeNumber: holeNumber)
            }()
            let lie = shot.source == .manual ? "Manual" : (idx == 0 ? "Tee" : Self.lieFor(fromYards))
            return WatchStroke(
                id: shot.id.uuidString,
                clubShort: ClubCatalog.shared.shortName(id: shot.club),
                clubName: ClubCatalog.shared.name(id: shot.club) ?? "—",
                lie: lie,
                fromYards: fromYards,
                time: Self.timeFormatter.string(from: shot.timestamp),
                manual: shot.source == .manual
            )
        }

        let confirmed = ((try? HoleRepository.holesForRound(round.id)) ?? []).filter { $0.confirmedAt != nil }
        let scorecard = confirmed.map { h -> WatchScoreRow in
            let shots = (try? ShotRepository.count(forHole: h.id)) ?? 0
            let penalties = ((try? PenaltyRepository.penaltiesForHole(h.id)) ?? []).reduce(0) { $0 + $1.strokeCount }
            return WatchScoreRow(hole: h.holeNumber, par: h.par, strokes: shots + penalties)
        }

        // Measured from the watch's fix when usable (the phone may be in the cart).
        let distance = GlassesStateMapper.yardsToGreen(
            watchFix: watchFixProvider(), phone: controller.phoneFix(),
            courseId: courseId, holeNumber: holeNumber, at: Date())

        return PhoneStateUpdate(
            isActive: true,
            courseName: round.courseName,
            holeNumber: holeNumber,
            par: hole.par,
            distanceToGreenYards: distance,
            currentClubShortName: club,
            clubEpoch: clubEpoch,
            clubs: clubs,
            strokes: strokes,
            scorecard: scorecard,
            curatedCourseId: courseId,
            holePenaltyStrokes: controller.currentHolePenaltyStrokes,
            holeFullShots: controller.currentHoleShots.lazy.filter { !$0.isPutt }.count,
            unfinishedHole: controller.unfinishedHoleNumber()
        )
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "H:mm"
        return f
    }()

    private static func lieFor(_ yards: Int?) -> String {
        guard let y = yards else { return "Fairway" }
        if y <= 0 { return "Hole" }
        if y < 20 { return "Green" }
        if y < 60 { return "Approach" }
        return "Fairway"
    }
}
