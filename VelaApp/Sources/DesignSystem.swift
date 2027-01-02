import SwiftUI
import UIKit
import VelaCore

private final class AppBundleToken {}

enum L10n {
    static let bundle = Bundle(for: AppBundleToken.self)

    private static func localizedBundle(for language: VoiceLanguage) -> Bundle {
        let code = language == .estonian ? "et" : "en"
        if let path = bundle.path(forResource: code, ofType: "lproj"),
           let localized = Bundle(path: path) {
            return localized
        }
        return bundle
    }

    static func string(_ key: String.LocalizationValue, language: VoiceLanguage) -> String {
        String(localized: key, bundle: localizedBundle(for: language), locale: Locale(identifier: language.rawValue))
    }
}

enum AppTheme {
    static let accent = Color("AccentColor")

    private static func rgbColor(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255,
            alpha: alpha
        )
    }

    private static func adaptive(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> Color {
        Color(uiColor: UIColor { traits in
            rgbColor(traits.userInterfaceStyle == .dark ? dark : light, alpha: alpha)
        })
    }

    private static func adaptiveAlpha(
        light: UInt32, lightAlpha: CGFloat,
        dark: UInt32, darkAlpha: CGFloat
    ) -> Color {
        Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return rgbColor(dark, alpha: darkAlpha)
            }
            return rgbColor(light, alpha: lightAlpha)
        })
    }

    static let onAccent = adaptive(0xFFFFFF, 0x221512)
    static let canvas = adaptive(0xFFFAF5, 0x1B1413)
    static let surface = adaptive(0xFFFFFF, 0x29201E)
    static let surfaceSubtle = adaptive(0xF6EFE8, 0x342825)
    static let userBubble = adaptive(0xF6E8DE, 0x332521)
    static let ink = adaptive(0x201818, 0xFAF3EC)
    static let supportingText = Color(uiColor: UIColor { traits in
        let highContrast = traits.accessibilityContrast == .high
        if traits.userInterfaceStyle == .dark {
            return rgbColor(highContrast ? 0xE2D6CE : 0xB5A49B)
        }
        return rgbColor(highContrast ? 0x453731 : 0x645650)
    })

    // Opaque pairs keep small labels legible over either the glow or a card.
    static let accentSoft = adaptive(0xFFE9DB, 0x503026)
    static let running = adaptive(0x205746, 0xA7E6CC)
    static let runningSoft = adaptive(0xDFF4EA, 0x203D34)
    static let attention = adaptive(0x78400E, 0xFFD699)
    static let attentionSoft = adaptive(0xFFECCF, 0x51341D)
    static let destructive = adaptive(0x942F32, 0xFFB4B1)
    static let destructiveSoft = adaptive(0xFFEBE8, 0x502827)
    static let settledCheck = running
    static let ready = adaptive(0x344D76, 0xC0D6FF)
    static let readySoft = adaptive(0xEBEEFD, 0x2C3346)

    // Structural lines & fills
    static let subtleFill = surfaceSubtle
    static let cardBorder = adaptiveAlpha(light: 0x1C1917, lightAlpha: 0.085, dark: 0xF5F2EC, darkAlpha: 0.085)
    static let hairline = adaptiveAlpha(light: 0x1C1917, lightAlpha: 0.10, dark: 0xF5F2EC, darkAlpha: 0.10)
    static let lightShadow = adaptiveAlpha(light: 0x1C1917, lightAlpha: 0.055, dark: 0x000000, darkAlpha: 0.24)
}

// MARK: - Shared Warm Companion Components

