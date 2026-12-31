import SwiftUI
import WatchConnectivity

/// Home / landing screen — "The Fairway Logbook".
///
/// Shown when no round is active. Owns Home's state (the Start a round pick,
/// clubs in play, the logbook snapshot, watch status) and its sheets; the
/// arrangement comes from `HomeLayout`:
/// - open Duo held wide → `HomeOpenLayout` (two pages around the hinge);
/// - everything else → `HomeSingleLayout` (the folded design).
struct HomeView: View {
    @Binding var bag: [Club]
    /// Begin: starting hole, clubs left out, mode and course.
    let onStartRound: (HomeStartRequest) -> Void
    let actionError: String?

    /// The Settings "Casual by default" toggle (same key as `RoundController`).
    static let casualDefaultKey = "roundModeDefaultCasual"
    private static let watchPollInterval: Duration = .seconds(3)

    @Environment(\.displayContext) private var display
    @AppStorage("glassesServerEnabled") private var glassesEnabled = false
    @AppStorage(HomeView.casualDefaultKey) private var casualDefault = false

    @State private var startState = HomeStartState(
        mode: .initial(casualDefault: UserDefaults.standard.bool(forKey: HomeView.casualDefaultKey))
    )
    @State private var clubsLeftOut: [String] =
        UserDefaults.standard.stringArray(forKey: ClubsInPlay.leftOutDefaultsKey) ?? []
    @State private var snapshot = HomeData.Snapshot.empty
    @State private var loadError: String?
    @State private var courses: [CuratedCourse] = []
    @State private var courseNames: [String: String] = [:]
    @State private var watch: WatchLinkStatus = .unavailable
    @State private var bagPanelOpen = false
    @State private var showClubsInPlay = false
    @State private var showBagEditor = false
    @State private var showCoursePicker = false
    @State private var coursePreview: CoursePreviewRoute?
    #if DEBUG
    @State private var debugShowLogbook = false
    @State private var debugShowSettings = false
    /// `-DebugOpen roundcard` (the card) / `review-round` (a hole's review).
    @State private var debugRound: Round?
    @State private var debugReviewHole: Int?
    /// `-DebugOpen course-map`: the round opens on its course map (PR 8).
    @State private var debugOpensCourseMap = false
    @State private var debugOpensReplay = false
    #endif

    private var layout: HomeLayout { HomeLayout.resolve(display) }

