import Combine
import Foundation
import HealthKit
import WidgetKit

struct RunningWorkoutSummary: Codable, Equatable, Identifiable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date
    let miles: Double
    let duration: TimeInterval

    var paceSecondsPerMile: Double? {
        guard miles > 0 else { return nil }
        return duration / miles
    }
}

struct TrainingWorkouts: Sendable {
    var runs: [RunningWorkoutSummary] = []
    var crossTraining: [CrossTrainingWorkout] = []

    /// Apple Watch and another recorder can both write the same ride. Prefer
    /// the more complete recording, without discarding a second trip that day.
    func deduplicated() -> TrainingWorkouts {
        var distinct = TrainingWorkouts()
        for run in runs.sorted(by: { $0.duration > $1.duration }) {
            if !distinct.runs.contains(where: {
                Self.sameRecording(run.startedAt, run.endedAt, $0.startedAt, $0.endedAt)
            }) {
                distinct.runs.append(run)
            }
        }
        let byCoverage = crossTraining.sorted { lhs, rhs in
            if (lhs.meters == nil) != (rhs.meters == nil) { return lhs.meters != nil }
            return lhs.duration > rhs.duration
        }
        for workout in byCoverage {
            if !distinct.crossTraining.contains(where: {
                $0.sport == workout.sport &&
                    Self.sameRecording(workout.startedAt, workout.endedAt, $0.startedAt, $0.endedAt)
            }) {
                distinct.crossTraining.append(workout)
            }
        }
        return distinct
    }

    private static func sameRecording(_ start: Date, _ end: Date, _ otherStart: Date, _ otherEnd: Date) -> Bool {
        let overlap = min(end, otherEnd).timeIntervalSince(max(start, otherStart))
        let longest = max(end.timeIntervalSince(start), otherEnd.timeIntervalSince(otherStart))
        return longest > 0 && overlap >= longest * 0.8
    }
}

protocol RunningWorkoutProviding: Sendable {
    var isHealthDataAvailable: Bool { get }
    func requestWorkoutAuthorization() async throws
    func fetchRunningWorkouts(start: Date, end: Date) async throws -> [RunningWorkoutSummary]
    func fetchTrainingWorkouts(start: Date, end: Date) async throws -> TrainingWorkouts
}

extension RunningWorkoutProviding {
    func fetchTrainingWorkouts(start: Date, end: Date) async throws -> TrainingWorkouts {
        try await TrainingWorkouts(runs: fetchRunningWorkouts(start: start, end: end))
    }
}

@MainActor
final class RunningWorkoutService: ObservableObject {
    static let shared = RunningWorkoutService()

    @Published private(set) var workouts: [RunningWorkoutSummary] = []
    @Published private(set) var crossTraining: [CrossTrainingWorkout] = []
    @Published private(set) var lastUpdated: Date?

    /// True when the last read of Apple Health failed or was refused.
    ///
    /// `refresh` used to drop the error on the floor with `try?`, which left the
    /// week showing a confident "0 of 26.1 miles". That is the same failure the
    /// widget had: nothing on screen distinguished an unread Health store from a
    /// week he genuinely did not run. Only meaningful while `workouts` is still
    /// empty, since a later failure keeps the last good list rather than
    /// clearing it.
    @Published private(set) var lastReadFailed = false

    private let healthStore: any RunningWorkoutProviding
    private var refreshGeneration = 0

    init(healthStore: any RunningWorkoutProviding = HealthKitManager.shared) {
        self.healthStore = healthStore
#if DEBUG
        if PostRunReviewFixture.isEnabled {
            workouts = [PostRunReviewFixture.run()]
            lastUpdated = .now
        }
#endif
    }

    func start() async {
#if DEBUG
        if PostRunReviewFixture.isEnabled { return }
#endif
        if ProcessInfo.processInfo.arguments.contains("-useMockData") { return }
        guard healthStore.isHealthDataAvailable else { return }

        // This is the call that actually shows the Health prompt, because it is
        // the first one to run with a UI attached. `App.init` re-registers the
        // workout observer once it resolves - observing is owned there, since
        // that is the only code that runs on a background launch, and a watch run
        // syncing to a locked phone is exactly a background launch.
        try? await healthStore.requestWorkoutAuthorization()
        await refresh()
    }

