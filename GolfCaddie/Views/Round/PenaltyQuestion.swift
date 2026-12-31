import SwiftUI

/// + PENALTY: which shot it came after and "what happened?" — OB or lost,
/// water, unplayable, wrong ball (+2), other. Adding ends with the kind;
/// changing one saves as you go, with REMOVE and DONE.
struct PenaltyQuestion: View {
    let model: RoundPanelModel
    let actions: RoundPanelActions
    var presentation: QuestionPresentation = .panel
    @Environment(\.palette) private var palette

    private var form: PenaltyFormModel { model.penaltyForm }
    private var isSheet: Bool { presentation.isSheet }
    private var spacing: CGFloat { isSheet ? 8 : 5 }

    var body: some View {
        VStack(alignment: .leading, spacing: isSheet ? 12 : 8) {
            Text(form.title)
                .font(RoundFont.serif(isSheet ? 22 : 17))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let position = form.positionText { positionRow(position) }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: spacing), GridItem(.flexible(), spacing: spacing)],
                      spacing: spacing) {
                ForEach(PenaltyOption.all, content: option)
            }
            if form.editingID != nil, form.isOnMap {
                Text("Drag its marker to where the ball went.")
                    .font(RoundFont.serifItalic(13))
                    .foregroundStyle(palette.ink2)
            }
            if isSheet, form.editingID == nil { existing }
            footer
        }
        .padding(isSheet ? 0 : 10)
        .overlay { if !isSheet { Rectangle().strokeBorder(palette.red, lineWidth: RoundChromeMetrics.rule) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(InRoundAccessibilityID.penaltyQuestion)
    }

    /// ‹ AFTER SHOT 2 · 7i ›
    private func positionRow(_ text: String) -> some View {
        HStack(spacing: 0) {
            step("‹", by: -1, enabled: form.canStepBack, label: "After the shot before",
                 id: InRoundAccessibilityID.penaltyEarlier)
            Text(text)
                .font(RoundFont.mono(isSheet ? 12 : 10))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier(InRoundAccessibilityID.penaltyPosition)
            step("›", by: 1, enabled: form.canStepForward, label: "After the next shot",
                 id: InRoundAccessibilityID.penaltyLater)
        }
        .overlay(Rectangle().strokeBorder(palette.rule, lineWidth: 1))
    }

    private func step(_ glyph: String, by delta: Int, enabled: Bool, label: String, id: String) -> some View {
        Button { actions.stepPenaltyShot(delta) } label: {
            Text(glyph)
                .font(RoundFont.serif(24))
                .foregroundStyle(enabled ? palette.ink : palette.ink3)
                .frame(width: RoundChromeMetrics.minTap, height: RoundChromeMetrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func option(_ option: PenaltyOption) -> some View {
        let picked = form.pickedType == option.type
        return Button { actions.pickPenalty(option.type) } label: {
            VStack(spacing: 1) {
                Text(option.title).font(RoundFont.mono(isSheet ? 12 : 10))
                    .foregroundStyle(picked ? palette.paper : palette.ink)
                Text(option.costText).font(RoundFont.mono(isSheet ? 9 : 8))
                    .foregroundStyle(picked ? palette.paper : palette.red)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(2)
            .frame(maxWidth: .infinity, minHeight: isSheet ? 52 : 44)
            .background(picked ? palette.ink : .clear)
            .overlay(Rectangle().strokeBorder(palette.ink, lineWidth: RoundChromeMetrics.rule))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(option.type.displayName), plus \(option.strokes)")
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier(InRoundAccessibilityID.penaltyOption(option.type))
    }

    /// The hole's penalties, to change one: layouts with the sheet have no shot
    /// list, and one after a shot without a location has no marker.
    @ViewBuilder
    private var existing: some View {
        if !model.penaltyRows.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacing) {
                    StampLabel(text: "CHANGE", size: 9)
                    ForEach(model.penaltyRows) { row in
                        let shot = model.shotRows.first { $0.id == row.afterShotID }
                        Button { actions.editPenalty(row.id) } label: {
                            Text([row.title, shot.map { "AFTER \($0.number)" }].compactMap { $0 }.joined(separator: " · "))
                                .font(RoundFont.mono(10))
                                .foregroundStyle(palette.red)
                                .padding(.horizontal, 10)
                                .frame(minHeight: RoundChromeMetrics.minTap)
                                .overlay(Rectangle().strokeBorder(palette.red, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Change the \(row.title.lowercased()) penalty"
                            + (shot.map { " after shot \($0.number)" } ?? ""))
                        .accessibilityIdentifier(InRoundAccessibilityID.penaltyRow(
                            model.penaltyRows.firstIndex(of: row) ?? 0))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let id = form.editingID {
            HStack(spacing: spacing) {
                OutlineActionButton(title: "REMOVE", isAlert: true) { actions.removePenalty(id) }
                    .accessibilityLabel("Remove this penalty")
                    .accessibilityIdentifier(InRoundAccessibilityID.removePenalty)
                PrimaryActionButton(title: "DONE", fontSize: 11, minHeight: 44, mono: true,
                                    action: actions.cancelQuestion)
                    .accessibilityIdentifier(InRoundAccessibilityID.donePenalty)
            }
        } else {
            Button(action: actions.cancelQuestion) {
                Text("CANCEL")
                    .font(RoundFont.mono(isSheet ? 11 : 10))
                    .foregroundStyle(palette.ink2)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: isSheet ? nil : .infinity, minHeight: RoundChromeMetrics.minTap)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
    }
}
