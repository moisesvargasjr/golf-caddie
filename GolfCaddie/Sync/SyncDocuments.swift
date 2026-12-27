import Foundation

// The cloud format, specified in docs/SYNC_FORMAT.md. These types are kept
// apart from the database models on purpose: a column can be renamed without
// changing what older phones, or a future web app, read.
//
// Adding an optional field is compatible. Anything else — a rename, a new
// meaning, a NEW ENUM CASE (`Shot.source`, `teeShot`, …) — needs a version bump.

protocol SyncDocument: Codable, Equatable {
    static var format: String { get }
    static var currentVersion: Int { get }
    var format: String { get }
    var formatVersion: Int { get }
}

/// One finished round, readable without the app's database: it carries the
/// clubs and the course card it was played with.
struct RoundDocument: SyncDocument {
    static let format = "golfcaddie.round"
    static let currentVersion = 1

    var format: String = Self.format
    var formatVersion: Int = Self.currentVersion
    var id: UUID
    var startedAt: Date
    var endedAt: Date
    var mode: RoundMode?
    var startingHole: Int?
    var notes: String?
    var course: Course?
    /// Clubs the round's shots (or `clubsLeftOut`) refer to.
    var clubs: [SyncClub]
    var clubsLeftOut: [String]?
    var holes: [Hole]

    struct Course: Codable, Equatable {
        /// Curated catalog id; nil when the course isn't in the catalog.
        var id: String?
        var name: String?
        var holes: [CourseHole]
    }

    struct CourseHole: Codable, Equatable {
        var number: Int
        var par: Int
        var yards: Double?
        var strokeIndex: Int?
    }

    struct Hole: Codable, Equatable {
        var id: UUID
        var number: Int
        var par: Int?
        var confirmedAt: Date?
        var scoreSource: HoleScoreSource?
        var handStrokes: Int?
        var handPutts: Int?
        var teeShot: TeeShotResult?
        var girOverride: Bool?
        var shots: [Shot]
        var penalties: [Penalty]
    }

    struct Shot: Codable, Equatable {
        var id: UUID
        var sequence: Int
        var timestamp: Date
        var lat: Double?
        var lng: Double?
        var accuracy: Double?
        var hadGPS: Bool
        var club: String?
        var source: ShotSource
        var notes: String?
        var isPutt: Bool
        var confidence: Double?
        /// Set = left out of the score, but restorable.
        var excludedAt: Date?
        var locationSource: ShotLocationSource?
        var locationDisagreementMeters: Double?
    }

    struct Penalty: Codable, Equatable {
        var id: UUID
        var type: PenaltyType
        var strokes: Int
        var timestamp: Date
        var notes: String?
    }
}

/// A round's GPS trail, separate because it is far larger than the round.
struct TrailDocument: SyncDocument {
    static let format = "golfcaddie.trail"
    static let currentVersion = 1

    var format: String = Self.format
    var formatVersion: Int = Self.currentVersion
    var roundID: UUID
    var points: [Point]

    struct Point: Codable, Equatable {
        var id: UUID
        var timestamp: Date
        var lat: Double
        var lng: Double
        var accuracy: Double
        var source: TracePointSource?
    }
}

/// Every club, archived ones included, plus the bag in order.
struct BagDocument: SyncDocument {
    static let format = "golfcaddie.bag"
    static let currentVersion = 1

    var format: String = Self.format
    var formatVersion: Int = Self.currentVersion
    var clubs: [SyncClub]
    /// Club ids in bag order; nil = no bag has been set up.
    var bag: [String]?
}

/// The tee and green the golfer captured for one hole of a course.
struct AnchorDocument: SyncDocument {
    static let format = "golfcaddie.anchor"
    static let currentVersion = 1

    var format: String = Self.format
    var formatVersion: Int = Self.currentVersion
    var courseID: String
    var holeNumber: Int
    var tee: GeoPoint?
    var green: GeoPoint?
    var capturedAt: Date
}

struct SyncClub: Codable, Equatable {
    var id: String
    var name: String
    var shortName: String
    var kind: ClubKind
    var defaultYards: Int
    var sortOrder: Int
    var isArchived: Bool
}

// MARK: - JSON

enum SyncError: Error, Equatable {
    /// Written by a newer app. Leave it on the server and ask for an update.
    case unsupportedVersion(format: String, version: Int)
    case wrongFormat(expected: String, found: String)
    /// Readable, but not something this app would ever write.
    case invalidDocument(String)
}

enum SyncCoding {
    private struct Header: Decodable {
        var format: String
        var formatVersion: Int
    }

    static func encode<T: SyncDocument>(_ document: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(string(from: date))
        }
        return try encoder.encode(document)
    }

    /// Checks format and version before the body, so a newer document reports
    /// itself as newer rather than as corrupt.
    static func decode<T: SyncDocument>(_ type: T.Type, from data: Data) throws -> T {
        let header = try JSONDecoder().decode(Header.self, from: data)
        guard header.format == T.format else {
            throw SyncError.wrongFormat(expected: T.format, found: header.format)
        }
        guard (1...T.currentVersion).contains(header.formatVersion) else {
            throw SyncError.unsupportedVersion(format: header.format, version: header.formatVersion)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a UTC date: \(text)")
            }
            return date
        }
        return try decoder.decode(type, from: data)
    }

    /// `2026-12-26T18:04:05.123Z`. The milliseconds are rounded, not
    /// truncated, so a date survives any number of round trips.
    static func string(from date: Date) -> String {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let fraction = ((ms % 1000) + 1000) % 1000
        let whole = Date(timeIntervalSince1970: Double((ms - fraction) / 1000))
        return whole.formatted(.iso8601).dropLast() + String(format: ".%03dZ", Int(fraction))
    }

    static func date(from text: String) -> Date? {
        let withFraction = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        guard let parsed = withFraction ?? (try? Date(text, strategy: .iso8601)) else { return nil }
        return Date(timeIntervalSince1970: (parsed.timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}