    func refresh() async {
#if DEBUG
        if PostRunReviewFixture.isEnabled { return }
#endif
        guard healthStore.isHealthDataAvailable else { return }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: .now)
        let start = calendar.date(byAdding: .day, value: -14, to: startOfToday) ?? startOfToday
        let end = Date().addingTimeInterval(60)
        do {
            let fetched = try await healthStore.fetchTrainingWorkouts(start: start, end: end).deduplicated()
            // An earlier foreground query can finish after the observer has
            // already delivered a newly recorded session.
            guard generation == refreshGeneration else { return }
            workouts = fetched.runs.sorted { $0.startedAt > $1.startedAt }
            crossTraining = fetched.crossTraining.sorted { $0.startedAt > $1.startedAt }
            lastUpdated = .now
            lastReadFailed = false
        } catch {
            guard generation == refreshGeneration else { return }
            // The list is deliberately left alone. Stale runs beat blank ones,
            // and the flag is what tells the week not to claim a zero.
            lastReadFailed = true
        }
    }

    /// Whether the week's run totals should be presented as fact.
    ///
    /// False only when nothing has ever been read successfully, which is the one
    /// case where a zero on screen is a guess rather than a number.
    var hasTrustworthyRunData: Bool { !(lastReadFailed && lastUpdated == nil) }
}

struct WeeklyDaySnapshot: Identifiable, Equatable {
    let date: Date
    let dateKey: String
    let dayLabel: String
    let plannedRunMiles: Double?
    let plannedLift: WorkoutKind?
    let plannedOther: String?
    /// The coach marked this day as the week's hard session.
    let isKeyDay: Bool
    let run: RunningWorkoutSummary?
    let lift: WorkoutSession?
    let extraLift: WorkoutSession?

    var plannedSwim: CrossTrainingPlan?
    var plannedBike: CrossTrainingPlan?
    var swim: CrossTrainingWorkout?
    var bike: CrossTrainingWorkout?
    var runIsOptional = false
    var liftIsOptional = false
    var plannedRunMinutes: Int?
    var runWithoutDistance = false

    /// The coach's own one-line summary for the day, e.g. "14 mile long run".
    /// Defaulted so the PostRunDashboard fixture and tests keep compiling.
    var planText: String? = nil

    /// The coach's expanded instructions: effort, heart-rate ceiling, target
    /// pace, venue, routing, fuelling. Generated by `publicPlanDayDetails` on
    /// the coach side and shipped in the plan payload, where they sat unread —
    /// the app has been receiving these the whole time and rendering none of
    /// them, so the pace guidance only ever existed in the coaching log.
    var details: [String] = []

    /// Whether the day's calendar leaves room for what the coach prescribed.
    ///
    /// Defaulted to `.unknown` so every existing construction site, fixture, and
    /// test keeps compiling, and — more importantly — so a day with no schedule
    /// attached never reads as "fine." Populated by `withSchedule`.
    var fit: DayFit = .unknown

    /// How much of the prescribed distance counts the run as done.
    ///
    /// This was a flat 0.90, and the Jul 29 5K time trial is exactly why that was
    /// wrong. The plan read "6.1 mile run" — 2mi warmup, 5K all-out, 1mi cooldown —
    /// and the cooldown mile was prescribed as a WALK back to the car. Recorded
    /// running came to 5.39mi, which is 88.4%, so for the rest of the day after a
    /// maximal effort the widget kept asking for another run, over 0.7 of a mile the
    /// plan never intended him to run.
    ///
    /// Key days get the looser bar because their total is mostly scaffolding: the
    /// session is the hard piece in the middle, and how much of the warmup and
    /// cooldown he jogs rather than walks should not decide whether the day counts.
    /// Ordinary days stay tighter, because on an easy day the mileage IS the session.
    ///
    /// Being generous is the right call here in a way it would not be in the coach's
    /// adherence scoring. This is a PROMPT, not a scorekeeper — the training log reads
    /// real distances from the watch independently, so a lenient tick costs nothing,
    /// while a false "not done" nags someone who already did the work.
    static let easyDayCompletion = 0.75
    static let keyDayCompletion = 0.60

    var id: String { dateKey }
    var hasRun: Bool { plannedRunMiles != nil || runWithoutDistance }
    var runCompleted: Bool {
        guard hasRun, let run else { return false }
        let fraction = isKeyDay ? Self.keyDayCompletion : Self.easyDayCompletion
        if let plannedRunMiles {
            return run.miles >= max(0.5, plannedRunMiles * fraction)
        }
        if let plannedRunMinutes {
            return run.duration >= Double(plannedRunMinutes * 60) * fraction
        }
        return true
    }
    /// Whether there is anything worth opening the row for.
    var hasCoachDetail: Bool {
        !details.isEmpty || !(planText ?? "").isEmpty
    }