struct EmberBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var voice = false

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            AppTheme.canvas
            RadialGradient(colors: [Color.orange.opacity(dark ? 0.06 : 0.10), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 370)
            RadialGradient(colors: [Color(red: 1, green: 0.49, blue: 0.22).opacity(dark ? 0.14 : 0.21), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 370)
            if voice {
                RadialGradient(colors: [Color(red: 1, green: 0.32, blue: 0.12).opacity(dark ? 0.35 : 0.2), .clear],
                               center: UnitPoint(x: 0.5, y: 0.36), startRadius: 20, endRadius: 280)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct EmberActionStyle: ButtonStyle {
    var primary = true
    var destructive = false
    var expand = true
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(primary ? AppTheme.onAccent : destructive ? AppTheme.destructive : AppTheme.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: expand ? .infinity : nil, minHeight: 46)
            .background(primary ? AppTheme.accent : AppTheme.surfaceSubtle, in: Capsule())
            .opacity(!enabled ? 0.55 : configuration.isPressed ? 0.76 : 1)
    }
}

struct VelaPill: View {
    let text: Text
    var systemImage: String? = nil
    var tint: Color = AppTheme.supportingText
    var background: Color = AppTheme.surfaceSubtle

    init(_ title: LocalizedStringKey, systemImage: String? = nil, tint: Color = AppTheme.supportingText, background: Color = AppTheme.surfaceSubtle) {
        self.text = Text(title)
        self.systemImage = systemImage
        self.tint = tint
        self.background = background
    }

    init(verbatim: String, systemImage: String? = nil, tint: Color = AppTheme.supportingText, background: Color = AppTheme.surfaceSubtle) {
        self.text = Text(verbatim: verbatim)
        self.systemImage = systemImage
        self.tint = tint
        self.background = background
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            text
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(background, in: Capsule())
    }
}

struct VelaCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var fill: Color = AppTheme.surface
    var border: Color = AppTheme.cardBorder
    var shadow: Bool = true
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(border, lineWidth: colorScheme == .dark ? 0.75 : 0.75)
            }
            .shadow(color: shadow ? AppTheme.lightShadow : .clear, radius: colorScheme == .dark ? 10 : 8, x: 0, y: colorScheme == .dark ? 4 : 2)
    }
}

struct VelaSectionHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    var tint: Color = AppTheme.supportingText
    var count: Int? = nil
    @ViewBuilder let trailing: Trailing

    init(
        _ title: LocalizedStringKey,
        tint: Color = AppTheme.supportingText,
        count: Int? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.tint = tint
        self.count = count
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(tint)
                .accessibilityAddTraits(.isHeader)
                .layoutPriority(1)
            Spacer(minLength: 8)
            trailing
            if let count {
                Text(verbatim: String(format: "%02d", count))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

extension View {
    func velaCard(
        cornerRadius: CGFloat = 18,
        fill: Color = AppTheme.surface,
        border: Color = AppTheme.cardBorder,
        shadow: Bool = true
    ) -> some View {
        modifier(VelaCardModifier(cornerRadius: cornerRadius, fill: fill, border: border, shadow: shadow))
    }

    func formControlTarget() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
    }

    func primaryControl() -> some View {
        foregroundStyle(AppTheme.onAccent)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
    }

    func bottomControlBar<Bar: View>(@ViewBuilder content: () -> Bar) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            content()
                .background(
                    LinearGradient(
                        stops: [
                            .init(color: AppTheme.canvas.opacity(0), location: 0),
                            .init(color: AppTheme.canvas.opacity(0.92), location: 0.28),
                            .init(color: AppTheme.canvas, location: 0.65)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    ignoresSafeAreaEdges: .bottom
                )
        }
    }

    /// Top contextual bar for the root screens.
    func pageHeader<Header: View>(@ViewBuilder content: () -> Header) -> some View {
        VStack(spacing: 0) {
            content()
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.ink)
                .frame(maxWidth: .infinity)
            self.clipped()
        }
        .toolbar(.hidden, for: .navigationBar)
        .background { EmberBackdrop() }
    }

    func detailHeader(_ title: Text, close: Bool = false) -> some View {
        scrollContentBackground(.hidden)
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                if close {
                    ToolbarItem(placement: .cancellationAction) { DismissButton() }
                }
            }
    }

    func toolbarGlyph() -> some View {
        labelStyle(.iconOnly)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(AppTheme.ink)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    func pageIcon() -> some View {
        labelStyle(.iconOnly)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(AppTheme.ink)
            .frame(width: 36, height: 36)
            .background(AppTheme.surface, in: Circle())
            .overlay {
                Circle().strokeBorder(AppTheme.cardBorder, lineWidth: 0.75)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    func feedHeading() -> some View {
        font(.caption.weight(.semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(AppTheme.supportingText)
            .accessibilityAddTraits(.isHeader)
    }

    func feedRow() -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

struct InlineProgress: View {
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(AppTheme.accent).accessibilityHidden(true)
            Text(title).font(.footnote).foregroundStyle(AppTheme.supportingText)
        }
        .accessibilityElement(children: .combine)
    }
}

struct FeedNotice: View {
    let message: Text
    var symbol = "exclamationmark.triangle"
    var actionTitle: LocalizedStringKey = "Retry"
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Label { message } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(AppTheme.attention)
            }
            .font(.footnote)
            .foregroundStyle(AppTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle, action: action)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
                .buttonStyle(.plain)
                .formControlTarget()
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .velaCard(cornerRadius: 14, fill: AppTheme.surface, shadow: false)
    }
}

struct FeedEmptyState: View {
    let title: Text
    let guidance: Text

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            title.font(.title3.weight(.semibold)).foregroundStyle(AppTheme.ink)
            guidance.font(.subheadline).foregroundStyle(AppTheme.supportingText)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .velaCard(cornerRadius: 18, shadow: false)
        .accessibilityElement(children: .combine)
    }
}

