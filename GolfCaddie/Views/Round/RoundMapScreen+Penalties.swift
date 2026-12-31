import CoreLocation
import SwiftUI

/// The penalty question's own state.
struct PenaltyDraft: Equatable {
    /// The penalty being changed; nil while adding one.
    var editingID: UUID? = nil
    /// Adding: the shot it goes after; nil = the default (the last one).
    var afterShotID: UUID? = nil
}

// Penalties: which shot each came after, and its marker on the map.
extension RoundMapScreen {
    // MARK: What is shown

    func penaltyRows() -> [PenaltyRowModel] {
        guard let session else { return [] }
        return session.penalties.map {
            PenaltyRowModel(id: $0.id, title: Self.penaltyTitle($0.type), strokes: $0.strokeCount,
                            afterShotID: PenaltyPlacement.shot(for: $0, in: session.shots)?.id)
        }
    }

    func penaltyForm() -> PenaltyFormModel {
        guard let session, question == .penalty else { return PenaltyFormModel() }
        let shots = session.shots, index = penaltyShotIndex
        let editing = session.penalties.first { $0.id == penaltyDraft.editingID }
        return PenaltyFormModel(
            editingID: editing?.id, pickedType: editing?.type,
            positionText: index.map { index in
                ["AFTER SHOT \(shots[index].sequenceNumber)", ClubCatalog.shared.shortName(id: shots[index].club)]
                    .compactMap { $0 }.joined(separator: " · ")
            },
            canStepBack: (index ?? 0) > 0, canStepForward: index.map { $0 < shots.count - 1 } ?? false,
            isOnMap: penaltyPins.contains { $0.id == editing?.id })
    }

    /// The shot the open question's penalty comes after.
    private var penaltyShotIndex: Int? {
        guard let session, !session.shots.isEmpty else { return nil }
        let shots = session.shots
        if let editing = session.penalties.first(where: { $0.id == penaltyDraft.editingID }) {
            let shot = PenaltyPlacement.shot(for: editing, in: shots)
            return shots.firstIndex { $0.id == shot?.id }
        }
        if let index = shots.firstIndex(where: { $0.id == penaltyDraft.afterShotID }) { return index }
        // As `HoleSession.addPenalty` does without a shot.
        return (session.isLive ? nil : shots.lastIndex { !$0.isPutt }) ?? shots.count - 1
    }

    var penaltyPins: [HoleMapPenalty] {
        guard let session, !session.isHandScored else { return [] }
        let green = GlassesStateMapper.greenCoordinate(courseId: curatedCourseId, holeNumber: holeNumber)
        return session.penalties.compactMap { penalty in
            let spot = PenaltyPlacement.spot(penalty)
            guard let at = spot ?? PenaltyPlacement.guess(for: penalty, penalties: session.penalties,
                                                          shots: session.shots, green: green) else { return nil }
            return HoleMapPenalty(id: penalty.id, coordinate: at, strokes: penalty.strokeCount,
                                  title: Self.penaltyTitle(penalty.type), isGuess: spot == nil,
                                  isSelected: question == .penalty && penaltyDraft.editingID == penalty.id)
        }
    }

    // MARK: What it does

    /// + PENALTY, after the picked shot when there is one.
    func askPenalty() { askPenalty(after: selectedShotID) }

    func askPenalty(after shotID: UUID?) {
        selectedShotID = nil
        penaltyDraft = PenaltyDraft(afterShotID: shotID)
        question = .penalty
    }

    func editPenalty(_ id: UUID) {
        selectedShotID = nil
        penaltyDraft = PenaltyDraft(editingID: id)
        question = .penalty
        autoHide?.noteInteraction()
    }

    func stepPenaltyShot(_ delta: Int) {
        guard let session, let index = penaltyShotIndex, session.shots.indices.contains(index + delta) else { return }
        let shotID = session.shots[index + delta].id
        guard let id = penaltyDraft.editingID else { return penaltyDraft = PenaltyDraft(afterShotID: shotID) }
        perform("move the penalty") { try session.movePenalty(id, afterShot: shotID) }
    }

    /// Adds one of this kind, or changes the kind of the one being edited.
    func pickPenalty(_ type: PenaltyType) {
        guard let session else { return }
        if let id = penaltyDraft.editingID {
            return perform("change the penalty") { try session.setPenaltyType(type, forPenalty: id) }
        }
        let existing = Set(session.penalties.map(\.id))
        perform("add the penalty") {
            try session.addPenalty(type, afterShot: penaltyDraft.afterShotID)
            question = nil
            let added = session.penalties.first { !existing.contains($0.id) }
            let shot = added.flatMap { PenaltyPlacement.shot(for: $0, in: session.shots) }
            toast = RoundToast(text: PenaltyOption.addedText(
                type, holeNumber: holeNumber, afterShot: shot?.sequenceNumber,
                isOnMap: penaltyPins.contains { $0.id == added?.id }))
        }
    }

    func removePenalty(_ id: UUID) {
        perform("remove the penalty") {
            try session?.removePenalty(id)
            if penaltyDraft.editingID == id {
                question = nil
                penaltyDraft = PenaltyDraft()
            }
        }
    }

    /// The one being changed was undone on the watch or glasses.
    func closeQuestionIfPenaltyGone(_ ids: [UUID]) {
        guard let id = penaltyDraft.editingID, !ids.contains(id) else { return }
        penaltyDraft = PenaltyDraft()
        if question == .penalty { question = nil }
    }

    func placePenalty(_ id: UUID, at coordinate: CLLocationCoordinate2D) {
        perform("move the penalty") { try session?.movePenalty(id, to: coordinate) }
    }
}