    var liftCompleted: Bool { plannedLift != nil && lift != nil }
    var swimCompleted: Bool { plannedSwim?.isComplete(swim) == true }
    var bikeCompleted: Bool { plannedBike?.isComplete(bike) == true }
    var hasRequiredWork: Bool {
        (hasRun && !runIsOptional) || (plannedLift != nil && !liftIsOptional)
            || plannedSwim?.isOptional == false || plannedBike?.isOptional == false
    }
    var hasActivity: Bool {
        run != nil || lift != nil || extraLift != nil || swim != nil || bike != nil
    }
    var isFullyComplete: Bool {
        if !hasRequiredWork {
            return runCompleted || liftCompleted || swimCompleted || bikeCompleted
        }
        return (!hasRun || runIsOptional || runCompleted)
            && (plannedLift == nil || liftIsOptional || liftCompleted)
            && (plannedSwim?.isOptional != false || swimCompleted)
            && (plannedBike?.isOptional != false || bikeCompleted)
    }
}

struct WeeklyTrainingSnapshot: Equatable {
    let startDate: Date
    let endDate: Date
    let prescribedMiles: Double
    let days: [WeeklyDaySnapshot]

    var inWeekDays: [WeeklyDaySnapshot] {
        days.filter { $0.date >= startDate && $0.date <= endDate }
    }

    var completedMiles: Double {
        inWeekDays.compactMap(\.run).reduce(0) { $0 + $1.miles }
    }

    var completedRuns: Int { inWeekDays.compactMap(\.run).count }
    var completedSwims: Int { inWeekDays.compactMap(\.swim).count }
    var completedRides: Int { inWeekDays.compactMap(\.bike).count }

    var completedLifts: Int {
        inWeekDays.reduce(0) { total, day in
            total + (day.lift == nil ? 0 : 1) + (day.extraLift == nil ? 0 : 1)
        }
    }

    var workingSets: Int {
        inWeekDays.reduce(0) { total, day in
            total + (day.lift?.completedSetCount ?? 0) + (day.extraLift?.completedSetCount ?? 0)
        }
    }

    func containsInDeclaredWeek(_ date: Date, calendar: Calendar = .current) -> Bool {
        let value = calendar.startOfDay(for: date)
        return value >= calendar.startOfDay(for: startDate)
            && value <= calendar.startOfDay(for: endDate)
    }

    func day(for date: Date, calendar: Calendar = .current) -> WeeklyDaySnapshot? {
        days.first { calendar.isDate($0.date, inSameDayAs: date) }
    }
}

extension WeeklyTrainingSnapshot {
    /// Attach calendar fit to every day.
    ///
    /// Kept as a decoration rather than a parameter on `WeeklyTrainingBuilder`
    /// because the plan and the calendar arrive independently and refresh at
    /// different rates: the coach publishes weekly, EventKit changes whenever a
    /// meeting moves. Rebuilding the whole week to re-read a gap would couple
    /// two things that have no reason to be coupled.
    func withSchedule(
        calendarDays: [CalendarDay],
        recentRuns: [RunningWorkoutSummary],
        calendar: Calendar = .current
    ) -> WeeklyTrainingSnapshot {
        let pace = TrainingWindowPlanner.learnedPace(from: recentRuns)
        let decorated = days.map { day -> WeeklyDaySnapshot in
            var copy = day
            copy.fit = TrainingWindowPlanner.fit(
                plannedRunMiles: day.runIsOptional || day.runCompleted ? nil : day.plannedRunMiles,
                plannedLift: day.liftIsOptional || day.liftCompleted ? nil : day.plannedLift,
                swimMinutes: day.plannedSwim?.isOptional == false && !day.swimCompleted ? day.plannedSwim?.minutes : nil,
                bikeMinutes: day.plannedBike?.isOptional == false && !day.bikeCompleted ? day.plannedBike?.minutes : nil,
                runMinutes: day.runIsOptional || day.runCompleted ? nil : day.plannedRunMinutes,
                calendarDay: calendarDays.first { calendar.isDate($0.date, inSameDayAs: day.date) },
                date: day.date,
                paceSecondsPerMile: pace,
                calendar: calendar
            )
            return copy
        }
        return WeeklyTrainingSnapshot(
            startDate: startDate,
            endDate: endDate,
            prescribedMiles: prescribedMiles,
            days: decorated
        )
    }

