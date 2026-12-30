import LoopKit
import SwiftUI

/// One row of the watch's dosing history: a dose, temp basal, suspend, resume or carb entry.
struct TrioOnWatchHistoryEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case bolus
        case smb
        case carbs
        case tempBasal
        case suspend
        case resume
    }

    enum Delivery: Equatable {
        case delivered
        case delivering
        /// The pump never answered: booked as given, so IOB counts it.
        case unconfirmed
    }

    var id: String
    var kind: Kind
    var date: Date
    /// Units, grams or units per hour, by kind.
    var amount: Decimal?
    var endsAt: Date?
    /// Grams, for carbs entered with fat or protein.
    var fat: Decimal?
    var protein: Decimal?
    var delivery: Delivery = .delivered
    /// Not given by the pump.
    var isExternal = false
    /// From the iPhone's history at Start.
    var fromPhone = false

    static let window: TimeInterval = 6 * 60 * 60

    /// The iPhone's entries from the grant and the watch's own, newest first, over the last 6 hours.
    static func entries(
        phoneHistory: [PumpHistoryEvent],
        phoneCarbs: [CarbsEntry],
        watchEvents: [WatchLoanStoredPumpEvent],
        watchCarbs: [CarbsEntry],
        now: Date
    ) -> [TrioOnWatchHistoryEntry] {
        let durations = Dictionary(
            phoneHistory.filter { $0.type == .tempBasalDuration }.map { ($0.timestamp, $0.durationMin ?? 0) },
            uniquingKeysWith: { first, _ in first }
        )
        let phone: [TrioOnWatchHistoryEntry] = phoneHistory.compactMap { event in
            switch event.type {
            case .bolus,
                 .smb:
                let kind: Kind = event.type == .smb || event.isSMB == true ? .smb : .bolus
                return .init(
                    id: event.id,
                    kind: kind,
                    date: event.timestamp,
                    amount: event.amount,
                    isExternal: event.isExternal ?? false,
                    fromPhone: true
                )
            case .tempBasal:
                // a zero duration only cancels the running temp
                guard let minutes = durations[event.timestamp], minutes > 0 else { return nil }
                return .init(
                    id: event.id,
                    kind: .tempBasal,
                    date: event.timestamp,
                    amount: event.rate,
                    endsAt: event.timestamp.addingTimeInterval(Double(minutes) * 60),
                    fromPhone: true
                )
            case .pumpSuspend:
                return .init(id: event.id, kind: .suspend, date: event.timestamp, fromPhone: true)
            case .pumpResume:
                return .init(id: event.id, kind: .resume, date: event.timestamp, fromPhone: true)
            default:
                return nil
            }
        }
        let watch: [TrioOnWatchHistoryEntry] = watchEvents.compactMap { stored in
            let dose = stored.record.dose
            let id = dose.syncIdentifier ?? "\(dose.type.rawValue)-\(dose.startDate.timeIntervalSince1970)"
            switch dose.type {
            case .bolus:
                let delivery: Delivery = stored.bookedIntent ? .unconfirmed
                    : dose.isMutable ? (dose.endDate > now ? .delivering : .unconfirmed) : .delivered
                let units = delivery == .delivered ? dose.deliveredUnits ?? dose.programmedUnits : dose.programmedUnits
                return .init(
                    id: id,
                    kind: dose.automatic ?? true ? .smb : .bolus,
                    date: dose.startDate,
                    amount: Decimal(units),
                    delivery: delivery,
                    isExternal: dose.manuallyEntered
                )
            case .tempBasal:
                guard dose.endDate > dose.startDate else { return nil }
                return .init(
                    id: id,
                    kind: .tempBasal,
                    date: dose.startDate,
                    amount: Decimal(dose.unitsPerHour),
                    endsAt: dose.endDate
                )
            case .suspend:
                return .init(id: id, kind: .suspend, date: dose.startDate)
            case .resume:
                return .init(id: id, kind: .resume, date: dose.startDate)
            case .basal:
                return nil
            }
        }
        func carbs(_ entries: [CarbsEntry], fromPhone: Bool) -> [TrioOnWatchHistoryEntry] {
            entries.filter { $0.isFPU != true && $0.carbs > 0 }.map {
                let date = $0.actualDate ?? $0.createdAt
                return .init(
                    id: $0.id ?? "carbs-\(date.timeIntervalSince1970)",
                    kind: .carbs,
                    date: date,
                    amount: $0.carbs,
                    fat: $0.fat,
                    protein: $0.protein,
                    fromPhone: fromPhone
                )
            }
        }
        let since = now.addingTimeInterval(-window)
        return (phone + watch + carbs(phoneCarbs, fromPhone: true) + carbs(watchCarbs, fromPhone: false))
            .filter { $0.date >= since }
            .sorted { $0.date > $1.date }
    }

    var isInsulin: Bool { kind == .bolus || kind == .smb }

    static func grams(_ amount: Decimal) -> String {
        let grams = Int(Double(truncating: amount as NSNumber).rounded())
        return String(localized: "\(grams) g", comment: "Watch history: carbs in grams")
    }

    var title: String {
        switch kind {
        case .bolus where isExternal: return String(localized: "External", comment: "Watch: insulin the pump didn't give")
        case .bolus: return String(localized: "Bolus", comment: "Watch history: manual bolus")
        case .smb: return String(localized: "SMB", comment: "Watch history: automatic bolus")
        case .carbs: return String(localized: "Carbs", comment: "Watch history: carb entry")
        case .tempBasal: return String(localized: "Temp basal", comment: "Watch loop page tile")
        case .suspend: return String(localized: "Insulin suspended", comment: "Watch history: insulin suspended")
        case .resume: return String(localized: "Insulin resumed", comment: "Watch history: insulin resumed")
        }
    }

    var amountText: String {
        guard let amount else { return "" }
        switch kind {
        case .bolus,
             .smb:
            return TrioOnWatchRules.insulin(amount)
        case .carbs:
            return TrioOnWatchHistoryEntry.grams(amount)
        case .tempBasal:
            return TrioOnWatchHistoryEntry.rate(amount)
        case .resume,
             .suspend:
            return ""
        }
    }

    static func rate(_ unitsPerHour: Decimal) -> String {
        (Formatter.decimalFormatterWithTwoFractionDigits.string(from: unitsPerHour as NSNumber) ?? "\(unitsPerHour)")
            + " " + String(localized: "U/h", comment: "Insulin rate unit")
    }

    /// The time, or for a temp basal its span; an unconfirmed or running bolus says so instead.
    var timeLine: String {
        switch delivery {
        case .unconfirmed:
            return String(localized: "not confirmed", comment: "Watch recent doses: dose the pump hasn't confirmed")
        case .delivering:
            return String(localized: "delivering", comment: "Watch history: bolus still being delivered")
        case .delivered:
            let start = date.formatted(date: .omitted, time: .shortened)
            guard let endsAt else { return start }
            return String(
                localized: "\(start) to \(endsAt.formatted(date: .omitted, time: .shortened))",
                comment: "Watch history: temp basal start and end times"
            )
        }
    }

    var tint: Color {
        switch kind {
        case .carbs: return .orange
        case .suspend: return .orange
        default: return .insulin
        }
    }
}

