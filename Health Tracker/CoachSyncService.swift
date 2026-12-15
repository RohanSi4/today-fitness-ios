import Combine
import CryptoKit
import Foundation
import Security

enum CoachSyncState: Equatable {
    case notConnected
    case ready
    case syncing
    case synced(Date)
    case failed(String)

    var title: String {
        switch self {
        case .notConnected: "Not connected"
        case .ready: "Ready to sync"
        case .syncing: "Syncing"
        case .synced: "Upload confirmed"
        case .failed: "Needs attention"
        }
    }

    var symbol: String {
        switch self {
        case .notConnected: "link.badge.plus"
        case .ready: "arrow.triangle.2.circlepath"
        case .syncing: "arrow.triangle.2.circlepath"
        case .synced: "checkmark.icloud.fill"
        case .failed: "exclamationmark.icloud.fill"
        }
    }
}

struct CoachSyncPairing: Codable, Equatable {
    let schemaVersion: Int
    let endpoint: String
    let writeToken: String
    let encryptionKey: String
    let keyId: String
}

@MainActor
protocol CoachSyncing: AnyObject {
    func scheduleSync(snapshot: StoredTodayData, catalog: ExerciseCatalog)
    func sync(snapshot: StoredTodayData, catalog: ExerciseCatalog) async
}

private struct PrivateFitnessSnapshot: Encodable {
    let schemaVersion = 2
    let generatedAt: String
    let data: StoredTodayData
    let recovery: [RecoveryDay]?
    let exerciseDefinitions: [ExerciseDefinition]
    let exerciseProgramming: [PrivateExerciseProgramming]
}

/// Export the rules that were active with the snapshot so progression reports do
/// not have to duplicate app logic or reinterpret old workouts after rules change.
private struct PrivateExerciseProgramming: Encodable {
    let exerciseID: String
    let repRange: PrivateIntegerRange
    let targetRIR: PrivateIntegerRange
    let restSeconds: PrivateIntegerRange
}

private struct PrivateIntegerRange: Encodable {
    let lower: Int
    let upper: Int
}

private struct PublicStrengthSession: Encodable {
    let id: String
    let date: String
    let kind: String
    let durationMinutes: Int
    let workingSets: Int
    let muscleGroups: [String]
    let updatedAt: String
}

private struct EncryptedPayload: Encodable {
    let algorithm = "AES-256-GCM"
    let keyId: String
    let nonce: String
    let ciphertext: String
    let tag: String
}

private struct FitnessSyncBatch: Encodable {
    let schemaVersion = 2
    let batchId: String
    let deviceId: String
    let createdAt: String
    let encryption: EncryptedPayload
    let publicStrength: [PublicStrengthSession]
}

private struct FitnessSyncResponse: Decodable {
    let ok: Bool
    /// False when the server already holds this batch (a retry after a dropped
    /// response) or a newer one. Optional so an older server build still decodes.
    let accepted: Bool?
    let batchId: String
}

@MainActor
final class CoachSyncService: ObservableObject, CoachSyncing {
    static let shared = CoachSyncService()

    @Published private(set) var state: CoachSyncState
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var hasPendingChanges: Bool

    private let session: URLSession
    private let defaults: UserDefaults
    private let keychain: CoachSyncSecretStore
    private let retryDelays: [Duration]
    private var pairing: CoachSyncPairing?
    private var debounceTask: Task<Void, Never>?

    /// Bumped every time local data changes. A finished upload may only clear the
    /// pending flag for the generation it actually carried.
    private var dataGeneration = 0
    private var activeUpload: UUID?
    private var queued: (snapshot: StoredTodayData, catalog: ExerciseCatalog)?
    private var retryTask: Task<Void, Never>?
    /// True while the retry task itself is calling `sync`, so it does not cancel itself.
    private var isRunningRetry = false
    /// Failed uploads in a row since the last confirmed one. Drives the backoff.
    private(set) var consecutiveFailures = 0
    private let retryPolicy: CoachRetryPolicy