private struct DismissButton: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Close", systemImage: "xmark") { dismiss() }
            .labelStyle(.iconOnly)
            .keyboardShortcut(.cancelAction)
    }
}

/// For read-only values. Keep long identifiers and large text on their own line.
struct DetailValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                configuration.label
                Spacer(minLength: 12)
                configuration.content.foregroundStyle(AppTheme.supportingText)
            }
            VStack(alignment: .leading, spacing: 4) {
                configuration.label
                configuration.content.foregroundStyle(AppTheme.supportingText)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct EditorHeader: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmDiscard = false
    let title: Text
    let hasChanges: Bool
    let isBusy: Bool
    let canSave: Bool
    var saveLabel: LocalizedStringKey = "Save"
    let save: () -> Void

    func body(content: Content) -> some View {
        content
            .navigationTitle(typeSize.isAccessibilitySize ? Text("") : title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        if hasChanges { confirmDiscard = true } else { dismiss() }
                    }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isBusy)
                    .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Discard Changes", role: .destructive) { dismiss() }
                        Button("Keep Editing", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveLabel, action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!canSave || isBusy)
                }
            }
    }
}

enum DateDisplay {
    private static let isoWithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoBasic = Date.ISO8601FormatStyle()

    static func parseISO(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return (try? isoWithFractional.parse(raw)) ?? (try? isoBasic.parse(raw))
    }

