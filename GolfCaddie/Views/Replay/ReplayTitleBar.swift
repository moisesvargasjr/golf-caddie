import SwiftUI

/// Top of the replay: ‹ CARD, the hole with ‹ ›, what the camera shows, and
/// who to compare with.
struct ReplayTitleBar: View {
    let replay: ReplayController
    let units: Units
    let candidates: [ReplayLoader.Candidate]
    let comparedWith: UUID?
    let onClose: () -> Void
    let onCompare: (ReplayLoader.Candidate?) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onClose) {
                    Text("‹ CARD")
                        .font(RoundFont.mono(10)).tracking(0.8)
                        .foregroundStyle(palette.ink)
                        .padding(.horizontal, 12)
                        .frame(minHeight: RoundChromeMetrics.minTap)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to the card")
                .accessibilityIdentifier(ReplayID.close)
                title
                Spacer(minLength: 0)
                step("‹", to: replay.holeBefore, label: "Previous hole", id: ReplayID.previousHole)
                step("›", to: replay.holeAfter, label: "Next hole", id: ReplayID.nextHole)
            }
            Rectangle().fill(palette.rule).frame(height: 1)
            HStack(spacing: 0) {
                ForEach(ReplayView.allCases, id: \.self, content: viewButton)
                Spacer(minLength: 0)
                if !candidates.isEmpty { compareMenu }
            }
        }
        .chromeBox()
    }

    private var title: some View {
        let shown = replay.players.indices.lazy.compactMap { replay.replayHole($0) }
        return VStack(alignment: .leading, spacing: 1) {
            Text("Hole \(replay.hole)")
                .font(RoundFont.serif(20))
                .foregroundStyle(palette.ink)
            StampLabel(text: ReplayText.caption(par: shown.compactMap(\.par).first, yards: shown.compactMap(\.yards).first,
                                                units: units), size: 9)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(ReplayID.title)
    }

    private func step(_ glyph: String, to hole: Int?, label: String, id: String) -> some View {
        Button { if let hole { replay.open(hole: hole) } } label: {
            Text(glyph)
                .font(RoundFont.serif(26))
                .foregroundStyle(hole == nil ? palette.ink3 : palette.ink)
                .frame(width: RoundChromeMetrics.minTap, height: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(hole == nil)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func viewButton(_ view: ReplayView) -> some View {
        let isOn = replay.view == view
        return Button { replay.set(view: view) } label: {
            Text(view.rawValue.uppercased())
                .font(RoundFont.mono(10)).tracking(0.6)
                .foregroundStyle(isOn ? palette.paper : palette.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: 28)
                .background(isOn ? palette.ink : .clear)
                .frame(minHeight: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, view == .auto ? 6 : 0)
        .accessibilityLabel(view == .auto ? "Auto view" : "Show the \(view.rawValue)")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
        .accessibilityIdentifier(ReplayID.view(view))
    }

    private var compareMenu: some View {
        Menu {
            if comparedWith != nil { Button("Only this round") { onCompare(nil) } }
            Section("Your rounds here") {
                ForEach(candidates) { other in
                    Button { onCompare(other) } label: {
                        if other.id == comparedWith {
                            Label(other.title, systemImage: "checkmark")
                        } else {
                            Text(other.title)
                        }
                    }
                }
            }
        } label: {
            Text(comparedWith == nil ? "COMPARE WITH…" : "COMPARING")
                .font(RoundFont.mono(10)).tracking(0.6)
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Compare with another round")
        .accessibilityIdentifier(ReplayID.compare)
    }
}
