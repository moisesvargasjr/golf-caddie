import SwiftUI

/// Under (or beside) the replay's map: each golfer's shots and strokes so
/// far, then the playback controls.
struct ReplayPanel: View {
    let replay: ReplayController
    let units: Units

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            ForEach(replay.players.indices, id: \.self) { player in
                ReplayPlayerRow(replay: replay, player: player, units: units)
                Rectangle().fill(palette.rule).frame(height: 1)
            }
            controls
        }
        .chromeBox(opacity: RoundChromeMetrics.panelOpacity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ReplayID.root)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            control("backward.end.fill", label: "Previous shot", id: ReplayID.previous, action: replay.previous)
            Button(action: replay.togglePlay) {
                Image(systemName: replay.state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(palette.paper)
                    .frame(width: 64, height: RoundChromeMetrics.minTap)
                    .background(palette.ink)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(replay.state.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier(ReplayID.play)
            control("forward.end.fill", label: "Next shot", id: ReplayID.next, action: replay.next)
            Spacer(minLength: 4)
            if replay.players.count > 1 {
                text(replay.order == .together ? "TOGETHER" : "IN TURNS", label: "Order", id: ReplayID.order) {
                    replay.set(order: replay.order == .together ? .alternate : .together)
                }
            }
            text(replay.state.speed.title, label: "Speed", id: ReplayID.speed) {
                let all = ReplaySpeed.allCases
                let index = all.firstIndex(of: replay.state.speed) ?? 0
                replay.set(speed: all[(index + 1) % all.count])
            }
        }
        .padding(6)
    }

    private func control(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(palette.ink)
                .frame(width: 48, height: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// A setting that steps to its next value on a tap.
    private func text(_ title: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(RoundFont.mono(11))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 10)
                .frame(minWidth: RoundChromeMetrics.minTap, minHeight: RoundChromeMetrics.minTap)
                .overlay(Rectangle().strokeBorder(palette.rule, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 6)
        .accessibilityLabel(label)
        .accessibilityValue(title.lowercased())
        .accessibilityIdentifier(id)
    }
}

/// One golfer: letter, date, running total, strokes on the hole, and the
/// hole's shots — tap one to go there.
private struct ReplayPlayerRow: View {
    let replay: ReplayController
    let player: Int
    let units: Units

    @Environment(\.palette) private var palette

    private var hole: ReplayHole? { replay.replayHole(player) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                badge
                StampLabel(text: replay.players[player].name, size: 11, color: palette.ink)
                if let total { StampLabel(text: "TOTAL \(total)", size: 9).accessibilityIdentifier(ReplayID.total(player)) }
                Spacer(minLength: 0)
                Text(strokes)
                    .font(RoundFont.serif(22))
                    .foregroundStyle(palette.ink)
                    .monospacedDigit()
                    .accessibilityLabel(strokesSpoken)
                    .accessibilityIdentifier(ReplayID.score(player))
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            shots
        }
    }

    private var badge: some View {
        Text(replay.players.count > 1 ? ReplayText.letter(player) : " ")
            .font(RoundFont.mono(11))
            .foregroundStyle(Color(uiColor: ReplayColors.outline))
            .frame(width: 20, height: 20)
            .background(Circle().fill(Color(uiColor: ReplayColors.player(player))))
            .overlay(Circle().strokeBorder(Color(uiColor: ReplayColors.outline), lineWidth: 1.5))
            .accessibilityHidden(true)
    }

    private var showsScore: Bool { replay.state.isHoleDone || hole?.events.isEmpty != false }

    /// The card's score once the hole is over, strokes so far until then.
    private var strokes: String {
        guard let hole else { return "—" }
        if showsScore { return hole.score.map(String.init) ?? "—" }
        return "\(hole.strokes(afterEvents: replay.finishedEvents(player)))"
    }

    private var strokesSpoken: String {
        guard let hole, !showsScore else { return strokes == "—" ? "No score" : "Score \(strokes)" }
        return "\(ScorecardText.strokes(hole.strokes(afterEvents: replay.finishedEvents(player)))) so far"
    }

    private var total: Int? {
        replay.players[player].total(through: replay.state.isHoleDone ? replay.hole : replay.hole - 1)
    }

    @ViewBuilder
    private var shots: some View {
        if let hole, !hole.events.isEmpty {
            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(hole.events.indices, id: \.self) { index in
                            shot(hole.events[index], index)
                            ForEach(Array(hole.penalties.filter { $0.afterEvents == index + 1 }.enumerated()),
                                    id: \.offset) { _, penalty in
                                Text(ReplayText.row(penalty))
                                    .font(RoundFont.mono(10))
                                    .foregroundStyle(palette.red)
                                    .padding(.horizontal, 6)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .onChange(of: replay.currentEvent(player)) { _, current in
                    if let current { withAnimation { scroller.scrollTo(current, anchor: .center) } }
                }
            }
            .id(replay.hole)
        } else {
            StampLabel(text: emptyText, size: 10)
                .frame(minHeight: RoundChromeMetrics.minTap)
                .padding(.horizontal, 10)
        }
    }

    private var emptyText: String {
        switch hole?.status {
        case .handScored: return ReplayText.handScored
        case .notPlayed: return ReplayText.notPlayed
        case .tracked, .missing, nil: return ReplayText.noShots
        }
    }

    private func shot(_ event: ReplayEvent, _ index: Int) -> some View {
        let isCurrent = replay.currentEvent(player) == index
        return Button { replay.jump(to: ReplayMove(player: player, event: index)) } label: {
            Text(ReplayText.row(event, units: units))
                .font(RoundFont.mono(11))
                .foregroundStyle(isCurrent ? palette.paper : palette.ink)
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .background(isCurrent ? palette.ink : .clear)
                .overlay(Rectangle().strokeBorder(palette.rule, lineWidth: 1))
                .frame(minHeight: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(index)
        .accessibilityLabel(ReplayText.spoken(event, name: replay.players[player].name, units: units))
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
        .accessibilityIdentifier(ReplayID.event(player, index))
    }
}