/// Everything the watch holds of the last 6 hours, newest first and grouped by hour, all of it or only insulin or
/// meals, as the iPhone's history splits them. A running temp basal or a suspension is pinned on top. Read-only.
struct TrioOnWatchHistoryView: View {
    enum Filter: Hashable, CaseIterable {
        case all
        case insulin
        case meals

        var title: String {
            switch self {
            case .all: return String(localized: "All", comment: "Watch history filter: every entry")
            case .insulin: return String(localized: "Insulin", comment: "Watch history filter: doses, temp basals, suspends")
            case .meals: return String(localized: "Meals", comment: "Watch history filter: carb entries")
            }
        }

        func includes(_ entry: TrioOnWatchHistoryEntry) -> Bool {
            switch self {
            case .all: return true
            case .insulin: return entry.kind != .carbs
            case .meals: return entry.kind == .carbs
            }
        }
    }

    let status: TrioOnWatchStatus
    let now: Date
    @State var filter: Filter = .all

    private struct HourGroup: Identifiable {
        let hour: Date
        let fromPhone: Bool
        var entries: [TrioOnWatchHistoryEntry]
        /// The first group from the iPhone: its header marks where the watch's own entries end.
        var startsPhone = false
        var id: String { "\(fromPhone)-\(hour.timeIntervalSince1970)" }
    }

    private var groups: [HourGroup] {
        var groups: [HourGroup] = []
        for entry in status.history where filter.includes(entry) {
            let hour = Calendar.current.dateInterval(of: .hour, for: entry.date)?.start ?? entry.date
            if let last = groups.last, last.hour == hour, last.fromPhone == entry.fromPhone {
                groups[groups.count - 1].entries.append(entry)
            } else {
                groups.append(HourGroup(
                    hour: hour,
                    fromPhone: entry.fromPhone,
                    entries: [entry],
                    startsPhone: entry.fromPhone && !groups.contains { $0.fromPhone }
                ))
            }
        }
        return groups
    }

