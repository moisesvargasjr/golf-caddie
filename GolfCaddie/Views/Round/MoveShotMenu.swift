import SwiftUI

/// The picked shot was played on another hole: file it there, with the shots
/// after it when the golfer forgot to finish the hole.
struct MoveShotMenu<Label: View>: View {
    let model: RoundPanelModel
    let actions: RoundPanelActions
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu {
            if model.selectedShotHasLater {
                Button("This and later shots to hole \(model.moveNextHole)") {
                    actions.moveSelectedShot(model.moveNextHole, true)
                }
            }
            Button("Only this shot to hole \(model.moveNextHole)") {
                actions.moveSelectedShot(model.moveNextHole, false)
            }
            Button("Only this shot to hole \(model.movePreviousHole)") {
                actions.moveSelectedShot(model.movePreviousHole, false)
            }
            if model.selectedShotHasLater { otherHole("This and later shots to…", andLater: true) }
            otherHole("Only this shot to…", andLater: false)
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Move this shot to another hole")
        .accessibilityIdentifier(InRoundAccessibilityID.moveShot)
        .simultaneousGesture(TapGesture().onEnded { actions.noteInteraction() })
    }

    private func otherHole(_ title: String, andLater: Bool) -> some View {
        Menu(title) {
            ForEach(HoleScoring.holeRange.filter { $0 != model.holeNumber }, id: \.self) { number in
                Button("Hole \(number)") { actions.moveSelectedShot(number, andLater) }
            }
        }
    }
}
