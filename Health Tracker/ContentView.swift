import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = TodayStore.shared
    @StateObject private var planService = TrainingPlanService.shared
    @StateObject private var catalog = ExerciseCatalog.shared
    @StateObject private var coachSync = CoachSyncService.shared
    @StateObject private var runService = RunningWorkoutService.shared
    @State private var didStartWorkouts = false
    @ObservedObject private var intentRouter = TodayIntentRouter.shared
    /// The last workout payload actually handed to WidgetKit, so a redundant
    /// push can be recognised as redundant. See `publishWidgetSnapshot`.
    @State private var publishedWorkout: TodayWidgetWorkout?

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            NavigationStack {
                TodayView(
                    store: store,
                    planService: planService,
                    catalog: catalog,
                    runService: runService
                )
            }
            .tabItem { Label(AppTab.today.title, systemImage: AppTab.today.symbol) }
            .tag(AppTab.today)

            NavigationStack {
                HistoryView(store: store, catalog: catalog)
            }
            .tabItem { Label(AppTab.history.title, systemImage: AppTab.history.symbol) }
            .tag(AppTab.history)

            NavigationStack {
                InsightsView(
                    store: store,
                    catalog: catalog,
                    coachSync: coachSync,
                    planService: planService,
                    runService: runService,
                    recapDate: appState.recapDate
                )
            }
            .tabItem { Label(AppTab.insights.title, systemImage: AppTab.insights.symbol) }
            .tag(AppTab.insights)
        }
        .tint(TodayPalette.accent)
        .sheet(item: $appState.presentedSheet) { sheet in
            switch sheet {
            case .weight:
                WeightLogView(store: store)
            case .workout(let suggested):
                WorkoutStartFlow(
                    store: store,
                    catalog: catalog,
                    suggestedKind: suggested
                )
            case .finishedWorkout(let session):
                WorkoutSummaryView(session: session, store: store, catalog: catalog)
            case .stretch(let phase):
                StretchRoutineView(initialPhase: phase)
            }
        }
        .onChange(of: intentRouter.route) { _, route in
            handleIntentRoute(route)
        }
        .task { handleIntentRoute(intentRouter.route) }
        .onChange(of: store.weights) { _, _ in publishWidgetSnapshot() }
        .onChange(of: store.workouts) { _, _ in publishWidgetSnapshot() }
        .onChange(of: store.activeWorkout) { previous, updated in
            // Starting a lift is the moment the card earns its place, so that
            // transition adds it rather than waiting to be asked.
            syncLiveActivity(ensuring: previous == nil && updated != nil)
            publishWidgetSnapshot(onlyIfWorkoutChanged: true)
        }
        .onChange(of: planService.plan) { _, _ in publishWidgetSnapshot() }
        .onChange(of: runService.workouts) { _, _ in publishWidgetSnapshot() }
        .onChange(of: runService.crossTraining) { _, _ in publishWidgetSnapshot() }
        .onOpenURL { url in
            guard url.scheme == "today" else { return }
            switch url.host {
            case "weight": appState.openWeightLogger()
            case "workout": appState.openWorkout()
            case "stretch", "stretches", "warmup": appState.openStretches(.dynamic)
            case "cooldown": appState.openStretches(.cooldown)
            case "history": appState.selectedTab = .history
            case "week": appState.selectedTab = .insights
            default: appState.selectedTab = .today
            }
        }
        .onChange(of: scenePhase, initial: true) { previous, phase in
            if previous == .active && phase != .active { store.flushPendingPersistence() }
            if phase == .background {
                CoachRefresh.schedule()
                if coachSync.hasPendingChanges && coachSync.needsRefresh {
                    Task { await store.syncWithCoach() }
                }
            } else if phase == .active {
                store.reloadIfUnreadable()
                Task { await refreshForeground() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            guard scenePhase != .active, coachSync.hasPendingChanges else { return }
            Task { await CoachRefresh.perform(store: store, service: coachSync) }
        }
    }

    private func refreshForeground() async {
        async let coach: Void = CoachRefresh.perform(store: store, service: coachSync)
        async let plan: Void = planService.refresh()
        if !didStartWorkouts {
            didStartWorkouts = true
            await runService.start()
            Health_TrackerApp.observeWorkouts()
        } else {
            await runService.refresh()
        }
        publishWidgetSnapshot()
        syncLiveActivity(ensuring: true)
        _ = await (coach, plan)
    }

    private func handleIntentRoute(_ route: TodayIntentRoute?) {
        guard let route else { return }
        switch route {
        case .weight:
            appState.openWeightLogger()
        case .workout:
            appState.openWorkout()
        case .today:
            appState.selectedTab = .today
        }
        intentRouter.consume()
    }

    /// - Parameter onlyIfWorkoutChanged: set by the `activeWorkout` observer,
    ///   which fires on every keystroke in a weight field. Each of those would
    ///   otherwise spend a slice of the widget's reload budget redrawing an
    ///   identical Lock Screen, so that path pushes only when a field the widget
    ///   actually renders has moved - roughly once per checked set. Every other
    ///   caller is already rare and publishes unconditionally.
    private func publishWidgetSnapshot(onlyIfWorkoutChanged: Bool = false) {
        guard !runService.lastReadFailed else { return }
        let workout = TodayWidgetWorkoutBuilder.make(
            from: store.activeWorkout,
            catalog: catalog
        )
        if onlyIfWorkoutChanged, workout == publishedWorkout { return }
        publishedWorkout = workout
        let published = TodayWidgetPublisher.publish(
            store: store,
            plan: planService.plan,
            runs: runService.workouts,
            crossTraining: runService.crossTraining,
            workout: workout,
            catalog: catalog
        )
        // Settles whatever a background wake could not. Without this a single
        // locked-phone failure would leave the retry armed for the rest of the
        // day, spending a budgeted widget reload on every unlock to restate a
        // Lock Screen this call has already made correct.
        if published { TodayWidgetRefresh.shared.clearPending() }
    }

    /// - Parameter ensuring: add the card if it is not there, rather than only
    ///   updating one already on screen. Set on launch, on foreground, and when
    ///   a workout starts — the moments where he wants it standing and would
    ///   otherwise have had to pin it by hand.
    private func syncLiveActivity(ensuring: Bool = false) {
        guard let state = TodayLiveActivityStateBuilder.make(
            store: store,
            plan: planService.plan,
            runs: runService.workouts,
            crossTraining: runService.crossTraining,
            catalog: catalog
        ) else { return }
        Task {
            if ensuring {
                await TodayLiveActivityManager.shared.ensurePresented(state)
            } else {
                await TodayLiveActivityManager.shared.updateIfPresented(with: state)
            }
        }
    }
}

