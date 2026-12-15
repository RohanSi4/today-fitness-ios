//
//  Health_TrackerApp.swift
//  Health Tracker
//
//  Created by Rohan Singh on 6/17/25.
//

import SwiftUI
import AppIntents

@main
struct Health_TrackerApp: App {
    @StateObject private var appState: AppState

    init() {
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
        CoachRefresh.register()
        NotificationManager.shared.appState = state
        NotificationManager.shared.register()
        TodayShortcuts.updateAppShortcutParameters()
        HealthKitManager.shared.startSleepWakeMonitoring { wakeTime in
            NotificationManager.shared.scheduleWeightReminderAfterWake(wakeTime)
        }
        // Retries a publish the wake could not satisfy. A run landing on a locked
        // phone brings the store up empty, the publish correctly refuses, and
        // without this the Lock Screen keeps insisting the run is still owed.
        TodayWidgetRefresh.shared.start(refreshBeforeRetry: {
            await RunningWorkoutService.shared.refresh()
        }) {
            let store = TodayStore.shared
            // The background wake arrives with the archive locked. This is the
            // one call that can turn that around, and it is a no-op once the
            // store already read cleanly.
            store.reloadIfUnreadable()
            guard !RunningWorkoutService.shared.lastReadFailed else { return false }
            return TodayWidgetPublisher.publish(
                store: store,
                plan: TrainingPlanService.shared.plan,
                runs: RunningWorkoutService.shared.workouts,
                crossTraining: RunningWorkoutService.shared.crossTraining,
                // Rebuilt rather than omitted: a watch run syncing mid-lift
                // publishes from here, and passing nil would blank the rest
                // timer off the Lock Screen in the middle of the session.
                workout: TodayWidgetWorkoutBuilder.make(
                    from: store.activeWorkout,
                    catalog: ExerciseCatalog.shared
                ),
                catalog: ExerciseCatalog.shared
            )
        }
        Self.observeWorkouts()
    }

    /// Register on cold background launches and once more when the foreground
    /// Health prompt resolves. Only RunningWorkoutService.start asks for access.
    static func observeWorkouts() {
        HealthKitManager.shared.startWorkoutMonitoring {
            await RunningWorkoutService.shared.refresh()
            await TodayWidgetRefresh.shared.run()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
        }
    }
}
