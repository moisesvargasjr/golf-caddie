import Foundation

/// Every word replay shows or speaks (one place, tested).
enum ReplayText {
    static let handScored = "SHOTS NOT TRACKED"
    static let notPlayed = "NOT PLAYED"
    static let noShots = "NO SHOTS"

    /// "A", "B": who a marker belongs to, so colour is never the only cue.
    static func letter(_ player: Int) -> String { player == 0 ? "A" : "B" }

    /// On the map: "2", or "A2" with two golfers; "2 PUTTS" / "A 2 PUTTS".
    static func marker(_ event: ReplayEvent, player: Int?) -> String {
        let who = player.map(letter) ?? ""
        switch event.kind {
        case let .shot(number, _): return who + "\(number)"
        case let .putts(count): return (who.isEmpty ? "" : who + " ") + ScorecardText.putts(count).uppercased()
        }
    }

    /// In the list: "2 · 7i · 150 YD", "~" when the end isn't tracked,
    /// "NO LOCATION" when it can't be drawn.
    static func row(_ event: ReplayEvent, units: Units) -> String {
        switch event.kind {
        case let .putts(count): return ScorecardText.putts(count).uppercased()
        case let .shot(number, club):
            return ["\(number)", club, distance(event, units: units) ?? (event.from == nil ? "NO LOCATION" : nil)]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// "+1 WATER".
    static func row(_ penalty: ReplayPenalty) -> String { "+\(penalty.strokes) \(penalty.name.uppercased())" }

    /// "Oct 23, water penalty, plus 1".
    static func spoken(_ penalty: ReplayPenalty, name: String) -> String {
        "\(name), \(penalty.name.lowercased()) penalty, plus \(penalty.strokes)"
    }

    /// "Oct 23, shot 2, 7i, 150 yards, to the green, about".
    static func spoken(_ event: ReplayEvent, name: String, units: Units) -> String {
        switch event.kind {
        case let .putts(count): return "\(name), \(ScorecardText.putts(count))"
        case let .shot(number, club):
            let length = event.yards.map { yards in
                (event.endIsApproximate ? "about " : "") + "\(units.format(yards: yards).value) \(units.label.lowercased())"
            }
            return [name, "shot \(number)", club, length ?? (event.from == nil ? "no location" : nil)]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    private static func distance(_ event: ReplayEvent, units: Units) -> String? {
        event.yards.map { yards in
            let shown = units.format(yards: yards)
            return (event.endIsApproximate ? "~" : "") + "\(shown.value) \(shown.unit.uppercased())"
        }
    }

    /// "PAR 4 · 385 YD".
    static func caption(par: Int?, yards: Int?, units: Units) -> String {
        let length = yards.map { units.format(yards: $0) }.map { "\($0.value) \($0.unit.uppercased())" }
        let parts = [par.map { "PAR \($0)" }, length].compactMap { $0 }
        return parts.isEmpty ? "PAR —" : parts.joined(separator: " · ")
    }

    /// Rounds told apart by date: with the year when they span years, and the
    /// time when two are on one day.
    static func names(_ rounds: [Round], calendar: Calendar = .current) -> [String] {
        let spansYears = Set(rounds.map { calendar.component(.year, from: $0.startedAt) }).count > 1
        let dates = rounds.map { round in
            ReviewText.dateText(round.startedAt)
                + (spansYears ? " \(calendar.component(.year, from: round.startedAt))" : "")
        }
        return zip(rounds, dates).map { round, date in
            guard dates.filter({ $0 == date }).count > 1 else { return date }
            return "\(date) \(round.startedAt.formatted(date: .omitted, time: .shortened))"
        }
    }
}

enum ReplayID {
    static let root = "replay.root"
    static let close = "replay.close"
    static let title = "replay.hole"
    static let previousHole = "replay.previousHole"
    static let nextHole = "replay.nextHole"
    static let compare = "replay.compare"
    static let previous = "replay.previous"
    static let play = "replay.play"
    static let next = "replay.next"
    static let order = "replay.order"
    static let speed = "replay.speed"
    static func view(_ view: ReplayView) -> String { "replay.view.\(view.rawValue)" }
    static func score(_ player: Int) -> String { "replay.score.\(player)" }
    static func total(_ player: Int) -> String { "replay.total.\(player)" }
    static func event(_ player: Int, _ event: Int) -> String { "replay.event.\(player).\(event)" }
}