    /// Days in the declared week whose prescribed work has nowhere to go.
    var scheduleConflicts: [WeeklyDaySnapshot] {
        days.filter { $0.fit.isConflict && containsInDeclaredWeek($0.date) }
    }
}

enum WeeklyTrainingBuilder {
    static func build(
        plan: TrainingPlan?,
        runs: [RunningWorkoutSummary],
        crossTraining: [CrossTrainingWorkout] = [],
        lifts: [WorkoutSession],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> WeeklyTrainingSnapshot {
        let plannedDays = plan?.days
            .compactMap { day -> (TrainingPlanDay, Date)? in
                guard let date = date(from: day.date, calendar: calendar) else { return nil }
                return (day, date)
            }
            .sorted { $0.1 < $1.1 }

        let dates: [Date]
        if let plannedDays, !plannedDays.isEmpty {
            dates = plannedDays.map(\.1)
        } else {
            var trainingCalendar = calendar
            trainingCalendar.firstWeekday = 2
            let interval = trainingCalendar.dateInterval(of: .weekOfYear, for: now)
            let start = interval?.start ?? calendar.startOfDay(for: now)
            dates = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        }

        // The dashboard has dates, not exact timestamps. On each local day
        // prefer Health's recordings for each sport independently, falling
        // back to the coach's FIT data only for missing sports.
        let coachRuns = plan?.coachRuns(calendar: calendar) ?? []
        let coachCrossTraining = plan?.coachCrossTraining(calendar: calendar) ?? []
        let days = dates.map { date -> WeeklyDaySnapshot in
            let key = TodayWidgetSnapshot.dayKey(for: date, calendar: calendar)
            let planned = plan?.days.first { $0.date == key }
            let dayRuns = runs.filter { calendar.isDate($0.startedAt, inSameDayAs: date) }
            let combinedRun = combine(dayRuns.isEmpty ? coachRuns.filter {
                calendar.isDate($0.startedAt, inSameDayAs: date)
            } : dayRuns)
            func activity(_ sport: CrossTrainingSport) -> CrossTrainingWorkout? {
                func matches(_ workout: CrossTrainingWorkout) -> Bool {
                    workout.sport == sport && calendar.isDate(workout.startedAt, inSameDayAs: date)
                }
                let local = crossTraining.filter(matches)
                return combine(local.isEmpty ? coachCrossTraining.filter(matches) : local)
            }
            let dayLifts = lifts
                .filter { calendar.isDate($0.endedAt ?? $0.startedAt, inSameDayAs: date) }
                .sorted { $0.startedAt < $1.startedAt }
            let matchedLift = planned?.workoutKind.flatMap { kind in
                dayLifts.first { $0.kind == kind }
            }
            let extraLift = dayLifts.first { $0.id != matchedLift?.id }

            return WeeklyDaySnapshot(
                date: date,
                dateKey: key,
                dayLabel: date.formatted(.dateTime.weekday(.abbreviated)),
                plannedRunMiles: planned?.plannedRunMiles,
                plannedLift: planned?.workoutKind,
                plannedOther: planned?.isRestOnly == true ? "Recovery" : nil,
                isKeyDay: planned?.isKeyDay ?? false,
                run: combinedRun,
                lift: matchedLift,
                extraLift: extraLift,
                plannedSwim: planned?.plannedSwim,
                plannedBike: planned?.plannedBike,
                swim: activity(.swim),
                bike: activity(.bike),
                runIsOptional: planned?.runIsOptional ?? false,
                liftIsOptional: planned?.liftIsOptional ?? false,
                plannedRunMinutes: planned?.plannedRunMinutes,
                runWithoutDistance: planned?.hasRun == true && planned?.plannedRunMiles == nil,
                planText: planned?.text,
                details: planned?.details ?? []
            )
        }

        let declaredStart = plan.flatMap { date(from: $0.weekStart, calendar: calendar) }
        let declaredEnd = plan.flatMap { date(from: $0.weekEnd, calendar: calendar) }
        return WeeklyTrainingSnapshot(
            startDate: declaredStart ?? dates.first ?? now,
            endDate: declaredEnd ?? dates.last ?? now,
            prescribedMiles: plan?.prescribedMiles ?? days.compactMap(\.plannedRunMiles).reduce(0, +),
            days: days
        )
    }

    private static func combine(_ runs: [RunningWorkoutSummary]) -> RunningWorkoutSummary? {
        guard let first = runs.min(by: { $0.startedAt < $1.startedAt }),
              let last = runs.max(by: { $0.endedAt < $1.endedAt }) else { return nil }
        return RunningWorkoutSummary(
            id: first.id,
            startedAt: first.startedAt,
            endedAt: last.endedAt,
            miles: runs.reduce(0) { $0 + $1.miles },
            duration: runs.reduce(0) { $0 + $1.duration }
        )
    }

    private static func combine(_ sessions: [CrossTrainingWorkout]) -> CrossTrainingWorkout? {
        guard let first = sessions.min(by: { $0.startedAt < $1.startedAt }),
              let last = sessions.max(by: { $0.endedAt < $1.endedAt }) else { return nil }
        let distances = sessions.compactMap(\.meters)
        return CrossTrainingWorkout(
            id: first.id, sport: first.sport, startedAt: first.startedAt, endedAt: last.endedAt,
            duration: sessions.reduce(0) { $0 + $1.duration },
            meters: distances.count == sessions.count ? distances.reduce(0, +) : nil
        )
    }

    private static func date(from key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        return components.date
    }
}

@MainActor
enum TodayWidgetPublisher {
    /// - Returns: whether a payload actually reached the widget. False means the
    ///   Lock Screen is still showing whatever it showed before, which after a
    ///   run has just landed is a stale prompt for work already done. Callers on
    ///   a background wake must not treat that as finished - see
    ///   `TodayWidgetRefresh`, which is what retries it.
    @discardableResult
    static func publish(
        store: TodayStore,
        plan: TrainingPlan?,
        runs: [RunningWorkoutSummary],
        crossTraining: [CrossTrainingWorkout] = [],
        workout: TodayWidgetWorkout? = nil,
        catalog: ExerciseCatalog,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        guard let publication = makePublication(
            store: store,
            plan: plan,
            runs: runs,
            crossTraining: crossTraining,
            workout: workout,
            catalog: catalog,
            now: now,
            calendar: calendar
        ) else { return false }
        let snapshot = publication.snapshot

        guard let defaults = UserDefaults(suiteName: TodayWidgetSnapshot.appGroupIdentifier),
              let data = try? JSONEncoder().encode(snapshot) else { return false }
        defaults.removeObject(forKey: TodayWidgetSnapshot.legacyDefaultsKey)
        defaults.set(data, forKey: TodayWidgetSnapshot.defaultsKey)
        WidgetCenter.shared.reloadTimelines(ofKind: TodayWidgetSnapshot.widgetKind)

        let liveState = TodayLiveActivityStateBuilder.make(
            snapshot: snapshot,
            day: publication.day,
            week: publication.week,
            workout: workout,
            now: now
        )
        Task {
            await TodayLiveActivityManager.shared.updateIfPresented(with: liveState)
        }
        return true
    }