    var body: some View {
        ZStack {
            PaperBackground().ignoresSafeArea()
            switch layout {
            case .openWide:
                HomeOpenLayout(content: content, actions: actions, bag: $bag,
                               startState: $startState, clubsLeftOut: $clubsLeftOut,
                               bagPanelOpen: $bagPanelOpen)
            case .single:
                HomeSingleLayout(content: content, actions: actions, bag: $bag,
                                 startState: $startState)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(HomeID.root)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showBagEditor) {
            BagSetupView(initialBag: bag, onCancel: { showBagEditor = false }) { saved in
                bag = saved
                showBagEditor = false
            }
        }
        .sheet(isPresented: $showClubsInPlay) {
            ClubsInPlaySheet(bag: bag, leftOut: $clubsLeftOut, onDone: { showClubsInPlay = false })
        }
        .sheet(isPresented: $showCoursePicker) { coursePicker }
        .onChange(of: clubsLeftOut) { _, new in
            UserDefaults.standard.set(new, forKey: ClubsInPlay.leftOutDefaultsKey)
        }
        // Keep the remembered pick honest against the bag: deleted clubs and
        // picks the putter / full-shot rules override drop off, so the
        // checkmarks match the "N of M" count.
        .onChange(of: bag) { _, _ in normalizeClubsLeftOut() }
        .onChange(of: casualDefault) { _, casual in
            startState = startState.with(mode: .initial(casualDefault: casual))
        }
        // The inline bag panel lives on the open Duo's left page; folding
        // carries it over to the sheet.
        .onChange(of: layout) { _, new in
            if new == .single, bagPanelOpen {
                bagPanelOpen = false
                showClubsInPlay = true
            }
        }
        .onAppear {
            refresh()
            normalizeClubsLeftOut()
            openDebugScreenIfRequested()
        }
        .task { await pollWatchStatus() }
        .navigationDestination(item: $coursePreview) { route in
            CoursePreviewScreen(course: route.course, holes: route.holes, initialHole: route.initialHole)
        }
        #if DEBUG
        .navigationDestination(isPresented: $debugShowLogbook) { RoundListView(bag: bag) }
        .navigationDestination(isPresented: $debugShowSettings) { SettingsView(bag: $bag) }
        // A finished round: its card, or straight into a hole's review.
        .navigationDestination(isPresented: debugRoundShown) {
            if let round = debugRound {
                FinishedRoundScreen(round: round, bag: bag, initialHole: debugReviewHole,
                                    opensCourseMap: debugOpensCourseMap, opensReplay: debugOpensReplay,
                                    onDeleted: { refresh() })
            }
        }
        #endif
    }

    #if DEBUG
    private var debugRoundShown: Binding<Bool> {
        Binding(get: { debugRound != nil }, set: { if !$0 { debugRound = nil } })
    }

    /// `-DebugOpen review-round [-DebugReviewHole N]`: a finished round's
    /// review on hole N (default: the round's first hole). Seeds a finished
    /// round when there is none (`DebugScorecardSeed`).
    private func openDebugReview() {
        guard let round = DebugScorecardSeed.finishedRound() else { return }
        let requested = UserDefaults.standard.integer(forKey: "DebugReviewHole")
        debugReviewHole = HoleScoring.holeRange.contains(requested)
            ? requested : ReviewNavigation.firstHole(startingHole: round.startingHole)
        debugRound = round
    }

    /// `-DebugOpen course-preview [-DebugCourse id] [-DebugReviewHole N]`:
    /// that course's preview (default: the first course with anchors).
    private func openDebugCoursePreview() {
        let wanted = UserDefaults.standard.string(forKey: "DebugCourse")
        guard let course = courses.first(where: { $0.id == wanted })
            ?? courses.first(where: { $0.holes.contains { $0.greenAnchor != nil } }) else { return }
        startState = startState.with(courseId: course.id)
        let local = (try? LocalAnchorRepository.anchorsForCourse(course.id)) ?? []
        let hole = UserDefaults.standard.integer(forKey: "DebugReviewHole")
        coursePreview = CoursePreviewRoute(course: course, holes: CoursePreview.holes(course: course, local: local),
                                           initialHole: hole > 0 ? hole : nil)
    }

    /// `-DebugOpen course-map [-DebugReviewHole N]`: a finished round with
    /// every shot placed, opened on its course map (`DebugCourseMapSeed`),
    /// or zoomed into hole N with COURSE MAP to go back out.
    /// `-DebugOpen replay`: the same round's replay, with a second round on
    /// that course to compare with.
    private func openDebugCourseMap(replay: Bool = false) {
        guard let round = DebugCourseMapSeed.round() else { return }
        if replay { DebugCourseMapSeed.seedEarlierRound(like: round) }
        let requested = UserDefaults.standard.integer(forKey: "DebugReviewHole")
        debugReviewHole = HoleScoring.holeRange.contains(requested) ? requested : nil
        debugOpensCourseMap = !replay
        debugOpensReplay = replay
        debugRound = round
    }
    #endif

    // MARK: - Content and actions

    private var content: HomeContent {
        HomeContent(
            snapshot: snapshot,
            bag: bag,
            inPlayCount: ClubsInPlay.resolve(bag: bag, leftOut: clubsLeftOut).count,
            watch: watch,
            glassesEnabled: glassesEnabled,
            courseLabel: startState.courseLabel(names: courseNames),
            actionError: actionError,
            loadError: loadError
        )
    }

    private var actions: HomeActions {
        HomeActions(
            openBag: openBag,
            editBag: { showBagEditor = true },
            pickCourse: { showCoursePicker = true },
            previewCourse: previewCourseAction,
            begin: begin,
            refresh: refresh
        )
    }

    /// PREVIEW: the picked course's holes, read now (sync GRDB, so in the
    /// tap, never a `.task`). nil hides the button.
    private var previewCourseAction: (() -> Void)? {
        guard let id = startState.curatedCourseId, let course = courses.first(where: { $0.id == id }) else {
            return nil
        }
        return {
            let local = (try? LocalAnchorRepository.anchorsForCourse(id)) ?? []
            coursePreview = CoursePreviewRoute(course: course,
                                               holes: CoursePreview.holes(course: course, local: local))
        }
    }

    private func openBag() {
        if layout == .openWide {
            bagPanelOpen = true
        } else {
            showClubsInPlay = true
        }
    }

    private func begin() {
        let leftOut = ClubsInPlay.normalized(bag: bag, leftOut: clubsLeftOut)
        onStartRound(startState.request(clubsLeftOut: leftOut))
    }

    private var coursePicker: some View {
        CoursePickerSheet(
            courses: courses,
            current: startState.curatedCourseId,
            onPick: { id in
                startState = startState.with(courseId: id)
                showCoursePicker = false
            },
            onCancel: { showCoursePicker = false },
            onRefresh: {
                // B29: pull-to-refresh bypasses the hourly catalog throttle.
                await CourseSyncClient.shared.syncIfStale(force: true)
                let fresh = await CourseDataRepository.allCoursesFromAsyncContext()
                courses = fresh
                courseNames = Dictionary(fresh.map { ($0.id, $0.name) },
                                         uniquingKeysWith: { first, _ in first })
                return fresh
            }
        )
    }

    // MARK: - Data

    private func refresh() {
        do {
            snapshot = try HomeData.load()
            loadError = nil
        } catch {
            loadError = "Couldn't load rounds: \(error.localizedDescription)"
        }
        let catalog = HomeData.courseNames()
        courses = catalog.courses
        courseNames = catalog.names
    }

    private func normalizeClubsLeftOut() {
        // An empty bag means it hasn't loaded yet — don't wipe the pick.
        guard !bag.isEmpty else { return }
        let normalized = ClubsInPlay.normalized(bag: bag, leftOut: clubsLeftOut)
        if normalized != clubsLeftOut { clubsLeftOut = normalized }
    }

    private func pollWatchStatus() async {
        while !Task.isCancelled {
            let next = Self.readWatchStatus()
            if next != watch { watch = next }
            try? await Task.sleep(for: Self.watchPollInterval)
        }
    }

    private static func readWatchStatus() -> WatchLinkStatus {
        guard WCSession.isSupported() else { return .unavailable }
        let session = WCSession.default
        return WatchLinkStatus.resolve(isSupported: true,
                                       isActivated: session.activationState == .activated,
                                       isPaired: session.isPaired,
                                       isAppInstalled: session.isWatchAppInstalled,
                                       isReachable: session.isReachable)
    }

    /// `-DebugOpen home` lands here with nothing opened; `logbook`,
    /// `settings`, `bag`, `roundcard` (a finished round's card), `review-round`
    /// (its review on a hole) and `course-map` open from Home.
    private func openDebugScreenIfRequested() {
        #if DEBUG
        switch DebugHarness.openScreen {
        case "logbook": debugShowLogbook = true
        case "settings": debugShowSettings = true
        case "bag": openBag()
        case "roundcard": debugRound = DebugScorecardSeed.finishedRound()
        case "review-round": openDebugReview()
        case "course-map": openDebugCourseMap()
        case "replay": openDebugCourseMap(replay: true)
        case "course-preview": openDebugCoursePreview()
        default: break
        }
        #endif
    }
}

#Preview {
    NavigationStack {
        HomeView(
            bag: .constant(ClubConfiguration.recommendedDefault.bag.compactMap { id in
                Club.seedCatalog.first { $0.id == id }
            }),
            onStartRound: { _ in },
            actionError: nil
        )
    }
    .themedRoot()
}
