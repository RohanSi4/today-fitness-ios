import Foundation

enum CoachDate {
    /// The coach sends civil days, never timestamps for individual activities.
    static func parse(_ key: String, calendar: Calendar = .current) -> Date? {
        let fields = key.split(separator: "-")
        guard fields.count == 3, fields[0].count == 4, fields[1].count == 2, fields[2].count == 2,
              let year = Int(fields[0]), let month = Int(fields[1]), let day = Int(fields[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              TodayWidgetSnapshot.dayKey(for: date, calendar: calendar) == key else { return nil }
        return date
    }
}

struct CoachRace: Decodable, Equatable {
    let name: String
    let date: String

    // The dashboard only publishes the primary race. These are the two
    // confirmed events from the coach's 2027 season calendar.
    static let season = [
        CoachRace(name: "Charlottesville Marathon", date: "2027-04-03"),
        CoachRace(name: "Rock Hall Olympic", date: "2027-06-05")
    ]

    static func upcoming(primary: CoachRace?, now: Date = .now, calendar: Calendar = .current) -> [CoachRace] {
        var races = season
        if let primary, !primary.name.isEmpty, primary.name.count <= 80,
           CoachDate.parse(primary.date, calendar: calendar) != nil {
            races.removeAll { $0.date == primary.date || $0.name == primary.name }
            races.append(primary)
        }
        return races.filter { ($0.daysLeft(now: now, calendar: calendar) ?? -1) >= 0 }
            .sorted { $0.date < $1.date }
    }

    func daysLeft(now: Date, calendar: Calendar = .current) -> Int? {
        guard let event = CoachDate.parse(date, calendar: calendar) else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: event).day
    }
}

struct CoachLoad: Decodable, Equatable {
    let date: String
    let tss7d: Double
    let ctl: Double
    let atl: Double
    let tsb: Double
    let scored: Int
    let total: Int

    var valid: Bool {
        CoachDate.parse(date) != nil && scored >= 0 && total >= scored
            && (0...50_000).contains(tss7d) && (0...5_000).contains(ctl)
            && (0...5_000).contains(atl) && abs(tsb) <= 5_000
    }
}

struct LoadDay: Decodable, Equatable {
    let date: String
    let ctl: Double
    let atl: Double
    let tss: Double
}

struct CoachActivity: Decodable, Equatable, Identifiable {
    struct Ride: Decodable, Equatable {
        let indoor: Bool?
        let watts: Int?
        let normalizedWatts: Int?
        let rpm: Int?
    }

    struct Swim: Decodable, Equatable {
        let unit: String
        let distance: Double
        let pacePer100Sec: Int?
        let continuous: Double?
    }

    let id = UUID()
    let date: String
    let sport: String
    let distanceMi: Double
    let movingMins: Double
    let paceSecondsPerMile: Int?
    let averageHeartRate: Int?
    let ride: Ride?
    let swim: Swim?

    private enum CodingKeys: CodingKey {
        case date, sport, distanceMi, movingMins, paceSecondsPerMile, averageHeartRate, ride, swim
    }

    var valid: Bool {
        CoachDate.parse(date) != nil && (0...1_440).contains(movingMins) && movingMins > 0
            && (0...1_000).contains(distanceMi) && !sport.isEmpty && sport.count < 50
    }

    var duration: TimeInterval { movingMins * 60 }

    var swimDistance: Double? {
        guard let swim, ["yd", "m"].contains(swim.unit), (1...200_000).contains(swim.distance) else { return nil }
        return swim.distance
    }
}

extension TrainingPlan {
    func coachRuns(calendar: Calendar) -> [RunningWorkoutSummary] {
        activities.compactMap { item in
            guard item.sport == "Run", item.distanceMi > 0,
                  let day = CoachDate.parse(item.date, calendar: calendar) else { return nil }
            // Date-only records are anchored to this local day. Never show a
            // synthetic start/finish time or write these back to Apple Health.
            return RunningWorkoutSummary(
                id: item.id, startedAt: day, endedAt: day, miles: item.distanceMi, duration: item.duration
            )
        }
    }

    func coachCrossTraining(calendar: Calendar) -> [CrossTrainingWorkout] {
        activities.compactMap { item in
            guard let day = CoachDate.parse(item.date, calendar: calendar) else { return nil }
            let sport: CrossTrainingSport
            switch item.sport {
            case "Swim": sport = .swim
            case "Ride": sport = .bike
            default: return nil
            }
            var meters = item.distanceMi * 1_609.344
            if sport == .swim, let distance = item.swimDistance {
                meters = distance * (item.swim?.unit == "yd" ? 0.9144 : 1)
            }
            return CrossTrainingWorkout(
                id: item.id, sport: sport, startedAt: day, endedAt: day,
                duration: item.duration, meters: meters > 0 ? meters : nil
            )
        }
    }
}

struct DashboardEnvelope: Decodable {
    let generatedAt: Date?
    let trainingPlan: TrainingPlan?
    let race: CoachRace?
    let load: CoachLoad?
    let history: [LoadDay]
    let activities: [CoachActivity]
    let dataThrough: String?

    private enum CodingKeys: String, CodingKey {
        case generatedAt, trainingPlan, race, load, loadHistory, health, dataThrough
    }
    private enum HealthKeys: CodingKey { case recentActivities }

    // A malformed optional metric or activity must not take the plan offline.
    private struct Entry<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try root.decodeIfPresent(Date.self, forKey: .generatedAt)
        dataThrough = try? root.decode(String.self, forKey: .dataThrough)
        race = try? root.decode(CoachRace.self, forKey: .race)
        let current = try? root.decode(CoachLoad.self, forKey: .load)
        load = current?.valid == true ? current : nil
        let points = try? root.decode([Entry<LoadDay>].self, forKey: .loadHistory)
        history = (points ?? []).suffix(84).compactMap(\.value).filter {
            CoachDate.parse($0.date) != nil && (0...5_000).contains($0.tss)
                && (0...5_000).contains($0.ctl) && (0...5_000).contains($0.atl)
        }.sorted { $0.date < $1.date }
        let health = try? root.nestedContainer(keyedBy: HealthKeys.self, forKey: .health)
        let recent = try? health?.decode([Entry<CoachActivity>].self, forKey: .recentActivities)
        activities = (recent ?? []).prefix(100).compactMap(\.value).filter(\.valid)
        var plan = try root.decodeIfPresent(TrainingPlan.self, forKey: .trainingPlan)
        plan?.activities = activities
        trainingPlan = plan
    }
}
