import Foundation

// Field-by-field conversions between the database models and the documents.

extension SyncClub {
    init(_ club: Club) {
        self.init(id: club.id, name: club.name, shortName: club.shortName, kind: club.kind,
                  defaultYards: club.defaultYards, sortOrder: club.sortOrder, isArchived: club.isArchived)
    }
}

extension Club {
    init(_ club: SyncClub) {
        self.init(id: club.id, name: club.name, shortName: club.shortName, kind: club.kind,
                  defaultYards: club.defaultYards, sortOrder: club.sortOrder, isArchived: club.isArchived)
    }
}

extension AnchorDocument {
    init(_ anchor: LocalCourseAnchor) {
        self.init(courseID: anchor.courseId, holeNumber: anchor.holeNumber, tee: anchor.tee,
                  green: anchor.green, capturedAt: anchor.capturedAt)
    }
}

extension Round {
    init(_ document: RoundDocument) {
        self.init(id: document.id, startedAt: document.startedAt, endedAt: document.endedAt,
                  courseName: document.course?.name, notes: document.notes,
                  curatedCourseId: document.course?.id, clubsLeftOut: document.clubsLeftOut,
                  mode: document.mode, startingHole: document.startingHole)
    }
}

extension RoundDocument.Hole {
    init(_ hole: Hole, shots: [Shot], penalties: [Penalty]) {
        self.init(id: hole.id, number: hole.holeNumber, par: hole.par, confirmedAt: hole.confirmedAt,
                  scoreSource: hole.scoreSource, handStrokes: hole.handStrokes, handPutts: hole.handPutts,
                  teeShot: hole.teeShot, girOverride: hole.girOverride,
                  shots: shots.map(RoundDocument.Shot.init), penalties: penalties.map(RoundDocument.Penalty.init))
    }
}

extension Hole {
    init(_ hole: RoundDocument.Hole, roundID: UUID) {
        self.init(id: hole.id, roundID: roundID, holeNumber: hole.number, par: hole.par,
                  confirmedAt: hole.confirmedAt, scoreSource: hole.scoreSource, handStrokes: hole.handStrokes,
                  handPutts: hole.handPutts, teeShot: hole.teeShot, girOverride: hole.girOverride)
    }
}

extension RoundDocument.Shot {
    init(_ shot: Shot) {
        self.init(id: shot.id, sequence: shot.sequenceNumber, timestamp: shot.timestamp, lat: shot.latitude,
                  lng: shot.longitude, accuracy: shot.gpsAccuracy, hadGPS: shot.hadGPS, club: shot.club,
                  source: shot.source, notes: shot.notes, isPutt: shot.isPutt, confidence: shot.confidence,
                  excludedAt: shot.excludedAt, locationSource: shot.locationSource,
                  locationDisagreementMeters: shot.locationDisagreementMeters)
    }
}

extension Shot {
    init(_ shot: RoundDocument.Shot, holeID: UUID) {
        self.init(id: shot.id, holeID: holeID, sequenceNumber: shot.sequence, timestamp: shot.timestamp,
                  latitude: shot.lat, longitude: shot.lng, gpsAccuracy: shot.accuracy, hadGPS: shot.hadGPS,
                  club: shot.club, source: shot.source, notes: shot.notes, isPutt: shot.isPutt,
                  confidence: shot.confidence, excludedAt: shot.excludedAt, locationSource: shot.locationSource,
                  locationDisagreementMeters: shot.locationDisagreementMeters)
    }
}

extension RoundDocument.Penalty {
    init(_ penalty: Penalty) {
        self.init(id: penalty.id, type: penalty.type, strokes: penalty.strokeCount,
                  timestamp: penalty.timestamp, notes: penalty.notes)
    }
}

extension Penalty {
    init(_ penalty: RoundDocument.Penalty, holeID: UUID) {
        self.init(id: penalty.id, holeID: holeID, type: penalty.type, strokeCount: penalty.strokes,
                  timestamp: penalty.timestamp, notes: penalty.notes)
    }
}
