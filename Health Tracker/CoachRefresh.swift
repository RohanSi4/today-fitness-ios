import BackgroundTasks
import UIKit

@MainActor
enum CoachRefresh {
    private static let identifier = "rohansingh.Health-Tracker.coach-refresh"

    static let isEnabled: Bool = {
#if targetEnvironment(simulator)
        return false
#else
        let process = ProcessInfo.processInfo
        return !process.arguments.contains("-useMockData")
            && !process.arguments.contains("-reviewCompletedRun")
            && process.environment["XCTestConfigurationFilePath"] == nil
            && process.environment["XCTestBundlePath"] == nil
#endif
    }()

    static func register() {
        guard isEnabled else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            let refresh = Task { @MainActor in
                schedule()
                async let plan: Void = TrainingPlanService.shared.refresh()
                async let workouts: Void = RunningWorkoutService.shared.refresh()
                await perform(store: .shared, service: .shared)
                _ = await (plan, workouts)
                if !Task.isCancelled { TodayWidgetRefresh.shared.run() }
                let service = CoachSyncService.shared
                task.setTaskCompleted(success: !Task.isCancelled && !service.needsRefresh)
            }
            task.expirationHandler = { refresh.cancel() }
        }
    }

    static func schedule() {
        guard isEnabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        let delay: TimeInterval = CoachSyncService.shared.hasPendingChanges ? 15 * 60 : 6 * 3600
        request.earliestBeginDate = Date().addingTimeInterval(delay)
        // iOS can decline when Background App Refresh is disabled. Foreground
        // retry uses the same durable pending flag and does not need a permit.
        try? BGTaskScheduler.shared.submit(request)
    }

    static func perform(store: TodayStore, service: CoachSyncService, force: Bool = false) async {
        guard isEnabled, store.permitsExternalCoachSync else { return }
        store.reloadIfUnreadable()
        service.restorePairingIfNeeded()
        await RecoveryService.shared.refresh()
        guard !Task.isCancelled, service.isConnected, store.hasReliableData else { return }

        // Read already-authorized scale samples without requesting access in
        // the background. A failed read leaves the last saved weights intact.
        let health = HealthKitManager.shared
        let now = Date()
        if health.isHealthDataAvailable,
           let start = Calendar.current.date(byAdding: .day, value: -14, to: now),
           let entries = try? await health.fetchBodyWeights(start: start, end: now),
           !Task.isCancelled {
            store.mergeHealthWeights(entries)
        }
        guard !Task.isCancelled, force || service.needsRefresh else { return }
        await store.syncWithCoach()
    }
}

/// Let an upload started while logging a weight or finishing a lift complete
/// if the user immediately locks the phone. The pending flag survives expiry.
@MainActor
final class CoachUploadTime {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        guard CoachRefresh.isEnabled else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Coach upload") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// How long to wait before retrying a failed upload while the app is running.
/// Doubles from `base` up to `ceiling`, then stops: past that point the
/// background refresh task and the next foreground pass own the retry.
struct CoachRetryPolicy: Equatable, Sendable {
    var base: TimeInterval = 30
    var ceiling: TimeInterval = 30 * 60
    var maximumAttempts = 6

    func delay(afterFailures failures: Int) -> TimeInterval? {
        guard failures > 0, failures <= maximumAttempts else { return nil }
        let exponent = Double(min(failures - 1, 20))
        return min(ceiling, base * pow(2, exponent))
    }
}

/// How current the coach's copy is, judged only by the last upload the server
/// confirmed. Never inferred from local data, so "current" means received.
enum CoachSyncFreshness: Equatable {
    case never
    case current(Date)
    /// Past the coach's 36-hour staleness threshold.
    case stale(Date)

    static let staleAfter: TimeInterval = 36 * 3600

    init(lastSyncedAt: Date?, now: Date = .now) {
        guard let lastSyncedAt else {
            self = .never
            return
        }
        self = now.timeIntervalSince(lastSyncedAt) >= Self.staleAfter ? .stale(lastSyncedAt) : .current(lastSyncedAt)
    }

    /// Plain label for lists: "Last upload 2 hours ago", "No upload yet".
    func label(now: Date = .now) -> String {
        switch self {
        case .never: return "No upload yet"
        case .current(let date), .stale(let date):
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            formatter.dateTimeStyle = .named
            return "Last upload \(formatter.localizedString(for: min(date, now), relativeTo: now))"
        }
    }

    var isStale: Bool {
        if case .stale = self { return true }
        return false
    }
}
