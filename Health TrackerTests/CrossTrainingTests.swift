import Foundation
import Testing
@testable import Health_Tracker

@MainActor
struct CrossTrainingTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private let start = Date(timeIntervalSince1970: 1_797_508_800) // Dec 17, 2026 at noon UTC

    private func plan(_ text: String, _ details: [String] = []) -> TrainingPlan {
        let day = TrainingPlanDay(
            date: TodayWidgetSnapshot.dayKey(for: start, calendar: calendar),
            dayLabel: "Thu", text: text, isKeyDay: false, details: details
        )
        return TrainingPlan(weekStart: day.date, weekEnd: day.date, prescribedMiles: 0, days: [day])
    }

    private func workout(
        _ sport: CrossTrainingSport, minutes: Int, offset: TimeInterval = 0, meters: Double? = nil
    ) -> CrossTrainingWorkout {
        let begin = start.addingTimeInterval(offset)
        let duration = Double(minutes * 60)
        return CrossTrainingWorkout(
            id: UUID(), sport: sport, startedAt: begin, endedAt: begin.addingTimeInterval(duration),
            duration: duration, meters: meters
        )
    }

    @Test func stackedPlanUsesEachSportsOwnDuration() {
        let day = plan("swim + optional bike ride", [
            "Swim for 30 to 40 minutes, technique only with no hard sets.",
            "Optional ride 45 minutes in Zone 2."
        ]).days[0]
        #expect(day.plannedSwim?.minutes == 30)
        #expect(day.plannedSwim?.durationLabel == "30–40 min")
        #expect(day.plannedSwim?.isOptional == false)
        #expect(day.plannedBike?.minutes == 45)
        #expect(day.plannedBike?.isOptional == true)
        #expect(day.plannedRunMiles == nil)
        #expect(plan("20 mile bike ride + 3 mile run").days[0].plannedRunMiles == 3)
        #expect(plan("rest", ["Skip the swim."]).days[0].plannedSwim == nil)
    }

    @Test func aFinishedSwimOrRideLeavesTheTodayCardsTaskList() {
        let day = plan("Swim + Bike ride + 4 mile run with strides", [
            "Swim 35 minutes.", "Ride 45 minutes in Zone 2.", "Run 4 miles easy."
        ]).days[0]
        #expect(day.remainingTasks(runCompleted: false, liftCompleted: false).count == 3)
        let afterSwim = day.remainingTasks(runCompleted: false, liftCompleted: false, swimCompleted: true)
        #expect(afterSwim == ["Bike ride", "4 mile run with strides"])
        #expect(day.remainingDetails(runCompleted: false, liftCompleted: false, swimCompleted: true, bikeCompleted: true)
            == ["Run 4 miles easy."])
        // A run with strides is still a run, never a ride.
        #expect(day.remainingTasks(runCompleted: true, liftCompleted: false, bikeCompleted: true).isEmpty == false)
        #expect(day.remainingTasks(runCompleted: true, liftCompleted: false, swimCompleted: true, bikeCompleted: true).isEmpty)
        #expect(day.shortTaskName("Bike ride") == "ride")
    }

    @Test func aRecordedSwimDoesNotDismissTheRideOrCountAsRunning() throws {
        let prescription = plan("swim + bike ride", ["Swim 40 minutes.", "Ride 45 minutes in Zone 2."])
        let swim = workout(.swim, minutes: 38, meters: 1_200)
        let partial = WeeklyTrainingBuilder.build(
            plan: prescription, runs: [], crossTraining: [swim], lifts: [], now: start, calendar: calendar
        )
        let day = try #require(partial.days.first)
        #expect(day.swimCompleted)
        #expect(!day.isFullyComplete)
        #expect(partial.completedSwims == 1)
        #expect(partial.completedRides == 0)
        #expect(partial.completedMiles == 0)
        #expect(TodayWidgetPublisher.recap(lift: nil, day: day, catalog: ExerciseCatalog()) == nil)
        let snapshot = TodayWidgetPublisher.makeSnapshot(
            weightLogged: true, day: day, week: partial, now: start, calendar: calendar
        )
        #expect(snapshot.phase == .remaining)
        #expect(snapshot.headline == "Bike remaining")
        let live = TodayLiveActivityStateBuilder.make(
            snapshot: snapshot, day: day, week: partial, workout: nil, now: start
        )
        #expect(live.tasks.map(\.isComplete) == [true, false])

        let ride = workout(.bike, minutes: 43, offset: 3_600)
        let done = WeeklyTrainingBuilder.build(
            plan: prescription, runs: [], crossTraining: [swim, ride], lifts: [], now: start, calendar: calendar
        )
        #expect(done.days.first?.isFullyComplete == true)
        #expect(done.days.first?.bike?.meters == nil)
        #expect(done.completedRides == 1)
        #expect(done.completedMiles == 0)
    }

    @Test func optionalWorkDoesNotLeaveARequiredSessionOpen() {
        let week = WeeklyTrainingBuilder.build(
            plan: plan("swim + optional bike ride", ["Swim 35 minutes.", "Optional ride 30 minutes."]),
            runs: [], crossTraining: [workout(.swim, minutes: 34)], lifts: [], now: start, calendar: calendar
        )
        #expect(week.days.first?.isFullyComplete == true)
        #expect(week.days.first?.bikeCompleted == false)
        #expect(week.completedRides == 0)
        let status = TodayWidgetPublisher.makeSnapshot(
            weightLogged: true, day: week.days.first, week: week, now: start, calendar: calendar
        )
        #expect(status.phase == .done)
    }

    @Test func aTimedBrickWaitsForTheRunWithoutInventingMileage() {
        let week = WeeklyTrainingBuilder.build(
            plan: plan("run + bike ride", [
                "Ride 45 minutes in Zone 2.", "Transition run immediately after the ride for 10 minutes."
            ]),
            runs: [], crossTraining: [workout(.bike, minutes: 45)], lifts: [], now: start, calendar: calendar
        )
        #expect(week.days.first?.plannedRunMinutes == 10)
        #expect(week.days.first?.plannedRunMiles == nil)
        #expect(week.days.first?.isFullyComplete == false)
        #expect(week.completedMiles == 0)
    }

    @Test func overlappingCopiesPreferDistanceAndPreserveASeparateRide() {
        let timed = workout(.bike, minutes: 42)
        let measured = workout(.bike, minutes: 40, offset: 30, meters: 14_000)
        let evening = workout(.bike, minutes: 30, offset: 18_000)
        let distinct = TrainingWorkouts(crossTraining: [timed, measured, evening]).deduplicated()
        #expect(distinct.crossTraining == [measured, evening])
    }

    @Test func coachFillsGapsBySportWithoutDuplicatingWatchRecordings() throws {
        let payload = Data("""
        {
          "trainingPlan": {
            "weekStart":"2026-12-14", "weekEnd":"2026-12-20", "prescribedMiles":24,
            "days":[{"date":"2026-12-17", "dayLabel":"Thu", "isKeyDay":false,
                     "text":"swim + bike ride", "details":["Swim 40 minutes.", "Ride 45 minutes in Zone 2."]}]
          },
          "health":{"recentActivities":[
            {"date":"2026-12-17","sport":"Swim","distanceMi":0.9,"movingMins":39},
            {"date":"2026-12-17","sport":"Ride","distanceMi":12,"movingMins":45}
          ]}
        }
        """.utf8)
        let dashboard = try JSONDecoder().decode(DashboardEnvelope.self, from: payload)
        let swim = workout(.swim, minutes: 40, meters: 1_500)
        let week = WeeklyTrainingBuilder.build(
            plan: dashboard.trainingPlan, runs: [], crossTraining: [swim], lifts: [], now: start, calendar: calendar
        )
        let day = try #require(week.days.first)
        #expect(day.swim == swim)
        #expect(day.bike?.duration == 2_700)
        #expect(day.isFullyComplete)
        #expect(week.completedMiles == 0)
    }
}