    static func relativeString(from iso: String?, language: VoiceLanguage) -> String? {
        guard let date = parseISO(iso) else { return nil }
        if abs(date.timeIntervalSinceNow) < 45 {
            return L10n.string("Just now", language: language)
        }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)
            .locale(Locale(identifier: language.rawValue)))
    }

    static func shortTodayLabel(for date: Date = .now, language: VoiceLanguage) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()
            .locale(Locale(identifier: language.rawValue)))
    }

    // The scheduler numbers Sunday as 0 regardless of the device’s first weekday.
    static var orderedWeekdays: [Int] {
        T3RoutineSchedule.orderedWeekdays()
    }

    static func weekdaySummary(_ days: Set<Int>, language: VoiceLanguage = .englishUS) -> String {
        T3RoutineSchedule.weekdaySummary(days, language: language)
    }

    static func timestamp(_ date: Date, language: VoiceLanguage) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
            .locale(language == .estonian ? Locale(identifier: "et_EE") : .current))
    }

    static func taskDueDate(
        _ dueAt: RoutineTaskDueDate,
        language: VoiceLanguage,
        calendar: Calendar = .current
    ) -> String {
        let locale = language == .estonian ? Locale(identifier: "et_EE") : .current
        switch dueAt {
        case .timestamp(let instant):
            return instant.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: calendar.timeZone))
        case .dateOnly(let calendarDate):
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = calendar.timeZone
            if let date = gregorian.date(from: DateComponents(year: calendarDate.year, month: calendarDate.month, day: calendarDate.day, hour: 12)) {
                return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: calendar.timeZone))
            }
            return calendarDate.isoString
        }
    }

    static func scheduleSummary(_ schedule: T3RoutineSchedule, language: VoiceLanguage = .englishUS,
                                localZone: TimeZone = .autoupdatingCurrent) -> String {
        let summary = schedule.formattedSummary(language: language)
        guard schedule.type == .fixedTime, let zone = schedule.timeZone, zone != localZone.identifier else {
            return summary
        }
        return "\(summary) · \(zone)"
    }

    static func nextRun(_ date: Date, for schedule: T3RoutineSchedule, language: VoiceLanguage,
                        localZone: TimeZone = .autoupdatingCurrent) -> String {
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened,
                                     locale: language == .estonian ? Locale(identifier: "et_EE") : .current,
                                     timeZone: localZone)
        let local = date.formatted(style)
        guard schedule.type == .fixedTime, let zone = schedule.timeZone, zone != localZone.identifier else {
            return local
        }
        return "\(local) · \(localZone.identifier)"
    }
}

struct RoutineAgenda {
    struct Entry: Identifiable {
        let routine: T3ScheduledRoutine
        let date: Date
        var id: String { routine.id }
        var clock: String {
            let time = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: date)
            return String(format: "%d:%02d", time.hour ?? 0, time.minute ?? 0)
        }
    }
    var days: [Date: [Entry]] = [:]
    var other: [T3ScheduledRoutine] = []
    var paused: [T3ScheduledRoutine] = []
    var firstID: String? { days.keys.min().flatMap { days[$0]?.first?.id } }

    init(_ routines: [T3ScheduledRoutine], now: Date, calendar: Calendar = .autoupdatingCurrent) {
        for routine in routines {
            if routine.enabledState == false && routine.blockedByPolicy == nil {
                paused.append(routine)
            } else if routine.enabled, routine.blockedByPolicy == nil,
                      routine.schedule.type != .webhook, routine.schedule.type != .unknown,
                      let date = DateDisplay.parseISO(routine.nextRunAt), date >= now {
                days[calendar.startOfDay(for: date), default: []].append(Entry(routine: routine, date: date))
            } else {
                other.append(routine)
            }
        }
        for day in days.keys {
            days[day]?.sort { $0.date < $1.date }
        }
    }

    static func cadence(_ schedule: T3RoutineSchedule, language: VoiceLanguage) -> String {
        switch schedule.type {
        case .once: return language == .estonian ? "Üks kord" : "One time"
        case .fixedTime:
            let days = Set(schedule.weekdays ?? [])
            return DateDisplay.weekdaySummary(days.isEmpty ? Set(0...6) : days, language: language)
        default: return schedule.formattedSummary(language: language)
        }
    }
}

enum ThreadDisplay {
    static func title(for rawTitle: String?, language: VoiceLanguage = .englishUS) -> String {
        guard let raw = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return L10n.string("Today", language: language)
        }
        if raw == DailyStreamNaming.todayTitle() {
            return L10n.string("Today", language: language)
        }
        if raw.hasPrefix(DailyStreamNaming.prefix) {
            return String(raw.dropFirst(DailyStreamNaming.prefix.count))
        }
        return raw
    }
}

