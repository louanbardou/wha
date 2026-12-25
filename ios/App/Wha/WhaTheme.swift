import CoreText
import SwiftUI
import UIKit

/// Colours, font and shared pieces.
enum Wha {
    static let background = Color(hex: 0x060B18)
    static let black = Color.black
    static let text = Color(hex: 0xEEF2FA)
    static let body = Color(hex: 0xC9D4EA)
    static let muted = Color(hex: 0x9FB0D0)
    static let accent = Color(hex: 0x8FB4FF)
    static let onAccent = Color(hex: 0x0A1530)
    static let card = Color(hex: 0x0D1A36)
    static let tile = Color(hex: 0x142447)
    static let line = Color(hex: 0x1D2B4D)
    static let bar = Color(hex: 0x2B4478)
    static let danger = Color(hex: 0xC93C45)
    static let flame = Color(hex: 0xFFB36B)

    static func font(_ size: CGFloat, _ weight: CGFloat = 400, relativeTo style: UIFont.TextStyle = .body) -> Font {
        // iOS draws light text on a dark background thinner than a browser does.
        let weight = weight < 600 ? weight + 50 : weight
        let variation = UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        let descriptor = UIFontDescriptor(fontAttributes: [.family: "Figtree", variation: [0x77676874: weight]]) // "wght"
        return Font(UIFontMetrics(forTextStyle: style).scaledFont(for: UIFont(descriptor: descriptor, size: size)))
    }
}

/// Page title: 32 pt, tightened.
struct WhaTitle: View {
    let text: String
    var size: CGFloat = 34
    var body: some View {
        Text(text).font(Wha.font(size, 500, relativeTo: .largeTitle)).tracking(-size * 0.035)
            .foregroundStyle(Wha.text).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WhaPrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Wha.font(17, 600)).foregroundStyle(Wha.onAccent)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Wha.accent, in: RoundedRectangle(cornerRadius: 12))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.8 : 1)
    }
}

struct WhaOutlineStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Wha.font(17)).foregroundStyle(Wha.text)
            .frame(maxWidth: .infinity, minHeight: 52)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Wha.line))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Discreet link under a button ("I already have an account").
struct WhaQuietButton: View {
    let title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(Wha.font(15)).foregroundStyle(Wha.muted)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct WhaBack: View {
    var title = "Back"
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("‹ " + title).font(Wha.font(16)).foregroundStyle(Wha.accent).lineLimit(1)
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("back")
    }
}

/// A page: margins, title under the back link, content that scrolls if the screen is small.
struct WhaPage<Content: View, Footer: View>: View {
    var background = Wha.background
    var back: String?
    var step: String?
    var onBack: () -> Void = {}
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if back != nil || step != nil {
                HStack {
                    if let back { WhaBack(title: back, action: onBack) }
                    Spacer()
                    if let step { Text(step).font(Wha.font(14)).foregroundStyle(Wha.muted) }
                }
                .padding(.bottom, 12)
            }
            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { content }
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .topLeading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
            VStack(spacing: 10) { footer }.padding(.top, 8)
        }
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .whaScreen(background)
    }
}

extension View {
    /// Full-screen background and hidden navigation bar.
    func whaScreen(_ background: Color = Wha.background) -> some View {
        self.foregroundStyle(Wha.text)
            .background(background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
    }

    func whaCard(radius: CGFloat = 24) -> some View {
        background(Wha.card, in: RoundedRectangle(cornerRadius: radius))
    }
}

struct WhaDivider: View {
    var inset: CGFloat = 18
    var body: some View { Wha.line.frame(height: 1).padding(.horizontal, inset) }
}

struct WhaField: View {
    let label: String
    @Binding var text: String
    var placeholder = ""
    var secure = false
    var id: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(Wha.font(14)).foregroundStyle(Wha.muted)
            Group {
                if secure { SecureField("", text: $text, prompt: prompt) } else { TextField("", text: $text, prompt: prompt) }
            }
            .font(Wha.font(17)).foregroundStyle(Wha.text).tint(Wha.accent)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .padding(.horizontal, 16).frame(minHeight: 52)
            .background(Wha.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Wha.line))
            .accessibilityLabel(label).accessibilityIdentifier(id)
        }
    }

    private var prompt: Text? { placeholder.isEmpty ? nil : Text(placeholder).foregroundColor(Wha.muted) }
}

/// The braided band, drawn (placeholder art).
struct BandImage: View {
    var width: CGFloat
    var height: CGFloat
    var dimmed = false

    var body: some View {
        let thickness = min(width, height) * 0.14
        ZStack {
            Ellipse().stroke(Wha.accent.opacity(0.3), lineWidth: thickness)
            Ellipse().stroke(Wha.accent.opacity(0.8), style: StrokeStyle(lineWidth: thickness, dash: [thickness * 0.4, thickness * 0.4]))
        }
        .padding(thickness / 2)
        .frame(width: width, height: height)
        .opacity(dimmed ? 0.55 : 1)
        .accessibilityElement()
        .accessibilityLabel("Your wha. band, braided navy nylon")
        .accessibilityAddTraits(.isImage)
    }
}

/// Short message at the bottom of the screen.
struct WhaToast: View {
    let text: String
    var action: String?
    var perform: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            if action == nil { Image(systemName: "checkmark").foregroundStyle(Wha.accent) }
            Text(text).font(Wha.font(16)).foregroundStyle(Wha.text).lineLimit(2)
            Spacer(minLength: 0)
            if let action {
                Button(action: perform) { Text(action).font(Wha.font(15, 600)).foregroundStyle(Wha.accent).frame(minHeight: 44) }
                    .accessibilityIdentifier("toastAction")
            }
        }
        .padding(.horizontal, 18).frame(minHeight: 52)
        .background(Wha.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Wha.line))
        .accessibilityElement(children: .contain).accessibilityIdentifier("toast")
    }
}

/// Confirmation sheet: keeping is the highlighted choice.
struct WhaConfirm: View {
    let title: String
    let message: String
    let keep: String
    let destroy: String
    var busy = false
    var error: String?
    var onKeep: () -> Void
    var onDestroy: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.65).ignoresSafeArea().onTapGesture { if !busy { onKeep() } }
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(Wha.font(20, 600)).foregroundStyle(Wha.text).accessibilityAddTraits(.isHeader)
                Text(message).font(Wha.font(15)).lineSpacing(3).foregroundStyle(Wha.muted).fixedSize(horizontal: false, vertical: true)
                if let error { Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame) }
                Button(keep, action: onKeep).buttonStyle(WhaPrimaryStyle()).disabled(busy)
                Button(action: onDestroy) { if busy { ProgressView().tint(Wha.text) } else { Text(destroy) } }
                    .buttonStyle(WhaOutlineStyle()).disabled(busy).accessibilityIdentifier("confirmDestroy")
            }
            .padding(20).whaCard(radius: 28)
            .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(Wha.line))
            .padding(10)
        }
    }
}