    /// Nil when the store could not read its file. A background launch on a locked
    /// phone - a watch run syncing at 6am - brings the store up empty under
    /// `.completeFileProtection`. Publishing that told the Lock Screen to "Log
    /// morning weight" for a day already logged and zeroed the week's mileage.
    /// Keeping yesterday's payload is strictly better than publishing a lie.
    static func makeSnapshot(
        store: TodayStore,
        plan: TrainingPlan?,
        runs: [RunningWorkoutSummary],
        crossTraining: [CrossTrainingWorkout] = [],
        workout: TodayWidgetWorkout? = nil,
        catalog: ExerciseCatalog,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> TodayWidgetSnapshot? {
        makePublication(
            store: store,
            plan: plan,
            runs: runs,
            crossTraining: crossTraining,
            workout: workout,
            catalog: catalog,
            now: now,
            calendar: calendar
        )?.snapshot
    }

    private static func makePublication(
        store: TodayStore,
        plan: TrainingPlan?,
        runs: [RunningWorkoutSummary],
        crossTraining: [CrossTrainingWorkout],
        workout: TodayWidgetWorkout?,
        catalog: ExerciseCatalog,
        now: Date,
        calendar: Calendar
    ) -> (snapshot: TodayWidgetSnapshot, day: WeeklyDaySnapshot?, week: WeeklyTrainingSnapshot)? {
        guard store.hasReliableData else { return nil }
        let week = WeeklyTrainingBuilder.build(
            plan: plan,
            runs: runs,
            crossTraining: crossTraining,
            lifts: store.workouts,
            now: now,
            calendar: calendar
        )
        let day = week.day(for: now, calendar: calendar)
        // Resolved with the same local day key the widget uses. Reading it off
        // `plan.days` in UTC is the bug that had the Today card offering
        // tomorrow's run every evening.
        let todayKey = TodayWidgetSnapshot.dayKey(for: now, calendar: calendar)
        let planLine = plan?.days.first { $0.date == todayKey }?.text
        // Published a day early so the widget can roll past midnight on its own.
        // The extension has no read path to the plan, so anything it is going to
        // say tomorrow morning has to be in the payload before he puts the phone
        // down tonight.
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)
        let tomorrowKey = tomorrow.map { TodayWidgetSnapshot.dayKey(for: $0, calendar: calendar) }
        let tomorrowPlanLine = tomorrowKey.flatMap { key in plan?.days.first { $0.date == key }?.text }
        let finishedLift = store.workouts.first {
            calendar.isDate($0.endedAt ?? $0.startedAt, inSameDayAs: now)
        }

        let snapshot = makeSnapshot(
            weightLogged: store.weights.contains { calendar.isDate($0.date, inSameDayAs: now) },
            day: day,
            week: week,
            workout: workout,
            planLine: planLine,
            recap: recap(lift: finishedLift, day: day, catalog: catalog),
            tomorrowDateKey: tomorrowPlanLine == nil ? nil : tomorrowKey,
            tomorrowPlanLine: tomorrowPlanLine,
            now: now,
            calendar: calendar
        )
        return (snapshot, day, week)
    }

