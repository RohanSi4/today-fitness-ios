import SwiftUI

struct WeeklySnapshotView: View {
    @ObservedObject var store: TodayStore
    @ObservedObject var planService: TrainingPlanService
    @ObservedObject var runService: RunningWorkoutService

    @State private var expandedDays: Set<String> = []

    var body: some View {
        let week = WeeklyTrainingBuilder.build(
            plan: planService.plan,
            runs: runService.workouts,
            crossTraining: runService.crossTraining,
            lifts: store.workouts
        )
        ScrollView {
            VStack(spacing: 16) {
                if !week.containsInDeclaredWeek(.now), let today = week.day(for: .now) {
                    daySection(today)
                        .todayCard()
                }
                WeekSummary(
                    snapshot: week,
                    healthAvailable: runService.hasTrustworthyRunData,
                    showsDisclosure: false
                )
                weekTable(week.inWeekDays)
                if let error = planService.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("This week")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            async let plan: Void = planService.refresh()
            async let runs: Void = runService.refresh()
            _ = await (plan, runs)
        }
        .onAppear {
            guard expandedDays.isEmpty, let today = week.day(for: .now), today.hasCoachDetail else { return }
            expandedDays = [today.dateKey]
        }
    }

    private func weekTable(_ days: [WeeklyDaySnapshot]) -> some View {
        VStack(spacing: 0) {
            ForEach(days) { day in
                daySection(day)
                if day.id != days.last?.id {
                    Divider().padding(.leading, 72)
                }
            }
        }
        .todayCard()
        .accessibilityIdentifier("weekly-snapshot-table")
    }

    private func daySection(_ day: WeeklyDaySnapshot) -> some View {
        let isOpen = expandedDays.contains(day.dateKey)
        return VStack(spacing: 0) {
            if day.hasCoachDetail {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        if isOpen { expandedDays.remove(day.dateKey) }
                        else { expandedDays.insert(day.dateKey) }
                    }
                } label: {
                    weekRow(day, chevron: isOpen ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("week-day-\(day.dateKey)")
                .accessibilityHint(isOpen ? "Hides the plan for this day" : "Shows the plan for this day")
                if isOpen { coachDetail(day) }
            } else {
                weekRow(day, chevron: nil)
            }
        }
        .background {
            if Calendar.current.isDateInToday(day.date) {
                TodayPalette.accent.opacity(0.065)
            }
        }
        .clipped()
    }

    private func coachDetail(_ day: WeeklyDaySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text = day.planText, day.details.isEmpty || day.hasActivity {
                Text(text)
                    .fontWeight(.medium)
            }
            ForEach(Array(day.details.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 72)
        .padding(.trailing, 20)
        .padding(.bottom, 14)
        .accessibilityElement(children: .combine)
    }

    private func weekRow(_ day: WeeklyDaySnapshot, chevron: String?) -> some View {
        let isToday = Calendar.current.isDateInToday(day.date)
        return HStack(alignment: .center, spacing: 10) {
            VStack(spacing: 2) {
                Text(isToday ? "Today" : day.dayLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isToday ? TodayPalette.accent : .secondary)
                Text(day.date.formatted(.dateTime.day()))
                    .font(.headline.monospacedDigit())
            }
            .frame(width: 46)

            VStack(alignment: .leading, spacing: 9) {
                crossTrainingRow(.swim, plan: day.plannedSwim, actual: day.swim, complete: day.swimCompleted)
                crossTrainingRow(.bike, plan: day.plannedBike, actual: day.bike, complete: day.bikeCompleted)
                if day.hasRun || day.run != nil {
                    taskCell(
                        symbol: "figure.run", color: TodayPalette.run,
                        title: runTitle(day), optional: day.runIsOptional,
                        detail: day.run.map(runDetail), complete: day.runCompleted
                    )
                }
                if let lift = day.plannedLift {
                    taskCell(
                        symbol: "dumbbell.fill", color: TodayPalette.strength,
                        title: "\(lift.title) body", optional: day.liftIsOptional,
                        detail: day.lift.map { "\($0.completedSetCount) working sets" },
                        complete: day.liftCompleted
                    )
                }
                if let extra = day.extraLift {
                    taskCell(
                        symbol: "dumbbell.fill", color: TodayPalette.strength,
                        title: extra.workoutTitle, optional: false,
                        detail: "\(extra.completedSetCount) working sets", complete: true
                    )
                }
                if !day.hasActivity, !day.hasRun, day.plannedSwim == nil, day.plannedBike == nil,
                   day.plannedLift == nil {
                    Text(day.planText?.capitalized ?? "No plan")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let chevron {
                Image(systemName: chevron)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func crossTrainingRow(
        _ sport: CrossTrainingSport, plan: CrossTrainingPlan?, actual: CrossTrainingWorkout?, complete: Bool
    ) -> some View {
        if plan != nil || actual != nil {
            let title = plan?.durationLabel.map { "\(sport.title) · \($0)" } ?? sport.title
            let detail = actual.map { workout in
                let duration = "\(Int((workout.duration / 60).rounded())) min"
                return [workout.distanceLabel, duration].compactMap { $0 }.joined(separator: " · ")
            }
            taskCell(
                symbol: sport.symbol, color: sport == .swim ? TodayPalette.swim : TodayPalette.bike,
                title: title, optional: plan?.isOptional == true,
                detail: detail, complete: complete || plan == nil
            )
        }
    }

    private func taskCell(
        symbol: String, color: Color, title: String, optional: Bool, detail: String?, complete: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(optional ? "\(title) · Optional" : title)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if complete {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(TodayPalette.accent)
                    .accessibilityLabel("Complete")
            }
        }
    }

    private func runTitle(_ day: WeeklyDaySnapshot) -> String {
        if let miles = day.plannedRunMiles { return "Run · \(formatMiles(miles)) mi" }
        if let minutes = day.plannedRunMinutes { return "Run · \(minutes) min" }
        return "Run"
    }

    private func runDetail(_ run: RunningWorkoutSummary) -> String {
        let distance = "\(formatMiles(run.miles)) mi"
        let duration = "\(Int((run.duration / 60).rounded())) min"
        guard let pace = run.paceSecondsPerMile, pace.isFinite, (0...86_400).contains(pace) else {
            return "\(distance) · \(duration)"
        }
        let seconds = Int(pace.rounded())
        return "\(distance) · \(duration) · \(seconds / 60):\(String(format: "%02d", seconds % 60))/mi"
    }
}

struct WeeklySnapshotCard: View {
    let snapshot: WeeklyTrainingSnapshot
    var runDataIsTrustworthy = true

    var body: some View {
        WeekSummary(snapshot: snapshot, healthAvailable: runDataIsTrustworthy, showsDisclosure: true)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("weekly-snapshot-card")
    }
}

private struct WeekSummary: View {
    let snapshot: WeeklyTrainingSnapshot
    let healthAvailable: Bool
    let showsDisclosure: Bool

    @Environment(\.dynamicTypeSize) private var typeSize
    private var upcoming: Bool { snapshot.startDate > .now }
    private var title: String {
        if upcoming { return "Next week" }
        return snapshot.containsInDeclaredWeek(.now) ? "This week" : "Saved week"
    }

    var body: some View {
        let days = snapshot.inWeekDays
        let swimCount = days.filter { $0.plannedSwim?.isOptional == false }.count
        let rideCount = days.filter { $0.plannedBike?.isOptional == false }.count
        let liftCount = days.filter { $0.plannedLift != nil && !$0.liftIsOptional }.count
        let columnCount = typeSize.isAccessibilitySize ? 2 : 4
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(snapshot.startDate..<snapshot.endDate, format: .interval.month(.abbreviated).day())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if showsDisclosure {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columnCount), spacing: 15) {
                metric("Swim", symbol: CrossTrainingSport.swim.symbol, color: TodayPalette.swim,
                       done: Double(snapshot.completedSwims), target: Double(swimCount))
                metric("Bike", symbol: CrossTrainingSport.bike.symbol, color: TodayPalette.bike,
                       done: Double(snapshot.completedRides), target: Double(rideCount))
                metric("Run", symbol: "figure.run", color: TodayPalette.run,
                       done: snapshot.completedMiles, target: snapshot.prescribedMiles, unit: " mi")
                metric("Lift", symbol: "dumbbell.fill", color: TodayPalette.strength,
                       done: Double(snapshot.completedLifts), target: Double(liftCount))
            }

            if !showsDisclosure && (snapshot.completedRuns > 0 || snapshot.workingSets > 0) {
                Text("\(snapshot.completedRuns) runs · \(snapshot.workingSets) working sets")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !healthAvailable && !upcoming {
                Label("Couldn’t refresh workouts from Apple Health", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .todayCard()
    }

    private func metric(
        _ name: String, symbol: String, color: Color, done: Double, target: Double, unit: String = ""
    ) -> some View {
        let goal = formatMiles(target)
        let value = formatMiles(done)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(name).foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            Text(upcoming ? "\(goal)\(unit)" : (target > 0 ? "\(value)/\(goal)\(unit)" : "\(value)\(unit)"))
                .font(.headline.monospacedDigit())
                .minimumScaleFactor(0.68)
                .lineLimit(1)
            if !upcoming {
                ProgressView(value: target > 0 ? min(done / target, 1) : 0)
                    .tint(color)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
        .accessibilityValue(upcoming ? "\(goal)\(unit) planned" : "\(value) of \(goal)\(unit)")
    }
}

/// Miles read as "5" or "5.1", never "5.0".
func formatMiles(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(value.rounded() == value ? 0 : 1)))
}
