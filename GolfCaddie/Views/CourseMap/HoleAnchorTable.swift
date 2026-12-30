import CoreLocation
import Foundation

/// Every hole's tee, green and par for a course, read once. A local capture
/// wins over the curated anchor, as everywhere else. Empty without a matched
/// course: maps then draw only shots.
struct HoleAnchorTable {
    let byHole: [Int: HolePathAnchors]
    let pars: [Int: Int]

    static func load(courseId: String?) -> HoleAnchorTable {
        guard let courseId else { return HoleAnchorTable(byHole: [:], pars: [:]) }
        let curated = try? CourseDataRepository.course(byId: courseId)
        let local = (try? LocalAnchorRepository.anchorsForCourse(courseId)) ?? []
        let byHole = HoleScoring.holeRange.map { number -> (Int, HolePathAnchors) in
            let curatedHole = curated?.hole(number)
            let localHole = local.first { $0.holeNumber == number }
            return (number, HolePathAnchors(tee: (localHole?.tee ?? curatedHole?.teeAnchor)?.coordinate,
                                            green: (localHole?.green ?? curatedHole?.greenAnchor)?.coordinate))
        }
        let pars = (curated?.holes ?? []).map { ($0.number, $0.par) }
        return HoleAnchorTable(byHole: Dictionary(uniqueKeysWithValues: byHole),
                               pars: Dictionary(pars, uniquingKeysWith: { first, _ in first }))
    }
}
