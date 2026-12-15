import Foundation

enum CrossTrainingSport: String, CaseIterable, Codable {
    case swim
    case bike

    var title: String { self == .swim ? "Swim" : "Bike" }
    var symbol: String { self == .swim ? "figure.pool.swim" : "figure.outdoor.cycle" }
}

struct CrossTrainingWorkout: Identifiable, Equatable, Codable {
    let id: UUID
    let sport: CrossTrainingSport
    let startedAt: Date
    let endedAt: Date
    let duration: TimeInterval
    /// Indoor rides and some pool recordings only have a duration.
    let meters: Double?

    var distanceLabel: String? {
        guard let meters, meters > 0, meters.isFinite else { return nil }
        switch sport {
        case .swim: return "\(meters.formatted(.number.precision(.fractionLength(0)))) m"
        case .bike: return "\(formatMiles(meters / 1_609.344)) mi"
        }
    }
}

struct CrossTrainingPlan: Equatable {
    let minutes: Int?
    let maximumMinutes: Int?
    let isOptional: Bool

    var durationLabel: String? {
        guard let minutes else { return nil }
        if let maximumMinutes { return "\(minutes)–\(maximumMinutes) min" }
        return "\(minutes) min"
    }

    /// Both coach formats specify the sport on the summary line and its
    /// duration in a separate sentence. Match that sentence before reading
    /// minutes, since one day can contain several different targets.
    init?(sport: CrossTrainingSport, tasks: [String], details: [String]) {
        let verbs = sport == .swim ? ["swim"] : ["bike ride", "ride", "bike"]
        guard let task = tasks.first(where: { verbs.contains($0.removingOptionalPrefix) }) else { return nil }
        isOptional = task.hasPrefix("optional ")
        let sentence = details.lazy.map { $0.lowercased().removingOptionalPrefix }
            .first { sentence in verbs.contains { sentence.hasPrefix($0 + " ") } }
        let range = sentence.flatMap(Self.minuteRange)
        minutes = range?.lowerBound
        maximumMinutes = range.flatMap { $0.upperBound > $0.lowerBound ? $0.upperBound : nil }
    }

    static func minuteRange(in sentence: String) -> ClosedRange<Int>? {
        guard let match = sentence.firstMatch(of: /\b(\d{1,4})(?:\s*(?:to|–|-)\s*(\d{1,4}))?\s*min(?:ute)?s?\b/),
              let lower = Int(match.1), (1...1440).contains(lower) else { return nil }
        let upper = match.2.flatMap { Int($0) } ?? lower
        guard (lower...1440).contains(upper) else { return nil }
        return lower...upper
    }

    func isComplete(_ workout: CrossTrainingWorkout?) -> Bool {
        guard let workout, workout.duration > 0 else { return false }
        guard let minutes else { return true }
        return workout.duration >= Double(minutes * 60) * WeeklyDaySnapshot.easyDayCompletion
    }
}

extension String {
    fileprivate var removingOptionalPrefix: String {
        hasPrefix("optional ") ? String(dropFirst("optional ".count)) : self
    }
}