    private static let pairingAccount = "coach-sync-pairing-v1"
    private static let lastSyncedKey = "coachSync.lastSyncedAt"
    private static let pendingKey = "coachSync.hasPendingChanges"
    private static let syncContractVersionKey = "coachSync.privateSnapshotSchema"
    private static let deviceKey = "coachSync.deviceId"
    private static let retiredSharesWeightKey = "coachSync.sharesWeightTrend"
    private static let maximumCoalescedPasses = 3
    private static let syncContractVersion = 4

    init(
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        keychain: CoachSyncSecretStore = CoachSyncKeychain(),
        retryDelays: [Duration] = [.seconds(2), .seconds(8)],
        retryPolicy: CoachRetryPolicy = CoachRetryPolicy()
    ) {
        self.retryPolicy = retryPolicy
        self.session = session
        self.defaults = defaults
        self.keychain = keychain
        self.retryDelays = retryDelays
        defaults.removeObject(forKey: Self.retiredSharesWeightKey)
        lastSyncedAt = defaults.object(forKey: Self.lastSyncedKey) as? Date
        hasPendingChanges = defaults.bool(forKey: Self.pendingKey)
        state = .notConnected
        restorePairingIfNeeded()
    }

    var isConnected: Bool { pairing != nil }

    /// A HealthKit wake can arrive before Keychain becomes readable after reboot.
    func restorePairingIfNeeded() {
        guard pairing == nil, let secret = keychain.load(Self.pairingAccount),
              let saved = try? JSONDecoder().decode(CoachSyncPairing.self, from: secret) else { return }
        pairing = saved
        if let lastSyncedAt, !hasPendingChanges,
           defaults.integer(forKey: Self.syncContractVersionKey) >= Self.syncContractVersion {
            state = .synced(lastSyncedAt)
        } else {
            markPending()
        }
    }

    // The coach marks its input stale after 36 hours. Reconfirm a readable
    // archive once a day even when no lift or weight has changed.
    var needsRefresh: Bool {
        isConnected && activeUpload == nil &&
            Self.needsRefresh(pending: hasPendingChanges, lastSyncedAt: lastSyncedAt)
    }

    static let reconfirmInterval: TimeInterval = 24 * 3600

    static func needsRefresh(pending: Bool, lastSyncedAt: Date?, now: Date = .now) -> Bool {
        pending || now.timeIntervalSince(lastSyncedAt ?? .distantPast) >= reconfirmInterval
    }

    func markPending() {
        guard pairing != nil else { return }
        dataGeneration &+= 1
        hasPendingChanges = true
        defaults.set(true, forKey: Self.pendingKey)
        if activeUpload != nil { return }
        state = .ready
    }

    func connect(pairingCode: String) throws {
        let trimmed = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 4_096,
              let data = Self.decodeBase64URL(trimmed),
              let value = try? JSONDecoder().decode(CoachSyncPairing.self, from: data),
              value.schemaVersion == 1,
              let url = URL(string: value.endpoint),
              Self.isAllowedEndpoint(url),
              value.writeToken.count >= 32,
              Data(base64Encoded: value.encryptionKey)?.count == 32,
              value.keyId.wholeMatch(of: /^[A-Za-z0-9:_-]{8,120}$/) != nil else {
            throw CoachSyncError.invalidPairingCode
        }
        let encoded = try JSONEncoder().encode(value)
        try keychain.save(encoded, account: Self.pairingAccount)
        invalidateUpload()
        lastSyncedAt = nil
        defaults.removeObject(forKey: Self.lastSyncedKey)
        pairing = value
        markPending()
    }

    private func invalidateUpload() {
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        consecutiveFailures = 0
        queued = nil
        activeUpload = nil
    }

