import Combine
import Foundation

@MainActor
final class TrainingPlanService: ObservableObject {
    static let shared = TrainingPlanService()

    @Published private(set) var plan: TrainingPlan?
    @Published private(set) var dashboard: DashboardEnvelope?
    @Published private(set) var isLoading = false
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var errorMessage: String?

    private let endpoint = URL(string: "https://rohansingh04.com/api/running/ingest")!
    private let cacheURL: URL
    private let session: URLSession
    private let maximumResponseBytes = 2_000_000

    init(session: URLSession = .shared, cacheURL: URL? = nil) {
        self.session = session
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.cacheURL = cacheURL ?? base.appendingPathComponent("today-plan.json")
#if DEBUG
        if PostRunReviewFixture.isEnabled {
            plan = PostRunReviewFixture.plan()
            lastUpdated = .now
            return
        }
#endif
        loadCache()
    }

    var today: TrainingPlanDay? { day(on: Date()) }

    /// The plan row for a calendar day *on this device*.
    ///
    /// This used to format the date with `dayFormatter`, which is pinned to GMT
    /// on purpose: the plausibility bounds below do pure key arithmetic and must
    /// not drift with the zone. Borrowing it here meant the Today card rolled
    /// over to tomorrow's workout the instant UTC did - 5pm Pacific, 8pm Eastern
    /// - so an evening session was shown the next day's run while the Lock
    /// Screen widget, the week view and the watch hand-off, all of which resolve
    /// the day through `Calendar.current`, still showed the right one.
    ///
    /// `TodayWidgetSnapshot.dayKey` is the shared spelling of that resolution,
    /// and it reads the calendar per call rather than freezing a formatter's
    /// zone for the life of the process.
    func day(on date: Date, calendar: Calendar = .current) -> TrainingPlanDay? {
        guard let plan else { return nil }
        let key = TodayWidgetSnapshot.dayKey(for: date, calendar: calendar)
        return plan.days.first { $0.date == key }
    }

    func refresh() async {
#if DEBUG
        if PostRunReviewFixture.isEnabled { return }
#endif
        if isLoading { return }
        isLoading = true
        defer { isLoading = false }

        do {
            var request = URLRequest(url: endpoint)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            guard data.count <= maximumResponseBytes else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            let envelope = try Self.decoder.decode(DashboardEnvelope.self, from: data)
            guard envelope.trainingPlan.map(Self.isPlausible) ?? (envelope.load != nil || !envelope.activities.isEmpty) else {
                throw URLError(.cannotParseResponse)
            }
            if let last = dashboard?.generatedAt, let incoming = envelope.generatedAt, incoming < last {
                throw URLError(.badServerResponse)
            }
            errorMessage = nil
            if let timestamp = envelope.generatedAt, timestamp == dashboard?.generatedAt { return }
            apply(envelope)
            try? data.write(to: cacheURL, options: .atomic)
        } catch {
            // Only claim a fallback exists when one actually does. On a fresh install
            // with no cache this used to point at a saved version that was not there.
            errorMessage = plan == nil
                ? "Could not load this week's plan. Check the connection and pull to refresh."
                : "Could not refresh the plan. Showing the last saved version."
        }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              data.count <= maximumResponseBytes,
              let envelope = try? Self.decoder.decode(DashboardEnvelope.self, from: data),
              envelope.trainingPlan.map(Self.isPlausible) ?? true else {
            return
        }
        apply(envelope)
    }

    private func apply(_ envelope: DashboardEnvelope) {
        dashboard = envelope
        plan = envelope.trainingPlan
        lastUpdated = envelope.generatedAt
    }

    static func isPlausible(_ plan: TrainingPlan) -> Bool {
        let datePattern = /^\d{4}-\d{2}-\d{2}$/
        guard CoachDate.parse(plan.weekStart) != nil, CoachDate.parse(plan.weekEnd) != nil,
              Set(plan.days.map(\.date)).count == plan.days.count,
              let earliestAllowedDay = shiftedDateKey(plan.weekStart, days: -7) else {
            return false
        }
        return plan.weekStart.wholeMatch(of: datePattern) != nil
            && plan.weekEnd.wholeMatch(of: datePattern) != nil
            && plan.weekStart <= plan.weekEnd
            && plan.prescribedMiles >= 0
            && plan.prescribedMiles <= 250
            && (1...14).contains(plan.days.count)
            && plan.days.allSatisfy { day in
                day.date.wholeMatch(of: datePattern) != nil
                    && CoachDate.parse(day.date) != nil
                    // The coach publishes next week on Sunday and carries up to
                    // seven closing days from the current week so Today does not
                    // go blank during the handoff. They are display bridges, not
                    // part of the new week's prescribed mileage.
                    && day.date >= earliestAllowedDay
                    && day.date <= plan.weekEnd
                    && day.text.count <= 300
                    && day.details.count <= 12
                    && day.details.allSatisfy { $0.count <= 500 }
            }
    }

    private static func shiftedDateKey(_ key: String, days: Int) -> String? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: parts[0],
            month: parts[1],
            day: parts[2]
        )
        guard let date = components.date,
              let shifted = calendar.date(byAdding: .day, value: days, to: date) else {
            return nil
        }
        return dayFormatter.string(from: shifted)
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let container = try value.singleValueContainer()
            let string = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: string) { return date }
            let standard = ISO8601DateFormatter()
            guard let date = standard.date(from: string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date: \(string)"
                )
            }
            return date
        }
        return decoder
    }()
}
