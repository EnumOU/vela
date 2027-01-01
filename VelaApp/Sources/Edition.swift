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

struct EditionMasthead<Actions: View>: View {
    @Environment(\.edition) private var edition
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    var compact = false
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 24))
                        .foregroundStyle(AppTheme.accent)
                        .accessibilityHidden(true)
                    Text(verbatim: "Vela")
                        .font(.custom("Georgia-BoldItalic", size: compact ? 22 : 33, relativeTo: .title))
                        .tracking(-1.6)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if !typeSize.isAccessibilitySize && !compact {
                    date.lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 4)
                }
                actions
            }
            .frame(minHeight: compact ? 44 : 56)
            if typeSize.isAccessibilitySize && !compact { date.padding(.bottom, 8) }
        }
        .padding(.trailing, 12)
        .padding(.leading, 22)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.ink.opacity(0.55)).frame(height: 1).padding(.horizontal, 22)
        }
        .frame(maxWidth: 740)
    }

    private var date: some View {
        let day = edition.day.formatted(.dateTime.weekday(.abbreviated).locale(locale))
        let month = edition.day.formatted(.dateTime.day().month(.abbreviated).locale(locale))
        return Text(verbatim: "\(day) · \(month)".uppercased(with: locale))
            .font(.caption.monospaced().weight(.semibold))
            .tracking(1.2)
    }
}

/// Both shorelines use a 390 × 279 artboard. Keep the sky clear for live type.
struct EditionLandscape: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.edition) private var edition
    var daybook = false

    var body: some View {
        Color.clear
            .aspectRatio(daybook && edition.isDark ? 2 : 390.0 / 256, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    let height = proxy.size.height
                    ZStack(alignment: .bottomLeading) {
                        if edition.isDark {
                            dusk
                            Image(decorative: "BeaconCoast").resizable()
                        } else {
                            daylight
                            sun
                                .frame(width: width * 0.21, height: width * 0.21)
                                .position(x: width * 0.81, y: height * (edition.period == .morning ? 0.46 : 0.33))
                            Image(decorative: "AlmanacSail").resizable()
                        }
                        if !daybook {
                            Image(decorative: edition.season.rawValue)
                                .resizable()
                                .scaledToFit()
                                .scaleEffect(x: edition.season == .winter ? -1 : 1, y: 1)
                                .frame(width: width * 0.28)
                                .opacity(edition.isDark ? 0.86 : 1)
                        }
                    }
                    .frame(width: width, height: height)
                }
            }
            .clipped()
            .mask {
                if edition.isDark != (colorScheme == .dark) {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0.90),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                } else {
                    Color.black
                }
            }
            .accessibilityHidden(true)
    }

    private var daylight: some View {
        LinearGradient(colors: [
            AppTheme.canvas,
            colorScheme == .dark ? Color(red: 0.19, green: 0.34, blue: 0.42)
                : edition.period == .morning ? Color(red: 1, green: 0.91, blue: 0.73)
                : Color(red: 0.71, green: 0.86, blue: 0.88)
        ], startPoint: .top, endPoint: .center)
    }

    private var sun: some View {
        Circle()
            .fill(edition.period == .morning
                  ? Color(red: 0.93, green: 0.39, blue: 0.22)
                  : Color(red: 0.99, green: 0.68, blue: 0.22))
            .overlay {
                GeometryReader { proxy in
                    ForEach(0..<9, id: \.self) { stripe in
                        Rectangle()
                            .fill(AppTheme.canvas.opacity(0.8))
                            .frame(height: 1)
                            .offset(y: proxy.size.height * (0.6 + CGFloat(stripe) * 0.04))
                    }
                }
                .clipShape(Circle())
            }
    }

    private var dusk: some View {
        let night = edition.period == .night
        return LinearGradient(stops: [
            .init(color: AppTheme.canvas, location: 0),
            .init(color: colorScheme == .light ? Color(red: 0.94, green: 0.84, blue: 0.79) : AppTheme.canvas,
                  location: 0.30),
            .init(color: night ? Color(red: 0.10, green: 0.18, blue: 0.31)
                  : Color(red: 0.15, green: 0.22, blue: 0.36), location: 0.48),
            .init(color: night ? Color(red: 0.21, green: 0.31, blue: 0.49)
                  : Color(red: 0.48, green: 0.34, blue: 0.48), location: 0.54),
            .init(color: night ? Color(red: 0.46, green: 0.57, blue: 0.71)
                  : Color(red: 1, green: 0.72, blue: 0.47), location: 0.67)
        ], startPoint: .top, endPoint: .bottom)
    }
}

struct EditionCover: View {
    @Environment(\.edition) private var edition
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("vela.greetingName") private var greetingName = ""
    let language: VoiceLanguage
    var daybook = false

    var body: some View {
        Group {
            if daybook {
                compactCover
            } else {
                fullCover
            }
        }
        .foregroundStyle(AppTheme.ink)
        .frame(maxWidth: 540)
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder private var compactCover: some View {
        if typeSize.isAccessibilitySize {
            greeting
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 12)
        } else {
            Color.clear
                .aspectRatio(390.0 / 119, contentMode: .fit)
                .overlay {
                    GeometryReader { proxy in
                        let width = proxy.size.width
                        ZStack(alignment: .leading) {
                            EditionLandscape(daybook: true)
                                .frame(width: width * 0.61)
                                .fixedSize(horizontal: false, vertical: true)
                                .mask(LinearGradient(colors: [.clear, .black],
                                                     startPoint: UnitPoint(x: 0.13, y: 0.5),
                                                     endPoint: UnitPoint(x: 0.46, y: 0.5)))
                                .frame(width: width, height: proxy.size.height, alignment: .bottomTrailing)
                                .clipped()
                                .mask(LinearGradient(colors: [.clear, .black], startPoint: .top,
                                                     endPoint: UnitPoint(x: 0.5, y: 0.13)))
                            greeting
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .frame(width: max(0, width * 0.56 - 20), alignment: .leading)
                                .padding(.leading, 20)
                        }
                    }
                }
        }
    }

    private var fullCover: some View {
        VStack(alignment: .leading, spacing: 0) {
            if typeSize.isAccessibilitySize {
                greeting.padding(.horizontal, 22).padding(.top, 12)
            }
            EditionLandscape()
                .overlay {
                    if !typeSize.isAccessibilitySize {
                        GeometryReader { proxy in
                            greeting
                                .lineLimit(1)
                                .minimumScaleFactor(0.55)
                                .frame(width: proxy.size.width * 0.68, height: proxy.size.height * 0.37,
                                       alignment: .leading)
                                .padding(.leading, 22)
                                .padding(.top, proxy.size.height * 0.05)
                        }
                    }
                }
        }
    }

    private var greeting: some View {
        let name = greetingName.trimmingCharacters(in: .whitespacesAndNewlines)
        let salutation = L10n.string(edition.period.greeting, language: language)
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: salutation + (name.isEmpty ? "." : ","))
            if !name.isEmpty {
                Text(verbatim: name + ".")
                    .italic()
                    .foregroundStyle(AppTheme.accent)
            }
        }
        .font(.custom("Georgia", size: daybook ? 29 : 42, relativeTo: .largeTitle))
        .tracking(daybook ? -1.2 : -1.7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: name.isEmpty ? salutation : "\(salutation), \(name)"))
    }
}
