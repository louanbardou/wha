import SwiftUI

/// Colours sampled from the design mockups. Sizes are in points (the mockups are 390 pt wide).
enum Theme {
    static let background = Color(hex: 0x060B18)
    static let card = Color(hex: 0x0D1A36)
    static let text = Color(hex: 0xEEF2FA)
    static let textSoft = Color(hex: 0xC9D4EA)
    static let textMuted = Color(hex: 0x9FB0D0)
    static let placeholder = Color(hex: 0x6E7FA3)
    static let accent = Color(hex: 0x8FB4FF)
    static let blue = Color(hex: 0x1F5FBF)
    static let green = Color(hex: 0x35D07A)
    static let orange = Color(hex: 0xF5A524)
    static let red = Color(hex: 0xB42330)
    /// Brighter red, for thin shapes and small text on dark backgrounds.
    static let redBright = Color(hex: 0xFF5A64)
    static let track = Color(hex: 0x2B4478)
    static let rowDivider = Color(hex: 0x1D2B4D)
    static let line = Color(hex: 0x1D2B4D)
    static let inputBorder = Color(hex: 0x2B4478)

    static let margin: CGFloat = 20
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255,
                  green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The mockup's exact size at the default text size, still following Dynamic Type.
private struct ScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func textStyle(_ size: CGFloat, _ weight: Font.Weight = .regular, _ color: Color = Theme.text) -> some View {
        modifier(ScaledFont(size: size, weight: weight)).foregroundStyle(color)
    }

    func card(radius: CGFloat = 20) -> some View {
        background(Theme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// Dark grouped lists for the screens reached from Settings.
    func darkList(title: String) -> some View {
        scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbarBackground(Theme.background, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { RecordingIndicator(compact: true) } }
    }
}

/// Large title with the status dot at the top right.
struct ScreenHeader: View {
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .textStyle(32, .bold)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            RecordingIndicator()
        }
        .frame(minHeight: 40)
        .padding(.horizontal, Theme.margin)
        .padding(.top, 4)
    }
}

/// Full-width capsule button.
struct CapsuleButtonStyle: ButtonStyle {
    var fill: Color
    var height: CGFloat = 56
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(17, .bold, enabled ? .white : Theme.placeholder)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(enabled ? fill : Theme.card, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

/// Honest placeholder for features that have no data source yet.
struct EmptyStateCard: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).textStyle(16, .bold)
            Text(detail).textStyle(14.5, .regular, Theme.textSoft).lineSpacing(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .card()
        .accessibilityElement(children: .combine)
    }
}

func formatDuration(_ seconds: Double) -> String {
    if seconds < 60 { return String(format: "%.1f s", seconds) }
    let total = Int(seconds)
    return total >= 3600
        ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        : String(format: "%d:%02d", total / 60, total % 60)
}

/// 24-hour clock and English month names, as in the mockups, whatever the phone's language.
enum Formats {
    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    static let time = formatter("HH:mm")
    static let day = formatter("MMM d")
    static let dateTime = formatter("MMM d, yyyy 'at' HH:mm:ss")

    static func dayTitle(_ date: Date, today: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: today) { return "Today · \(day.string(from: date))" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday · \(day.string(from: date))"
        }
        return day.string(from: date)
    }
}
