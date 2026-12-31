import SwiftUI

/// "This hole": one row per shot (tap to select it — then drag its pin or
/// pick a club), each penalty under the shot it came after (tap to change it),
/// + on the line between two shots to add one there, and the next shot on the
/// live hole.
struct ShotList: View {
    let model: RoundPanelModel
    let actions: RoundPanelActions
    var showsTitle = true
    var rowHeight: CGFloat = 44
    /// Only as tall as its rows, scrolling once they no longer fit.
    var fitsContent = false
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsTitle {
                // Review-Open titles the list "Shots"; play keeps "This hole".
                Text(model.mode == .review ? "Shots" : "This hole")
                    .font(.custom(AppFont.serifName, size: 16).weight(.bold).italic())
                    .foregroundStyle(palette.ink)
                    .padding(.bottom, 2)
            }
            if fitsContent {
                ViewThatFits(in: .vertical) {
                    rows
                    scrollingRows
                }
            } else {
                scrollingRows
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(InRoundAccessibilityID.shotList)
    }

    private var scrollingRows: some View {
        ScrollView { rows }.scrollIndicators(.hidden)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.shotRows) { row in
                shotRow(row)
                    .overlay(alignment: .bottom) {
                        if model.offersPenaltyBetweenShots { addPenaltyButton(after: row) }
                    }
                    .zIndex(-Double(row.number)) // the + reaches over the row below
                ForEach(model.penaltyRows(after: row.id)) { penalty in
                    penaltyRow(penalty).zIndex(-Double(row.number) - 0.5)
                }
            }
            ForEach(model.penaltyRows.filter { $0.afterShotID == nil }) { row in penaltyRow(row) }
            if let next = model.nextShotText {
                Text(next)
                    .font(RoundFont.mono(11))
                    .foregroundStyle(palette.ink2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 12)
            } else if model.shotRows.isEmpty, model.penaltyRows.isEmpty {
                Text("No shots yet.")
                    .font(RoundFont.serifItalic(15))
                    .foregroundStyle(palette.ink3)
                    .padding(.vertical, 8)
            }
        }
    }

    private func shotRow(_ row: ShotRowModel) -> some View {
        let color = row.isSelected ? palette.flag : palette.ink
        return Button { actions.selectShot(row.id) } label: {
            HStack {
                Text(row.leftText)
                Spacer(minLength: 8)
                if let distance = row.distanceText { Text(distance).tabularNumerals() }
            }
            .font(RoundFont.mono(12))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: max(rowHeight, RoundChromeMetrics.minTap))
            .background(row.isSelected ? palette.flag.opacity(0.14) : Color.clear, ignoresSafeAreaEdges: [])
            .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(HoleMapAccessibility.shotLabel(number: row.number,
                                                           club: row.needsClub ? nil : row.clubText,
                                                           selected: row.isSelected))
        .accessibilityHint(row.isSelected ? "Double-tap to deselect." : "Double-tap to select, then pick its club.")
    }

    /// Sits on the line under a shot.
    private func addPenaltyButton(after row: ShotRowModel) -> some View {
        Button { actions.askPenaltyAfter(row.id) } label: {
            Image(systemName: "plus")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(palette.red)
                .frame(width: 18, height: 18)
                .background(Circle().fill(palette.paper))
                .overlay(Circle().strokeBorder(palette.red, lineWidth: 1))
                .frame(width: 60, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(y: 16)
        .accessibilityLabel("Add a penalty after shot \(row.number)")
        .accessibilityIdentifier(InRoundAccessibilityID.penaltyAfter(row.number))
    }

    private func penaltyRow(_ row: PenaltyRowModel) -> some View {
        HStack {
            Button { actions.editPenalty(row.id) } label: {
                Text("PEN · \(row.title)")
                    .frame(maxWidth: .infinity, minHeight: RoundChromeMetrics.minTap, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.title.capitalized) penalty")
            .accessibilityHint("Double-tap to change it.")
            .accessibilityIdentifier(InRoundAccessibilityID.penaltyRow(
                model.penaltyRows.firstIndex(of: row) ?? 0))
            Button { actions.removePenalty(row.id) } label: {
                Text("+\(row.strokes) · REMOVE")
                    .frame(minWidth: RoundChromeMetrics.minTap, minHeight: RoundChromeMetrics.minTap,
                           alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(row.title.lowercased()) penalty, \(row.strokes) stroke\(row.strokes == 1 ? "" : "s")")
        }
        .font(RoundFont.mono(11))
        .foregroundStyle(palette.red)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: max(rowHeight, RoundChromeMetrics.minTap))
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 1) }
    }
}
