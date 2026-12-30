import SwiftUI

/// A finished round played back from above: numbered shots, their lines and
/// the ball in the air, alone or against another of your rounds on the same
/// course. Read-only.
struct ReplayScreen: View {
    let round: Round
    let hole: Int
    let onClose: () -> Void

    @Environment(\.displayContext) private var display
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @AppStorage("units") private var unitsRaw: String = Units.yards.rawValue
    @State private var replay: ReplayController?
    @State private var candidates: [ReplayLoader.Candidate] = []
    @State private var comparedWith: UUID?
    @State private var loadError: String?
    @State private var chromeBook = ChromeFrameBook()
    @State private var mapFrame: CGRect = .zero
    @State private var safeRect: CGRect?

    private var units: Units { Units(rawValue: unitsRaw) ?? .yards }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let replay {
                    map(replay).ignoresSafeArea()
                    chrome(replay, insets: RoundChromeInsets.make(safeArea: proxy.safeAreaInsets)).ignoresSafeArea()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(.named(ChromeFrames.space))
            .onChange(of: ScreenGeometry(size: proxy.size, safeArea: proxy.safeAreaInsets), initial: true) { _, screen in
                safeRect = CGRect(origin: .zero, size: screen.size)
                mapFrame = ChromeFrames.mapFrame(size: screen.size, safeArea: screen.safeArea)
            }
        }
        .environment(\.chromeFrameSink, ChromeFrameSink { id, owner, frame in
            var next = chromeBook
            if next.report(id, owner: owner, frame: frame) { chromeBook = next }
        })
        .background(Color(uiColor: HoleMapColors.ink).ignoresSafeArea())
        // `onAppear`, not `.task`: GRDB's sync reads trap in a `.task`.
        .onAppear(perform: load)
        // Watching takes minutes without a touch: keep the phone awake.
        .onChange(of: replay?.state.isPlaying ?? false) { _, isPlaying in
            UIApplication.shared.isIdleTimerDisabled = isPlaying
        }
        .onDisappear {
            replay?.pause()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .alert("Couldn't replay this round", isPresented: errorShown) {
            Button("OK", role: .cancel) { if replay == nil { onClose() } }
        } message: {
            Text(loadError ?? "")
        }
    }

    private func map(_ replay: ReplayController) -> some View {
        ReplayMap(controller: replay, state: replay.state, framingRequest: replay.framingRequest,
                  unobstructedRect: ChromeFrames.unobstructedRect(display: display, frames: chromeBook.frames,
                                                                  mapFrame: mapFrame, safeRect: safeRect),
                  units: units, animatesCamera: !reduceMotion)
    }

    // MARK: Chrome

    private static let sidePanelWidth: CGFloat = 316
    private static let bottomPanelMaxWidth: CGFloat = 480

    /// The panel goes under the map on a tall window and beside it on a wide
    /// one, where it stays on the right of the Duo's hinge.
    private func chrome(_ replay: ReplayController, insets: EdgeInsets) -> some View {
        let isWide = display.isLandscape
        let edges = isWide || display.layoutClass == .expanded ? insets
            : EdgeInsets(top: insets.top, leading: 12, bottom: insets.bottom, trailing: 12)
        return ZStack {
            ReplayTitleBar(replay: replay, units: units, candidates: candidates, comparedWith: comparedWith,
                           onClose: onClose, onCompare: compare)
                .frame(maxWidth: isWide ? Self.sidePanelWidth : Self.bottomPanelMaxWidth)
                .fixedSize(horizontal: false, vertical: true)
                .reportsChromeFrame("replay.title")
                .pinned(isWide ? .topLeading : .top, insets: edges)
            ReplayPanel(replay: replay, units: units)
                .frame(maxWidth: isWide ? Self.sidePanelWidth : Self.bottomPanelMaxWidth)
                .fixedSize(horizontal: false, vertical: true)
                .reportsChromeFrame("replay.panel")
                .pinned(isWide ? .bottomTrailing : .bottom, insets: edges)
        }
    }

    // MARK: Data

    private var errorShown: Binding<Bool> {
        Binding(get: { loadError != nil }, set: { if !$0 { loadError = nil } })
    }

    private func load() {
        guard replay == nil else { return }
        do {
            let replay = try ReplayLoader.controller(round: round, hole: hole, reducesMotion: reduceMotion)
            self.replay = replay // a failed read below only costs Compare with…
            candidates = try ReplayLoader.candidates(for: round)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "DebugReplayCompare") { compare(candidates.first) }
            if UserDefaults.standard.bool(forKey: "DebugReplayPlay") { replay.togglePlay() }
            #endif
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// nil: this round alone.
    private func compare(_ other: ReplayLoader.Candidate?) {
        guard let replay else { return }
        do {
            let names = other.map { ReplayText.names([round, $0.round]) }
            let second = try other.map { try ReplayLoader.player(round: $0.round, name: names?.last ?? $0.title) }
            replay.compare(as: names?.first ?? ReviewText.dateText(round.startedAt), with: second)
            comparedWith = other?.id
        } catch {
            loadError = error.localizedDescription
        }
    }
}