/// A short, non-interactive feed label. The chat and clipboard keep the original Markdown.
enum FeedPreview {
    static func text(_ message: String) -> String {
        let cleaned = RoutineTaskExtractor.displayText(from: message)
        let snippet = String(cleaned.prefix(480))
        guard let rendered = try? AttributedString(markdown: snippet) else { return snippet }
        // Full Markdown removes the separators between paragraphs, headings and list items.
        let blocks = rendered.runs[\.presentationIntent].map { _, range in
            String(rendered[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let preview = blocks.filter { !$0.isEmpty }.joined(separator: " ")
        return preview.isEmpty ? snippet : preview
    }
}

extension VoiceTurnRecord.Role {
    var displayLabel: String {
        switch self {
        case .user: return "You"
        case .assistant: return "Vela"
        case .agentUpdate: return "Reply"
        case .system: return "System"
        }
    }
}

// MARK: - Lightweight Markdown Renderer

struct MarkdownBlockView: View {
    let text: String

    enum Column: Equatable { case leading, center, trailing }

    enum Block: Identifiable, Equatable {
        case table(id: Int, columns: [Column], rows: [[String]])
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bullet(id: Int, marker: String, text: String)
        case codeBlock(id: Int, language: String?, code: String)

        var id: Int {
            switch self {
            case .table(let id, _, _): return id
            case .heading(let id, _, _): return id
            case .paragraph(let id, _): return id
            case .bullet(let id, _, _): return id
            case .codeBlock(let id, _, _): return id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Self.parseBlocks(text)) { block in
                switch block {
                case .table(_, let columns, let rows):
                    ViewThatFits(in: .horizontal) {
                        tableGrid(columns, rows)
                        ScrollView(.horizontal) {
                            tableGrid(columns, rows).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(16)
                    .velaCard(cornerRadius: 18)
                    .padding(.vertical, 6)

                case .heading(_, let level, let content):
                    Text(inlineMarkdown(content))
                        .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)

                case .paragraph(_, let content):
                    Text(inlineMarkdown(content))
                        .font(.body)
                        .foregroundStyle(AppTheme.ink)
                        .lineSpacing(3.5)

                case .bullet(_, let marker, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker)
                            .font(.body.weight(.medium))
                            .foregroundStyle(AppTheme.supportingText)
                        Text(inlineMarkdown(content))
                            .font(.body)
                            .foregroundStyle(AppTheme.ink)
                            .lineSpacing(3.5)
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.leading, 4)

                case .codeBlock(_, let language, let code):
                    CodeBlockCard(language: language, code: code)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func tableGrid(_ columns: [Column], _ rows: [[String]]) -> some View {
        Grid(horizontalSpacing: 22, verticalSpacing: 10) {
            ForEach(rows.indices, id: \.self) { row in
                if row > 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                GridRow(alignment: .firstTextBaseline) {
                    ForEach(columns.indices, id: \.self) { col in
                        let alignment = columns[col]
                        Text(inlineMarkdown(rows[row][col]))
                            .font(row == 0 ? .subheadline : .body.weight(col == 0 ? .semibold : .regular))
                            .foregroundStyle(row == 0 ? AppTheme.supportingText : AppTheme.ink)
                            .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing :
                                    alignment == .center ? .center : .leading)
                            .accessibilityAddTraits(row == 0 ? .isHeader : [])
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func inlineMarkdown(_ raw: String) -> AttributedString {
        (try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(raw)
    }

    static func parseBlocks(_ source: String) -> [Block] {
        let lines = RoutineTaskExtractor.displayText(from: source).components(separatedBy: "\n")
        var blocks: [Block] = []
        var paragraphBuffer: [String] = []
        var inCode = false
        var codeLanguage: String?
        var codeLines: [String] = []
        var nextId = 0

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: nextId, text: joined))
                nextId += 1
            }
            paragraphBuffer.removeAll()
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.hasPrefix("```") {
                if inCode {
                    blocks.append(.codeBlock(id: nextId, language: codeLanguage, code: codeLines.joined(separator: "\n")))
                    nextId += 1
                    codeLines.removeAll()
                    codeLanguage = nil
                    inCode = false
                } else {
                    flushParagraph()
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                    inCode = true
                }
                continue
            }

            if inCode {
                codeLines.append(line)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if index < lines.count, trimmed.contains("|"), lines[index].contains("-"),
               let header = cells(trimmed), let rules = cells(lines[index]), header.count == rules.count,
               let columns = tableColumns(rules) {
                flushParagraph()
                index += 1
                var rows = [header]
                while index < lines.count, let row = cells(lines[index]), row.count == columns.count {
                    rows.append(row)
                    index += 1
                }
                blocks.append(.table(id: nextId, columns: columns, rows: rows))
                nextId += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextId, level: heading.level, text: heading.text))
                nextId += 1
                continue
            }

            if let bullet = parseListItem(trimmed) {
                flushParagraph()
                blocks.append(.bullet(id: nextId, marker: bullet.marker, text: bullet.text))
                nextId += 1
                continue
            }

            paragraphBuffer.append(line)
        }

        if inCode && !codeLines.isEmpty {
            blocks.append(.codeBlock(id: nextId, language: codeLanguage, code: codeLines.joined(separator: "\n")))
        } else {
            flushParagraph()
        }

        return blocks
    }

    private static func cells(_ line: String) -> [String]? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.contains("|"), !line.hasPrefix("```") else { return nil }
        var result: [String] = []
        var field = ""
        var escaped = false
        var inCode = false
        for char in line {
            if escaped {
                if char != "|" { field.append("\\") }
                field.append(char)
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if char == "|" && !inCode {
                result.append(field.trimmingCharacters(in: .whitespaces))
                field = ""
            } else {
                if char == "`" { inCode.toggle() }
                field.append(char)
            }
        }
        if escaped { field.append("\\") }
        guard !result.isEmpty else { return nil }
        if line.hasPrefix("|") { result.removeFirst() }
        if !field.isEmpty { result.append(field.trimmingCharacters(in: .whitespaces)) }
        return result.isEmpty ? nil : result
    }

    private static func tableColumns(_ rules: [String]) -> [Column]? {
        var columns: [Column] = []
        for rule in rules {
            let left = rule.hasPrefix(":")
            let right = rule.hasSuffix(":")
            let dashes = rule.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            columns.append(right ? (left ? .center : .trailing) : .leading)
        }
        return columns
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in line {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard hashes >= 1 && hashes <= 4 else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (hashes, title)
    }

    private static func parseListItem(_ line: String) -> (marker: String, text: String)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
            return ("•", String(line.dropFirst(2)))
        }
        if let dotIdx = line.firstIndex(of: "."),
           dotIdx > line.startIndex,
           line.distance(from: line.startIndex, to: dotIdx) <= 3 {
            let prefix = line[..<dotIdx]
            let afterDot = line.index(after: dotIdx)
            if prefix.allSatisfy(\.isNumber), afterDot < line.endIndex, line[afterDot] == " " {
                let text = String(line[line.index(after: afterDot)...])
                return ("\(prefix).", text)
            }
        }
        return nil
    }
}

private struct CodeBlockCard: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language?.lowercased() ?? "code")
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(copied ? AppTheme.accent : AppTheme.supportingText)
                        .frame(minWidth: 44, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Code copied" : "Copy code")
            }
            .padding(.horizontal, 12)
            .background(AppTheme.surfaceSubtle)

            Divider()
                .overlay(AppTheme.hairline)

            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(AppTheme.ink)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .velaCard(cornerRadius: 14, shadow: false)
    }
}
