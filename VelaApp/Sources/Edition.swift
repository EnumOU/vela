import SwiftUI
import VelaCore

/// The date is local to the device. No location, network or server clock is needed.
struct Edition: Equatable {
    enum Period {
        case morning, afternoon, evening, night

        var greeting: String.LocalizationValue {
            switch self {
            case .morning: "Good morning"
            case .afternoon: "Good afternoon"
            case .evening, .night: "Good evening"
            }
        }
    }

    enum Season: String {
        case spring = "FieldBlossom"
        case summer = "FieldDaisy"
        case autumn = "FieldRowan"
        case winter = "FieldRobin"
    }

    let day: Date
    let period: Period
    let season: Season
    var isDark: Bool { period == .evening || period == .night }

    init(at date: Date, timeZone: TimeZone = .autoupdatingCurrent) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        day = calendar.startOfDay(for: date)
        switch calendar.component(.hour, from: date) {
        case 5..<12: period = .morning
        case 12..<17: period = .afternoon
        case 17..<22: period = .evening
        default: period = .night
        }
        switch calendar.component(.month, from: date) {
        case 3...5: season = .spring
        case 6...8: season = .summer
        case 9...11: season = .autumn
        default: season = .winter
        }
    }
}

private enum EditionKey: EnvironmentKey {
    static let defaultValue = Edition(at: .now)
}

extension EnvironmentValues {
    var edition: Edition {
        get { self[EditionKey.self] }
        set { self[EditionKey.self] = newValue }
    }
}

struct VelaTopBar<Actions: View>: View {
    let title: LocalizedStringKey?
    let compact: Bool
    let actions: Actions
    @Environment(\.dynamicTypeSize) private var typeSize

    init(title: LocalizedStringKey? = nil, compact: Bool = false, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.compact = compact
        self.actions = actions()
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Text(title ?? "Vela")
                .font(title == nil ? (compact ? .title3.bold() : .title2.bold()) : .largeTitle.bold())
                .tracking(-0.7)
                .foregroundStyle(AppTheme.ink)
                .accessibilityAddTraits(.isHeader)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: 4) { actions }
        }
        .frame(maxWidth: 740, minHeight: compact ? 44 : 54, alignment: .leading)
        .padding(.leading, 22)
        .padding(.trailing, 14)
        .padding(.vertical, 3)
    }
}

/// Warm, typographic greeting for Today and Welcome states.
struct CompanionGreeting: View {
    @Environment(\.edition) private var edition
    @Environment(\.locale) private var locale
    @AppStorage("vela.greetingName") private var greetingName = ""
    let language: VoiceLanguage
    var showDateEyebrow: Bool = true
    var centered: Bool = false

    var body: some View {
        let name = greetingName.trimmingCharacters(in: .whitespacesAndNewlines)
        let salutation = L10n.string(edition.period.greeting, language: language)
        VStack(alignment: centered ? .center : .leading, spacing: 4) {
            if showDateEyebrow {
                Text(edition.day.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(locale)))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
            }
            Group {
                if name.isEmpty {
                    Text(verbatim: salutation + ".")
                        .foregroundStyle(AppTheme.ink)
                } else {
                    Text(verbatim: salutation + ", ")
                        .foregroundStyle(AppTheme.ink)
                    + Text(verbatim: name + ".")
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .font(.largeTitle.bold())
            .tracking(-1)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name.isEmpty ? salutation : "\(salutation), \(name)"))
        }
        .multilineTextAlignment(centered ? .center : .leading)
    }
}