    var body: some View {
        List {
            filterPicker
            if filter != .meals { pinned }
            if !status.history.contains(where: filter.includes) {
                Text(emptyText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.entries) { entry in
                        NavigationLink {
                            TrioOnWatchHistoryDetail(entry: entry, carbs: carbs(with: entry))
                        } label: {
                            TrioOnWatchHistoryRow(entry: entry)
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        if group.startsPhone {
                            Label(
                                String(localized: "From your iPhone, before Start", comment: "Watch history: divider"),
                                systemImage: "iphone"
                            )
                        }
                        Text(group.hour.formatted(date: .omitted, time: .shortened))
                    }
                }
            }
        }
        .navigationTitle(String(localized: "History", comment: "Watch: link to the recorded history"))
    }

    private var filterPicker: some View {
        HStack(spacing: 4) {
            ForEach(Filter.allCases, id: \.self) { option in
                Button {
                    filter = option
                } label: {
                    Text(option.title)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(filter == option ? Color.insulin : Color.secondary.opacity(0.25)))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(filter == option ? .isSelected : [])
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    private var emptyText: String {
        switch filter {
        case .all: return String(localized: "No doses or carbs in the last 6 hours.", comment: "Watch history, empty")
        case .insulin: return String(localized: "No doses in the last 6 hours.", comment: "Watch history, no insulin entries")
        case .meals: return String(localized: "No carbs in the last 6 hours.", comment: "Watch history, no carb entries")
        }
    }

    @ViewBuilder private var pinned: some View {
        if status.insulinSuspended {
            pinnedRow(
                symbol: "pause.fill",
                title: String(localized: "Insulin suspended", comment: "Watch history: insulin suspended"),
                detail: nil,
                value: nil,
                tint: .orange
            )
        } else if let rate = status.tempBasalRate, let endsAt = status.tempBasalEndsAt, endsAt > now {
            pinnedRow(
                symbol: nil,
                title: String(localized: "Temp basal", comment: "Watch loop page tile"),
                detail: String(
                    localized: "to \(endsAt.formatted(date: .omitted, time: .shortened))",
                    comment: "Watch history: running temp basal end time"
                ),
                value: TrioOnWatchHistoryEntry.rate(rate),
                tint: .insulin
            )
        }
    }

    private func pinnedRow(symbol: String?, title: String, detail: String?, value: String?, tint: Color) -> some View {
        HStack(spacing: 6) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.footnote)
                } else {
                    TrioOnWatchHistoryMark.TempBasalStep().stroke(style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                        .frame(width: 14, height: 12)
                }
            }
            .foregroundStyle(tint)
            .frame(width: 16)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.footnote.weight(.semibold))
                if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            if let value { Text(value).font(.footnote.weight(.semibold)).foregroundStyle(tint) }
        }
        .listRowBackground(RoundedRectangle(cornerRadius: 12).fill(tint.opacity(0.18)))
        .accessibilityElement(children: .combine)
    }

    /// The carbs entered with a bolus: the nearest entry within 15 minutes.
    func carbs(with entry: TrioOnWatchHistoryEntry) -> TrioOnWatchHistoryEntry? {
        guard entry.kind == .bolus else { return nil }
        return status.history
            .filter { $0.kind == .carbs && abs($0.date.timeIntervalSince(entry.date)) <= 15 * 60 }
            .min { abs($0.date.timeIntervalSince(entry.date)) < abs($1.date.timeIntervalSince(entry.date)) }
    }
}

struct TrioOnWatchHistoryRow: View {
    let entry: TrioOnWatchHistoryEntry