enum TodayPalette {
    /// These were fixed sRGB values, which meant the deep green accent sat at
    /// roughly the same luminance as the dark-mode card it is drawn on: buttons,
    /// the tab bar tint and the weight trend line all but disappeared at night,
    /// which is when a gym session actually gets logged. Each colour now carries
    /// a lighter variant for dark mode.
    ///
    /// Values follow rohansingh04.com/fitness so the app and the public page read
    /// as one product: the site's green accent and its per-sport colours.
    static let accent = adaptive(hex: 0x3D6B49, darkHex: 0x6BAA7A)
    static let swim = adaptive(hex: 0x0677B6, darkHex: 0x55CFFF)
    static let bike = adaptive(hex: 0x617B00, darkHex: 0xC2EF5B)
    static let run = adaptive(hex: 0xC23C16, darkHex: 0xFF7953)
    static let strength = adaptive(hex: 0x7651CE, darkHex: 0xC09AFF)
    /// Hairline card border, the site's `--line`.
    static let line = adaptive(hex: 0xDADDE1, darkHex: 0x2C2E30)
    /// The one dark panel, used for a screen's lead summary like the site hero.
    static let hero = adaptive(hex: 0x101316, darkHex: 0x1A1D20)
    static let muscle = adaptive(
        light: (red: 0.86, green: 0.16, blue: 0.18),
        dark: (red: 0.98, green: 0.42, blue: 0.42)
    )
    static let warm = adaptive(
        light: (red: 0.93, green: 0.43, blue: 0.18),
        dark: (red: 1.00, green: 0.62, blue: 0.35)
    )

    private typealias Components = (red: Double, green: Double, blue: Double)

    private static func adaptive(hex: UInt32, darkHex: UInt32) -> Color {
        func components(_ value: UInt32) -> Components {
            (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
        }
        return adaptive(light: components(hex), dark: components(darkHex))
    }

    private static func adaptive(light: Components, dark: Components) -> Color {
        Color(UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: value.red, green: value.green, blue: value.blue, alpha: 1)
        })
    }
}

extension View {
    func todayCard() -> some View {
        background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(TodayPalette.line, lineWidth: 1)
            }
    }
}
