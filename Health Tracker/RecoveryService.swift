import HealthKit
import SwiftUI

struct RecoveryDay: Codable, Equatable {
    let date: String
    let hrv: Double?
    let rhr: Double?
    let sleepH: Double?

    static func week(
        ending now: Date, calendar: Calendar, sleep: [SleepSession],
        hrv: [Date: Double], resting: [Date: Double]
    ) -> [RecoveryDay] {
        let today = calendar.startOfDay(for: now)
        return (-6...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let mainSleep = sleep.filter {
                $0.end <= now && calendar.isDate($0.end, inSameDayAs: date)
                    && (3 * 3600...24 * 3600).contains($0.asleepDuration)
            }.map(\.asleepDuration).max()
            let sdnn = hrv[date].flatMap { $0 > 0 && $0 <= 500 ? $0 : nil }
            let pulse = resting[date].flatMap { $0 > 0 && $0 <= 250 ? $0 : nil }
            guard mainSleep != nil || sdnn != nil || pulse != nil else { return nil }
            return RecoveryDay(
                date: TodayWidgetSnapshot.dayKey(for: date, calendar: calendar),
                hrv: sdnn, rhr: pulse, sleepH: mainSleep.map { $0 / 3600 }
            )
        }
    }
}

@MainActor
final class RecoveryService: ObservableObject {
    static let shared = RecoveryService()
    private static let sharingKey = "coachSync.shareRecovery"
    @Published private(set) var sharesRecovery = UserDefaults.standard.bool(forKey: sharingKey)
    @Published private(set) var days: [RecoveryDay] = []
    @Published private(set) var needsAccess = false
    @Published private(set) var error: String?
    private let health = HKHealthStore()
    private let variability = HKQuantityType(.heartRateVariabilitySDNN)
    private let restingRate = HKQuantityType(.restingHeartRate)
    private var types: Set<HKObjectType> { [variability, restingRate, HKCategoryType(.sleepAnalysis)] }
    private var generation = 0

    var daysForCoach: [RecoveryDay]? {
        sharesRecovery && !days.isEmpty ? days : nil
    }

    func stopSharing() {
        sharesRecovery = false
        UserDefaults.standard.removeObject(forKey: Self.sharingKey)
    }

    func setSharing(_ enabled: Bool) async {
        if enabled && needsAccess { await requestAccess() }
        guard !enabled || !needsAccess else { return }
        sharesRecovery = enabled
        UserDefaults.standard.set(enabled, forKey: Self.sharingKey)
        CoachSyncService.shared.markPending()
        await CoachRefresh.perform(store: .shared, service: .shared)
    }

    func requestAccess() async {
        guard CoachRefresh.isEnabled, HealthKitManager.shared.isHealthDataAvailable else { return }
        do {
            try await health.requestAuthorization(toShare: [], read: types)
            await refresh()
        } catch {
            self.error = "Couldn’t request recovery access. Try again when the phone is unlocked."
        }
    }

    func refresh() async {
        guard CoachRefresh.isEnabled, HealthKitManager.shared.isHealthDataAvailable else { return }
        generation += 1
        let token = generation
        let calendar = Calendar.current
        let now = Date()
        guard let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)),
              let sleepStart = calendar.date(byAdding: .day, value: -1, to: start) else { return }
        do {
            let status = try await health.statusForAuthorizationRequest(toShare: [], read: types)
            guard token == generation else { return }
            needsAccess = status == .shouldRequest
            // Read existing grants even when one of the three types is new.
            // Only a deliberate tap can open a new Health permission sheet.
            async let sleep = HealthKitManager.shared.fetchSleepSessions(start: sleepStart, end: now)
            async let hrv = averages(variability, unit: .secondUnit(with: .milli), start: start, end: now)
            async let rhr = averages(restingRate, unit: .count().unitDivided(by: .minute()), start: start, end: now)
            let readings = try await RecoveryDay.week(
                ending: now, calendar: calendar, sleep: sleep, hrv: hrv, resting: rhr
            )
            guard !Task.isCancelled, token == generation else { return }
            error = nil
            if days != readings {
                days = readings
                if sharesRecovery { CoachSyncService.shared.markPending() }
            }
        } catch {
            guard !Task.isCancelled, token == generation else { return }
            self.error = "Couldn’t refresh Apple Health. Pull down to retry."
        }
    }

    private func averages(_ type: HKQuantityType, unit: HKUnit, start: Date, end: Date) async throws -> [Date: Double] {
        let samples = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let query = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: type, predicate: samples), options: .discreteAverage,
            anchorDate: start, intervalComponents: DateComponents(day: 1)
        )
        let collection = try await query.result(for: health)
        var values: [Date: Double] = [:]
        collection.enumerateStatistics(from: start, to: end) { point, _ in
            values[point.startDate] = point.averageQuantity()?.doubleValue(for: unit)
        }
        return values
    }
}

struct RecoverySharingSection: View {
    @ObservedObject private var recovery = RecoveryService.shared
    @State private var updating = false

    var body: some View {
        Section {
            Toggle("Share recovery with coach", isOn: Binding(
                get: { recovery.sharesRecovery },
                set: { enabled in
                    updating = true
                    Task {
                        await recovery.setSharing(enabled)
                        updating = false
                    }
                }
            ))
            .disabled(updating || !HealthKitManager.shared.isHealthDataAvailable)
            if recovery.sharesRecovery {
                if let recent = recovery.days.last, let date = CoachDate.parse(recent.date) {
                    LabeledContent("Latest reading", value: date.formatted(.dateTime.month().day()))
                } else {
                    Text("No recovery readings in the last seven days. Check Today’s access in Health.")
                        .foregroundStyle(.secondary)
                }
            }
            if let error = recovery.error { Text(error).foregroundStyle(.secondary) }
        } footer: {
            Text("Include seven days of sleep duration, resting heart rate and HRV in the encrypted upload. The coach uses them to fill gaps in HealthFit.")
        }
    }
}