    var body: some View {
        HStack(spacing: 6) {
            TrioOnWatchHistoryMark(entry: entry)
                .frame(width: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.title).font(.footnote.weight(.semibold)).lineLimit(2)
                Text(entry.timeLine)
                    .font(.caption2)
                    .foregroundStyle(entry.delivery == .unconfirmed ? Color.orange : Color.secondary)
            }
            Spacer(minLength: 4)
            Text(entry.amountText)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(entry.delivery == .unconfirmed ? Color.primary : entry.tint)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The chart's marks: insulin points down, carbs up, an SMB smaller than a bolus. An unconfirmed dose is drawn dashed.
/// The row's words carry the meaning too, never the mark or its colour alone.
struct TrioOnWatchHistoryMark: View {
    let entry: TrioOnWatchHistoryEntry

    var body: some View {
        switch entry.kind {
        case .bolus,
             .smb:
            let size: CGFloat = entry.kind == .bolus ? 12 : 7
            if entry.delivery == .unconfirmed {
                Triangle(pointsDown: true)
                    .stroke(Color.orange, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round, dash: [3, 2]))
                    .frame(width: size, height: size * 0.85)
            } else {
                Triangle(pointsDown: true).fill(Color.insulin).frame(width: size, height: size * 0.85)
            }
        case .carbs:
            Triangle(pointsDown: false).fill(Color.orange).frame(width: 12, height: 10)
        case .tempBasal:
            TempBasalStep().stroke(Color.insulin, style: StrokeStyle(lineWidth: 2, lineJoin: .round)).frame(width: 14, height: 12)
        case .suspend:
            Image(systemName: "pause.fill").font(.caption2).foregroundStyle(.orange)
        case .resume:
            Image(systemName: "play.fill").font(.caption2).foregroundStyle(Color.insulin)
        }
    }

    struct Triangle: Shape {
        let pointsDown: Bool

        func path(in rect: CGRect) -> Path {
            var path = Path()
            if pointsDown {
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            } else {
                path.move(to: CGPoint(x: rect.midX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            }
            path.closeSubpath()
            return path
        }
    }

    struct TempBasalStep: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.65, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.65, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return path
        }
    }
}

/// One entry: amount, time, where it came from and what the pump said.
struct TrioOnWatchHistoryDetail: View {
    let entry: TrioOnWatchHistoryEntry
    var carbs: TrioOnWatchHistoryEntry?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    if !entry.amountText.isEmpty {
                        Text(entry.amountText)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(entry.delivery == .unconfirmed ? Color.primary : entry.tint)
                    }
                    Text("\(entry.title) · \(entry.date.formatted(date: .omitted, time: .shortened))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent(
                    String(localized: "From", comment: "Watch history detail: device the entry came from"),
                    value: entry.fromPhone
                        ? String(localized: "iPhone", comment: "Watch history detail: entry from the iPhone")
                        : String(localized: "Apple Watch", comment: "Watch history detail: entry from the watch")
                )
                if let endsAt = entry.endsAt {
                    LabeledContent(
                        String(localized: "Until", comment: "Watch history detail: temp basal end"),
                        value: endsAt.formatted(date: .omitted, time: .shortened)
                    )
                }
                if let fat = entry.fat, fat > 0 {
                    LabeledContent(
                        String(localized: "Fat", comment: "Watch history detail: fat entered with the carbs"),
                        value: TrioOnWatchHistoryEntry.grams(fat)
                    )
                }
                if let protein = entry.protein, protein > 0 {
                    LabeledContent(
                        String(localized: "Protein", comment: "Watch history detail: protein entered with the carbs"),
                        value: TrioOnWatchHistoryEntry.grams(protein)
                    )
                }
                if let carbs {
                    LabeledContent(
                        String(localized: "With carbs", comment: "Watch history detail: carbs entered with the bolus"),
                        value: "\(carbs.amountText) · \(carbs.date.formatted(date: .omitted, time: .shortened))"
                    )
                }
                if entry.isInsulin {
                    LabeledContent(String(localized: "Pump", comment: "Watch history detail: pump's answer"), value: deliveryText)
                        .foregroundStyle(entry.delivery == .unconfirmed ? Color.orange : Color.primary)
                }
            } footer: {
                Text(footer).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(entry.title)
    }

    private var deliveryText: String {
        switch entry.delivery {
        case .delivered: return String(localized: "Delivered", comment: "Watch history detail: pump confirmed the dose")
        case .delivering: return String(localized: "Delivering", comment: "Watch history detail: bolus still running")
        case .unconfirmed: return String(localized: "Not confirmed", comment: "Watch history detail: pump didn't answer")
        }
    }

    private var footer: String {
        if entry.delivery == .unconfirmed {
            let counted = entry.kind == .smb
                ? String(
                    localized: "The pump did not answer. Trio counts this SMB as given, so it is not given twice.",
                    comment: "Watch history detail: unconfirmed SMB"
                )
                : String(
                    localized: "The pump did not answer. Trio counts this bolus as given, so it is not given twice.",
                    comment: "Watch history detail: unconfirmed bolus"
                )
            return counted + " " + String(
                localized: "This row updates when the pump's own record comes in.",
                comment: "Watch history detail: unconfirmed dose"
            )
        }
        if entry.fromPhone {
            return String(
                localized: "From your iPhone, before Trio on Watch started.",
                comment: "Watch history detail: entry from the iPhone"
            )
        }
        return entry.kind == .carbs
            ? String(
                localized: "Carbs cannot be changed here. Your iPhone gets them when it connects.",
                comment: "Watch history detail: watch carbs"
            )
            : String(
                localized: "Doses cannot be changed. Your iPhone gets them when it connects.",
                comment: "Watch history detail: watch doses"
            )
    }
}