    /// What today came to, for the idle widget to hand back.
    ///
    /// One builder on purpose. The Live Activity used to assemble this itself,
    /// and a second copy of a rule is how the two surfaces disagree.
    ///
    /// A finished RUN has to clear the plan line the same way a finished lift
    /// does. Without that the Lock Screen kept reciting "THRESHOLD SESSION #2,
    /// 7mi total" hours after the 7 miles were on the watch, because `recap`
    /// only knew about lifts while `planLine` is published unconditionally.
    ///
    /// Lift wins when both happened: it is the longer session and the one whose
    /// detail he cannot reconstruct from memory. A PARTIAL run does not qualify
    /// at all, because he still owes the rest and the plan line is still true.
    static func recap(
        lift: WorkoutSession?,
        day: WeeklyDaySnapshot?,
        catalog: ExerciseCatalog
    ) -> TodayWidgetRecap? {
        // A recap takes precedence over the plan in every widget family.
        // Never let a completed first session hide the rest of a double.
        if let day, day.hasRequiredWork && !day.isFullyComplete { return nil }
        if let lift {
            return TodayWidgetRecap(
                title: lift.workoutTitle,
                sets: lift.completedSetCount,
                durationLabel: lift.durationLabel,
                regions: WorkoutMuscleCoverage.regionSummary(for: lift, catalog: catalog)
            )
        }
        guard let day else { return nil }
        if let run = day.run, !day.hasRun || day.runCompleted {
            return TodayWidgetRecap(
                title: "Run",
                miles: run.miles,
                durationLabel: runDurationLabel(run.duration)
            )
        }
        let finished = [day.swim, day.bike].compactMap { $0 }.max { $0.endedAt < $1.endedAt }
        guard let finished else { return nil }
        return TodayWidgetRecap(title: finished.sport.title, durationLabel: runDurationLabel(finished.duration))
    }

