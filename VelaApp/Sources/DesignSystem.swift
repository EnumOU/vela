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
    static let onAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .white
    })
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let canvas = adaptive(0xFBF4E3, 0x101E32)
    static let surface = adaptive(0xF1E8D3, 0x20344E)
    static let settledCheck = adaptive(0x516F6A, 0xA1C9BE)
    static let ink = adaptive(0x172E42, 0xFFF5DA)
    // Keep small text legible on both grouped rows and plain backgrounds.
    static let supportingText = Color(uiColor: UIColor { traits in
        UIColor.label.resolvedColor(with: traits)
            .withAlphaComponent(traits.accessibilityContrast == .high ? 0.9 : 0.72)
    })
    static let subtleFill = Color(.tertiarySystemFill)
    static let hairline = Color(.separator)
}

extension View {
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
            content().background(AppTheme.canvas, ignoresSafeAreaEdges: .bottom)
        }
    }

    /// The illustrated masthead belongs to the two root screens.
    func pageHeader<Header: View>(@ViewBuilder content: () -> Header) -> some View {
        toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                content()
                    .buttonStyle(.plain)
                    .foregroundStyle(AppTheme.ink)
                    .frame(maxWidth: .infinity)
                    .background(AppTheme.canvas)
            }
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

    func pageIcon() -> some View {
        labelStyle(.iconOnly)
            .font(.system(size: 21, weight: .regular))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    func feedHeading() -> some View {
        font(.caption.monospaced().weight(.semibold))
            .textCase(.uppercase)
            .tracking(1.3)
            .foregroundStyle(AppTheme.ink)
            .accessibilityAddTraits(.isHeader)
    }

    func feedRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
            .listRowBackground(AppTheme.canvas)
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
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Label { message } icon: { Image(systemName: symbol) }
                .font(.footnote)
                .foregroundStyle(AppTheme.supportingText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle, action: action)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.accent)
                .buttonStyle(.plain)
                .formControlTarget()
                .layoutPriority(1)
        }
        .padding(.vertical, 4)
    }
}

struct FeedEmptyState: View {
    let title: Text
    let guidance: Text

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            title.font(.system(.title3, design: .serif)).foregroundStyle(AppTheme.ink)
            guidance.font(.subheadline).foregroundStyle(AppTheme.supportingText)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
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

    enum Block: Identifiable, Equatable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bullet(id: Int, marker: String, text: String)
        case codeBlock(id: Int, language: String?, code: String)

        var id: Int {
            switch self {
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
                case .heading(_, let level, let content):
                    Text(inlineMarkdown(content))
                        .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)

                case .paragraph(_, let content):
                    Text(inlineMarkdown(content))
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineSpacing(3)

                case .bullet(_, let marker, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker)
                            .font(.body.weight(.medium))
                            .foregroundStyle(AppTheme.supportingText)
                        Text(inlineMarkdown(content))
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineSpacing(3)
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

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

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
                    .font(.caption.monospaced())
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
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Code copied" : "Copy code")
            }
            .padding(.horizontal, 12)
            .background(AppTheme.subtleFill)

            Divider()
                .overlay(AppTheme.hairline)

            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(AppTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AppTheme.hairline, lineWidth: 0.5)
        )
    }
}
