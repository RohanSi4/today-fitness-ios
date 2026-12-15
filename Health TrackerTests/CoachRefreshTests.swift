import Foundation
import Security
import Testing
@testable import Health_Tracker

@MainActor
struct CoachRefreshTests {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func retryDelaysDoubleUpToTheCeilingThenStop() {
        let policy = CoachRetryPolicy(base: 30, ceiling: 600, maximumAttempts: 6)
        #expect(policy.delay(afterFailures: 0) == nil)
        #expect(policy.delay(afterFailures: 1) == 30)
        #expect(policy.delay(afterFailures: 2) == 60)
        #expect(policy.delay(afterFailures: 3) == 120)
        #expect(policy.delay(afterFailures: 5) == 480)
        #expect(policy.delay(afterFailures: 6) == 600)
        // Past the last attempt the background task and next foreground own it.
        #expect(policy.delay(afterFailures: 7) == nil)
    }

    @Test func aPendingChangeAlwaysNeedsAnUpload() {
        #expect(CoachSyncService.needsRefresh(pending: true, lastSyncedAt: now, now: now))
    }

    @Test func aQuietDayStillReconfirmsBeforeTheCoachCallsItStale() {
        let recent = now.addingTimeInterval(-3_600)
        let yesterday = now.addingTimeInterval(-CoachSyncService.reconfirmInterval)
        #expect(!CoachSyncService.needsRefresh(pending: false, lastSyncedAt: recent, now: now))
        #expect(CoachSyncService.needsRefresh(pending: false, lastSyncedAt: yesterday, now: now))
        #expect(CoachSyncService.needsRefresh(pending: false, lastSyncedAt: nil, now: now))
        // Reconfirming daily keeps the coach well inside its 36-hour threshold.
        #expect(CoachSyncService.reconfirmInterval < CoachSyncFreshness.staleAfter)
    }

    @Test func freshnessIsJudgedOnlyByTheLastConfirmedUpload() {
        #expect(CoachSyncFreshness(lastSyncedAt: nil, now: now) == .never)
        #expect(CoachSyncFreshness(lastSyncedAt: nil, now: now).label(now: now) == "No upload yet")

        let recent = now.addingTimeInterval(-2 * 3_600)
        #expect(CoachSyncFreshness(lastSyncedAt: recent, now: now) == .current(recent))

        let old = now.addingTimeInterval(-CoachSyncFreshness.staleAfter)
        let stale = CoachSyncFreshness(lastSyncedAt: old, now: now)
        #expect(stale.isStale)
        #expect(stale.label(now: now).hasPrefix("Last upload"))
    }

    @Test func aFutureUploadTimeIsNeverShownAsInTheFuture() {
        let future = now.addingTimeInterval(3_600)
        let label = CoachSyncFreshness(lastSyncedAt: future, now: now).label(now: now)
        #expect(!label.contains("in "))
    }

    @Test func aMissingEntitlementIsItsOwnKeychainMessage() {
        let missing = CoachSyncError.secretStoreUnavailable(errSecMissingEntitlement).errorDescription ?? ""
        let locked = CoachSyncError.secretStoreUnavailable(errSecInteractionNotAllowed).errorDescription ?? ""
        let invalid = CoachSyncError.invalidPairingCode.errorDescription ?? ""
        #expect(missing.contains("-34018"))
        #expect(missing.contains("entitlement"))
        #expect(missing != locked)
        #expect(missing != invalid)
        #expect(!missing.localizedCaseInsensitiveContains("not valid"))
    }

    @Test func coachDatesRejectImpossibleDays() {
        #expect(CoachDate.parse("2026-12-14") != nil)
        #expect(CoachDate.parse("2026-02-30") == nil)
        #expect(CoachDate.parse("2026-1-04") == nil)
        #expect(CoachDate.parse("not-a-day") == nil)
    }

    @Test func aMalformedActivityDoesNotTakeThePlanOffline() throws {
        let json = """
        {
          "generatedAt": "2026-12-14T12:00:00Z",
          "trainingPlan": {
            "weekStart": "2026-12-14", "weekEnd": "2026-12-20", "prescribedMiles": 24,
            "days": [{"date": "2026-12-14", "dayLabel": "Mon", "text": "Swim", "isKeyDay": false, "details": ["Swim 35 minutes."]}]
          },
          "load": {"date": "2026-12-13", "tss7d": "bad"},
          "health": {"recentActivities": [
            {"date": "2026-12-13", "sport": "Run", "distanceMi": 8.3, "movingMins": 70},
            {"date": "2026-13-40", "sport": "Run", "distanceMi": 3, "movingMins": 20},
            {"sport": "Ride"}
          ]}
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(DashboardEnvelope.self, from: Data(json.utf8))
        #expect(envelope.trainingPlan?.days.count == 1)
        #expect(envelope.load == nil)
        #expect(envelope.activities.count == 1)
        #expect(envelope.trainingPlan?.activities.count == 1)
    }
}