    /// Matches `WorkoutSession.durationLabel` so a run recap and a lift recap
    /// read the same way on the same line.
    static func runDurationLabel(_ duration: TimeInterval) -> String? {
        guard duration > 0 else { return nil }
        let minutes = max(1, Int(duration / 60))
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    static func makeSnapshot(
        weightLogged: Bool,
        day: WeeklyDaySnapshot?,
        week: WeeklyTrainingSnapshot,
        workout: TodayWidgetWorkout? = nil,
        planLine: String? = nil,
        recap: TodayWidgetRecap? = nil,
        tomorrowDateKey: String? = nil,
        tomorrowPlanLine: String? = nil,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> TodayWidgetSnapshot {
        // A lift he is standing in the middle of outranks every other prompt.
        // Without this the Lock Screen still said "Log morning weight" at set
        // eleven, because the weight really was unlogged.
        let display = workout.map(displayState(workout:))
            ?? displayState(weightLogged: weightLogged, day: day)
        return TodayWidgetSnapshot(
            generatedAt: now,
            dateKey: TodayWidgetSnapshot.dayKey(for: now, calendar: calendar),
            phase: display.phase,
            headline: display.headline,
            detail: display.detail,
            symbolName: display.symbol,
            deepLink: display.deepLink,
            week: TodayWidgetWeek(
                completedMiles: week.completedMiles,
                plannedMiles: week.prescribedMiles,
                completedRuns: week.completedRuns,
                completedLifts: week.completedLifts
            ),
            // Stamped from the week the totals were actually built from, which is
            // the coach plan's Monday-to-Sunday week when a plan is loaded. The
            // widget cannot derive this itself, and guessing it from the locale
            // calendar made Sunday and the next Monday look like one week.
            weekStartKey: TodayWidgetSnapshot.dayKey(for: week.startDate, calendar: calendar),
            weekEndKey: TodayWidgetSnapshot.dayKey(for: week.endDate, calendar: calendar),
            workout: workout,
            planLine: planLine,
            recap: recap,
            tomorrowDateKey: tomorrowDateKey,
            tomorrowPlanLine: tomorrowPlanLine
        )
    }

    /// The prompt for a session already under way.
    ///
    /// `detail` stays generic here: the rectangular widget renders the movement
    /// itself, behind `privacySensitive`, and this string is the one the inline
    /// family shows with no redaction available to it.
    private static func displayState(
        workout: TodayWidgetWorkout
    ) -> (phase: TodayWidgetPhase, headline: String, detail: String, symbol: String, deepLink: URL) {
        (
            .remaining,
            workout.title,
            "\(workout.completedSets) of \(workout.plannedSets) sets down",
            "dumbbell.fill",
            URL(string: "today://workout")!
        )
    }

    private static func displayState(
        weightLogged: Bool,
        day: WeeklyDaySnapshot?
    ) -> (phase: TodayWidgetPhase, headline: String, detail: String, symbol: String, deepLink: URL) {
        if !weightLogged {
            return (
                .weight,
                "Log morning weight",
                "Then see what is on for today",
                "scalemass.fill",
                URL(string: "today://weight")!
            )
        }

        guard let day else {
            return (
                .unavailable,
                "Open Today",
                "Refresh your plan",
                "arrow.clockwise",
                URL(string: "today://")!
            )
        }

        if day.isFullyComplete {
            return (
                .done,
                "Done for the day",
                "Everything is checked off",
                "checkmark.circle.fill",
                URL(string: "today://history")!
            )
        }

        var remaining: [(name: String, symbol: String)] = []
        if day.plannedSwim?.isOptional == false && !day.swimCompleted {
            remaining.append(("Swim", CrossTrainingSport.swim.symbol))
        }
        if day.plannedBike?.isOptional == false && !day.bikeCompleted {
            remaining.append(("Bike", CrossTrainingSport.bike.symbol))
        }
        if day.hasRun && !day.runIsOptional && !day.runCompleted {
            remaining.append(("Run", "figure.run"))
        }
        if day.plannedLift != nil && !day.liftIsOptional && !day.liftCompleted {
            remaining.append(("Strength", "dumbbell.fill"))
        }
        guard let first = remaining.first else {
            if day.planText == nil {
                return (.unavailable, "Open Today", "Refresh your plan", "arrow.clockwise", URL(string: "today://")!)
            }
            let isRest = day.plannedOther == "Recovery"
            return (
                isRest ? .recovery : .plan,
                isRest ? "Recovery day" : "Today’s plan",
                day.planText ?? "Open Today",
                isRest ? "moon.stars.fill" : "calendar",
                URL(string: "today://")!
            )
        }
        let multiple = remaining.count > 1
        let headline = multiple
            ? first.name + " + " + remaining.dropFirst().map { $0.name.lowercased() }.joined(separator: " + ")
            : "\(first.name) remaining"
        return (
            multiple ? .plan : .remaining,
            headline,
            "Open Today for the private plan",
            first.symbol,
            first.name == "Strength" ? URL(string: "today://workout")! : URL(string: "today://")!
        )
    }
}