    func disconnect() {
        invalidateUpload()
        keychain.delete(Self.pairingAccount)
        pairing = nil
        hasPendingChanges = false
        lastSyncedAt = nil
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.lastSyncedKey)
        defaults.removeObject(forKey: Self.syncContractVersionKey)
        defaults.removeObject(forKey: Self.retiredSharesWeightKey)
        state = .notConnected
    }

    func scheduleSync(snapshot: StoredTodayData, catalog: ExerciseCatalog) {
        markPending()
        guard pairing != nil else { return }
        retryTask?.cancel()
        retryTask = nil
        if activeUpload != nil {
            queued = (snapshot, catalog)
            return
        }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            // Past the debounce window. Drop the handle so a later schedule cannot
            // cancel an upload that is already on the wire: that used to abort the
            // request and surface it as "Needs attention".
            self.debounceTask = nil
            await self.sync(snapshot: snapshot, catalog: catalog)
        }
    }

    func sync(snapshot: StoredTodayData, catalog: ExerciseCatalog) async {
        guard pairing != nil else {
            state = .notConnected
            return
        }

        // Manual and foreground refreshes supersede a scheduled, older snapshot
        // and any retry still waiting on its backoff.
        debounceTask?.cancel()
        debounceTask = nil
        if !isRunningRetry {
            retryTask?.cancel()
        }
        retryTask = nil
        // A sync arriving while one is in flight used to be dropped on the floor
        // while the in-flight one went on to clear `hasPendingChanges`. The newer
        // lift or weight was then never sent, and the app still said "Up to date"
        // until some unrelated change happened to trigger another sync. Queue it.
        guard activeUpload == nil else {
            queued = (snapshot, catalog)
            markPending()
            return
        }

        let upload = UUID()
        activeUpload = upload
        let backgroundTime = CoachUploadTime()
        defer {
            backgroundTime.end()
            if activeUpload == upload { activeUpload = nil }
        }
        // Cancellation or iOS suspension can occur before a receipt arrives.
        markPending()
        state = .syncing

        var work: (snapshot: StoredTodayData, catalog: ExerciseCatalog)? = (snapshot, catalog)
        var passes = 0
        while let job = work, passes < Self.maximumCoalescedPasses {
            passes += 1
            queued = nil
            let generation = dataGeneration

            let outcome = await attemptUpload(snapshot: job.snapshot, catalog: job.catalog, upload: upload)
            guard activeUpload == upload else { return }
            switch outcome {
            case .cancelled:
                state = pairing == nil ? .notConnected : .ready
                return
            case .failed(let message, let retryable):
                hasPendingChanges = true
                defaults.set(true, forKey: Self.pendingKey)
                state = .failed(message)
                consecutiveFailures += 1
                if retryable { scheduleRetry(snapshot: job.snapshot, catalog: job.catalog) }
                return
            case .succeeded:
                if let next = queued {
                    work = next
                    continue
                }
                guard dataGeneration == generation else {
                    // Something changed mid-upload without handing us a snapshot
                    // (a sharing toggle, say). Stay pending so the next foreground
                    // pass sends it rather than claiming to be up to date.
                    state = .ready
                    return
                }
                let now = Date()
                consecutiveFailures = 0
                lastSyncedAt = now
                hasPendingChanges = false
                defaults.set(now, forKey: Self.lastSyncedKey)
                defaults.set(false, forKey: Self.pendingKey)
                defaults.set(Self.syncContractVersion, forKey: Self.syncContractVersionKey)
                state = .synced(now)
                return
            }
        }

        // Out of coalescing passes with data still newer than the server.
        state = .ready
    }

    /// While the app stays alive, retry a transient failure on a widening delay
    /// instead of waiting for the next launch. New data cancels this and goes
    /// through `scheduleSync` with the newer snapshot.
    private func scheduleRetry(snapshot: StoredTodayData, catalog: ExerciseCatalog) {
        guard let delay = retryPolicy.delay(afterFailures: consecutiveFailures) else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.pairing != nil, self.hasPendingChanges else { return }
            self.isRunningRetry = true
            defer { self.isRunningRetry = false }
            await self.sync(snapshot: snapshot, catalog: catalog)
        }
    }

    /// Whether a retry is waiting on its backoff delay.
    var hasScheduledRetry: Bool { retryTask != nil }

    private enum UploadOutcome {
        case succeeded
        case cancelled
        case failed(String, retryable: Bool = false)
    }

    private func attemptUpload(
        snapshot: StoredTodayData,
        catalog: ExerciseCatalog,
        upload: UUID
    ) async -> UploadOutcome {
        guard let pairing else { return .cancelled }
        if let invalid = snapshot.weights.first(where: { !TodayStore.weightRange.contains($0.pounds) }) {
            let day = invalid.date.formatted(date: .abbreviated, time: .omitted)
            return .failed("Check the weight logged on \(day). The coach accepts 50–500 lb.")
        }

        let batch: FitnessSyncBatch
        do {
            batch = try makeBatch(snapshot: snapshot, catalog: catalog, pairing: pairing)
        } catch CoachSyncError.snapshotTooLarge {
            // This one never fixes itself: the archive only grows. Saying "will
            // retry when online" would hide a permanently stalled coach copy.
            return .failed("Your private history has outgrown a single sync. Everything is safe on this phone, but the coach copy is paused until the limit is raised.")
        } catch {
            return .failed("Today could not prepare this update. Reconnect in Coach Sync to refresh the connection code.")
        }

        guard let endpoint = URL(string: pairing.endpoint), Self.isAllowedEndpoint(endpoint) else {
            return .failed("The saved coach address is no longer allowed. Reconnect with a fresh code.")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(pairing.writeToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let body = try Self.encoder.encode(batch)
            guard body.count <= 1_300_000 else { return .failed(Self.message(forStatus: 413)) }
            request.httpBody = body
        } catch {
            return .failed("Today could not prepare this update.")
        }

        // The same batch id is reused across attempts so a retry after a dropped
        // response is a repeat, not a second entry.
        for attempt in 0...retryDelays.count {
            guard activeUpload == upload, !Task.isCancelled else { return .cancelled }
            do {
                let (data, response) = try await session.data(for: request, delegate: NoCoachRedirects())
                guard let http = response as? HTTPURLResponse else {
                    return .failed(Self.offlineMessage, retryable: true)
                }
                if Self.isRetryableStatus(http.statusCode) {
                    guard attempt < retryDelays.count else {
                        return .failed("The coach server is not answering right now. Saved on this phone and it will retry.", retryable: true)
                    }
                    guard await backOff(retryDelays[attempt]) else { return .cancelled }
                    continue
                }
                guard http.statusCode == 200 else {
                    return .failed(Self.message(forStatus: http.statusCode))
                }
                guard let receipt = try? JSONDecoder().decode(FitnessSyncResponse.self, from: data),
                      receipt.ok,
                      receipt.batchId == batch.batchId else {
                    return .failed("The coach server did not confirm this update, so it stayed on this phone.")
                }
                // A retry of a batch the server already committed comes back
                // not-accepted. That is the idempotent repeat working, not a loss.
                guard receipt.accepted != false || attempt > 0 else {
                    return .failed("The coach already has a newer upload. Check that this iPhone's clock is set automatically.", retryable: true)
                }
                return .succeeded
            } catch is CancellationError {
                return .cancelled
            } catch let error as URLError where error.code == .cancelled {
                return .cancelled
            } catch let error as URLError where Self.isTransient(error) {
                guard attempt < retryDelays.count else { return .failed(Self.offlineMessage, retryable: true) }
                guard await backOff(retryDelays[attempt]) else { return .cancelled }
            } catch {
                return .failed(Self.offlineMessage, retryable: true)
            }
        }
        return .failed(Self.offlineMessage, retryable: true)
    }

    /// Returns false when the wait was cancelled.
    private func backOff(_ duration: Duration) async -> Bool {
        guard duration > .zero else { return !Task.isCancelled }
        do {
            try await Task.sleep(for: duration)
            return true
        } catch {
            return false
        }
    }

    private static let offlineMessage = "Saved on this phone. Sync will retry when the app is online."

    static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet,
             .networkConnectionLost,
             .timedOut,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    static func isRetryableStatus(_ status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    static func message(forStatus status: Int) -> String {
        switch status {
        case 401, 403:
            "The coach server rejected this phone's connection code. Reconnect in Coach Sync."
        case 413:
            "Your private history has outgrown a single sync. Everything is safe on this phone."
        case 400...499:
            "The coach server rejected this update (\(status)). It is still saved on this phone."
        default:
            "The coach server answered unexpectedly (\(status)). Saved on this phone and it will retry."
        }
    }

    private func makeBatch(
        snapshot: StoredTodayData,
        catalog: ExerciseCatalog,
        pairing: CoachSyncPairing
    ) throws -> FitnessSyncBatch {
        guard let rawKey = Data(base64Encoded: pairing.encryptionKey), rawKey.count == 32 else {
            throw CoachSyncError.invalidPairingCode
        }
        let usedExerciseIDs = Set(
            (snapshot.workouts + [snapshot.activeWorkout].compactMap { $0 })
                .flatMap(\.exercises)
                .map(\.exerciseID)
        )
        let definitions = usedExerciseIDs.compactMap(catalog.exercise(id:))
        let programming = usedExerciseIDs.sorted().map { exerciseID in
            let prescription = HypertrophyProgramming.prescription(for: exerciseID)
            return PrivateExerciseProgramming(
                exerciseID: exerciseID,
                repRange: PrivateIntegerRange(
                    lower: prescription.reps.lower,
                    upper: prescription.reps.upper
                ),
                targetRIR: PrivateIntegerRange(
                    lower: prescription.targetRIR.lowerBound,
                    upper: prescription.targetRIR.upperBound
                ),
                restSeconds: PrivateIntegerRange(
                    lower: prescription.restSeconds.lowerBound,
                    upper: prescription.restSeconds.upperBound
                )
            )
        }
        // The server orders batches strictly by timestamp. Two distinct
        // updates in one second must not share the same creation time.
        let now = Self.isoFormatter.string(from: Date())
        let privateData = try Self.encoder.encode(
            PrivateFitnessSnapshot(
                generatedAt: now,
                data: snapshot,
                recovery: CoachRefresh.isEnabled ? RecoveryService.shared.daysForCoach : nil,
                exerciseDefinitions: definitions,
                exerciseProgramming: programming
            )
        )
        guard privateData.count <= 900_000 else { throw CoachSyncError.snapshotTooLarge }
        let batchID = "batch_\(UUID().uuidString.lowercased())"
        let deviceID = deviceID
        let authenticatedMetadata = Self.authenticatedMetadata(
            batchID: batchID,
            deviceID: deviceID,
            createdAt: now,
            keyID: pairing.keyId
        )
        let sealed = try AES.GCM.seal(
            privateData,
            using: SymmetricKey(data: rawKey),
            authenticating: authenticatedMetadata
        )
        let nonce = sealed.nonce.withUnsafeBytes { Data($0) }
        return FitnessSyncBatch(
            batchId: batchID,
            deviceId: deviceID,
            createdAt: now,
            encryption: EncryptedPayload(
                keyId: pairing.keyId,
                nonce: nonce.base64EncodedString(),
                ciphertext: sealed.ciphertext.base64EncodedString(),
                tag: sealed.tag.base64EncodedString()
            ),
            publicStrength: publicStrength(snapshot.workouts, catalog: catalog)
        )
    }

    private func publicStrength(
        _ workouts: [WorkoutSession],
        catalog: ExerciseCatalog
    ) -> [PublicStrengthSession] {
        workouts
            .filter { $0.endedAt != nil && $0.completedSetCount > 0 }
            .sorted { $0.startedAt > $1.startedAt }
            .prefix(400)
            .compactMap { workout -> PublicStrengthSession? in
                // Keep unusually long or large sessions in the encrypted log.
                // The server rejects the entire batch for an out-of-range public row.
                guard let endedAt = workout.endedAt else { return nil }
                let minutes = endedAt.timeIntervalSince(workout.startedAt) / 60
                guard (0..<601).contains(minutes), workout.completedSetCount <= 200 else { return nil }
                var scores: [MuscleGroup: Double] = [:]
                for logged in workout.exercises {
                    guard let exercise = catalog.exercise(id: logged.exerciseID) else { continue }
                    let sets = Double(logged.sets.filter(\.isWorkingSet).count)
                    for contribution in exercise.muscles {
                        scores[contribution.muscle, default: 0] += sets * contribution.intensity
                    }
                }
                let muscles = scores
                    .sorted { $0.value > $1.value }
                    .prefix(8)
                    .map { $0.key.title.lowercased() }
                return PublicStrengthSession(
                    id: "workout_\(workout.id.uuidString.lowercased())",
                    date: Self.dayKey(for: workout.startedAt),
                    kind: workout.kind.rawValue,
                    durationMinutes: max(1, Int(minutes)),
                    workingSets: workout.completedSetCount,
                    muscleGroups: muscles,
                    updatedAt: Self.isoFormatter.string(from: endedAt)
                )
            }
    }

    private var deviceID: String {
        if let value = defaults.string(forKey: Self.deviceKey), !value.isEmpty { return value }
        let value = "device_\(UUID().uuidString.lowercased())"
        defaults.set(value, forKey: Self.deviceKey)
        return value
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        var base64 = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: base64)
    }

    static func isAllowedEndpoint(_ url: URL) -> Bool {
        url.scheme == "https"
            && url.host == "rohansingh04.com"
            && url.port == nil
            && url.user == nil
            && url.password == nil
            && url.path == "/api/fitness/private-sync"
            && url.query == nil
            && url.fragment == nil
    }

    /// Schema 2 binds the routing metadata to the ciphertext. Someone who steals
    /// only the website write token can no longer replay an old sealed snapshot by
    /// replacing its timestamp or device id with fresh values.
    static func authenticatedMetadata(
        batchID: String,
        deviceID: String,
        createdAt: String,
        keyID: String
    ) -> Data {
        Data("today-sync-v2\n\(batchID)\n\(createdAt)\n\(deviceID)\n\(keyID)\n".utf8)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// `TimeZone.current` read once into a static formatter freezes the zone for the
    /// life of the process, so after a flight every session and weight date shipped
    /// to the coach was still stamped in the home zone. Reading `Calendar.current`
    /// per call tracks the device, and matches how the widget builds its day key.
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }
}

private final class NoCoachRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum CoachSyncError: LocalizedError, Equatable {
    case invalidPairingCode
    /// The keychain refused to hold the pairing secret. This is deliberately NOT
    /// `invalidPairingCode`: it was, and a perfectly valid code then reported itself
    /// as invalid, which sent the diagnosis at the guard conditions for a week while
    /// the real cause was the environment. Carries the OSStatus so the next failure
    /// names itself (-34018 = errSecMissingEntitlement, what an unsigned build gets).
    case secretStoreUnavailable(OSStatus)
    case serverRejected
    case snapshotTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidPairingCode: "That connection code is not valid."
        case .secretStoreUnavailable(let status) where status == errSecMissingEntitlement:
            "This build can't use the Keychain (error \(status), missing entitlement). Install a signed build to connect."
        case .secretStoreUnavailable(let status):
            "The Keychain refused to store the connection (error \(status)). Unlock the phone and try again."
        case .serverRejected: "The coach sync server rejected the update."
        case .snapshotTooLarge: "The private fitness snapshot is too large to sync."
        }
    }
}

/// Where the pairing secret lives. A protocol so tests can supply a store that does
/// not depend on the process holding a keychain entitlement — see the note on
/// `CoachSyncError.secretStoreUnavailable`.
protocol CoachSyncSecretStore: AnyObject {
    func save(_ data: Data, account: String) throws
    func load(_ account: String) -> Data?
    func delete(_ account: String)
}

final class CoachSyncKeychain: CoachSyncSecretStore {
    private let service: String

    /// The service name is injectable purely so tests never touch, overwrite, or
    /// delete the real pairing secret.
    init(service: String = "com.rohansingh.today.coach-sync") {
        self.service = service
    }

    func save(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let values: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw CoachSyncError.secretStoreUnavailable(updateStatus)
        }
        let addQuery = query.merging(values) { _, new in new }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw CoachSyncError.secretStoreUnavailable(addStatus)
        }
    }

    func load(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
