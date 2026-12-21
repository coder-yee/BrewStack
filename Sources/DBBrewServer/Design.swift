import SwiftUI
import BrewCore

enum SectionID: String, CaseIterable, Identifiable {
    case database = "数据库", http = "HTTP 服务", php = "PHP 管理器"
    var id: Self { self }
    var title: String {
        switch self {
        case .database: return tr(rawValue, "Databases")
        case .http: return tr(rawValue, "HTTP Services")
        case .php: return tr(rawValue, "PHP Manager")
        }
    }
    var glyph: String {
        switch self {
        case .database: return "cylinder.split.1x2"
        case .http: return "globe"
        case .php: return "chevron.left.forwardslash.chevron.right"
        }
    }
    var action: String {
        switch self {
        case .database: return tr("添加数据库", "Add Database")
        case .http: return tr("添加服务", "Add Service")
        case .php: return tr("安装 PHP", "Install PHP")
        }
    }
    var engine: Engine {
        switch self {
        case .database: return .mysql
        case .http: return .nginx
        case .php: return .php
        }
    }
    func matches(_ engine: Engine) -> Bool {
        switch self {
        case .database: return engine.isDatabase
        case .http: return engine == .nginx
        case .php: return engine == .php
        }
    }
}

// One type scale shared by windows, editors, menus and logs.
extension Font {
    static let uiTitle = Font.system(size: 18, weight: .semibold)
    static let uiBody = Font.system(size: 13)
    static let uiSmall = Font.system(size: 12)
}

extension Color {
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let page = adaptive(0xFFFFFF, 0x1A1C20)
    static let rail = adaptive(0xF4F6F9, 0x141619)
    static let panel = adaptive(0xF8F9FB, 0x202328)
    static let input = adaptive(0xFFFFFF, 0x15171B)
    static let ink = adaptive(0x19212E, 0xEDF0F5)
    static let muted = adaptive(0x596578, 0xABB3C1)
    static let rule = adaptive(0xE4E8EF, 0x31353C)
    static let outline = adaptive(0xCDD3DD, 0x444953)
    static let brew = adaptive(0x2455C5, 0x8DB3FF)
    static let cta = adaptive(0x255BCD, 0x3265D2)
    static let selection = adaptive(0xE4EBFB, 0x222E45)
    static let good = adaptive(0x087047, 0x60D6A3)
    static let warning = adaptive(0xB22B25, 0xFF938B)
    static let faint = adaptive(0xEFF2F7, 0x2C3036)
}

struct Rule: View {
    var body: some View { Rectangle().fill(Color.rule).frame(height: 1).accessibilityHidden(true) }
}

struct ControlButton: ButtonStyle {
    var primary = false
    var iconOnly = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, primary: primary, iconOnly: iconOnly, pressed: configuration.isPressed)
            .opacity(enabled ? 1 : 0.47)
    }

    struct Face<Label: View>: View {
        let label: Label
        let primary: Bool
        let iconOnly: Bool
        let pressed: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
            label.font(.uiBody.weight(.medium))
                .foregroundStyle(primary ? Color.white : Color.ink)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, iconOnly ? 0 : 12)
                .frame(minWidth: iconOnly ? 30 : 62, minHeight: 30)
                .background(primary ? Color.cta : Color.panel, in: shape)
                .overlay(shape.strokeBorder(primary ? Color.clear : Color.outline, lineWidth: 1))
                .overlay(shape.fill((primary ? Color.white : Color.primary)
                    .opacity(pressed ? 0.14 : hover && enabled ? 0.065 : 0)))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}

struct MiniButton: View {
    let icon: String
    let hint: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.uiBody.weight(.medium))
        }
        .buttonStyle(ControlButton(iconOnly: true)).help(hint).accessibilityLabel(hint)
    }
}

struct BrewMark: View {
    var body: some View {
        Image(systemName: "square.3.layers.3d")
            .resizable().scaledToFit().fontWeight(.semibold)
            .frame(width: 25, height: 25).foregroundStyle(Color.brew).accessibilityHidden(true)
    }
}

struct FieldRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.uiBody).foregroundStyle(Color.muted)
                .lineLimit(1).minimumScaleFactor(0.9).frame(width: 80, alignment: .leading)
            content().frame(maxWidth: .infinity)
        }.frame(minHeight: 32)
    }
}

extension View {
    func fieldFrame(focused: Bool = false) -> some View {
        self.font(.uiBody).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 32)
            .background(Color.input, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? Color.brew : Color.outline, lineWidth: focused ? 1.5 : 1))
            .contentShape(Rectangle())
    }
}

struct ValueField: View {
    let label: String
    @Binding var value: String
    var placeholder = ""
    var prefix = ""
    var suffix = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 8) {
            if !prefix.isEmpty {
                Text(prefix).font(.uiSmall).foregroundStyle(Color.muted).fixedSize()
                Rectangle().fill(Color.outline).frame(width: 1, height: 14)
            }
            TextField(label, text: $value, prompt: Text(placeholder).foregroundColor(.muted)).labelsHidden()
                .focused($focused).textFieldStyle(.plain).autocorrectionDisabled().monospacedDigit()
                .accessibilityLabel(label)
            if !suffix.isEmpty { Text(suffix).font(.uiSmall).foregroundStyle(Color.muted) }
        }.fieldFrame(focused: focused).onTapGesture { focused = true }
    }
}

struct ChoiceLabel: View {
    let title: String
    var detail: String = ""
    var body: some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.ink)
            Spacer(minLength: 0)
            if !detail.isEmpty { Text(detail).font(.uiSmall).foregroundStyle(Color.muted) }
            Image(systemName: "chevron.down").font(.uiSmall).foregroundStyle(Color.muted)
        }.fieldFrame()
    }
}

extension Engine {
    var color: Color {
        switch self {
        case .mysql: return .adaptive(0x07779C, 0x51BCDB)
        case .mariadb: return .adaptive(0x395775, 0x8FB1CB)
        case .postgresql: return .adaptive(0x315E9B, 0x80A8EF)
        case .redis: return .adaptive(0xD7392A, 0xFA766C)
        case .mongodb: return .adaptive(0x10824A, 0x52C97D)
        case .memcached: return .adaptive(0x087979, 0x54C8C0)
        case .nginx: return .adaptive(0x098350, 0x4FC188)
        case .php: return .adaptive(0x525CA3, 0xA4ABF5)
        }
    }
}

// Small vector marks keep the app self-contained at every backing scale.
struct Mark: View {
    let engine: Engine
    var body: some View {
        ZStack {
            Group {
                switch engine {
                case .memcached:
                    Image(systemName: "memorychip.fill").font(.uiTitle)
                case .redis:
                    ZStack {
                        ForEach(0..<3) { index in
                            RoundedRectangle(cornerRadius: 1.7).frame(width: 16, height: 16)
                                .rotationEffect(.degrees(45)).scaleEffect(x: 1, y: 0.49)
                                .offset(y: CGFloat(1 - index) * 4.5).opacity(0.65 + 0.17 * Double(index))
                        }
                    }
                case .mongodb:
                    Path { p in
                        p.move(to: CGPoint(x: 12, y: 0))
                        p.addCurve(to: CGPoint(x: 12, y: 22), control1: CGPoint(x: -2, y: 16), control2: CGPoint(x: 10, y: 20))
                        p.addCurve(to: CGPoint(x: 12, y: 0), control1: CGPoint(x: 24, y: 14), control2: CGPoint(x: 16, y: 6))
                    }.overlay(Rectangle().fill(.white.opacity(0.7)).frame(width: 1, height: 14).offset(y: 5))
                case .mysql:
                    Path { p in
                        p.move(to: .init(x: 1, y: 13))
                        p.addCurve(to: .init(x: 10, y: 6), control1: .init(x: 4, y: 11), control2: .init(x: 4, y: 7))
                        p.addQuadCurve(to: .init(x: 16, y: 3), control: .init(x: 12, y: 3))
                        p.addLine(to: .init(x: 15, y: 6))
                        p.addQuadCurve(to: .init(x: 21, y: 17), control: .init(x: 21, y: 9))
                        p.addLine(to: .init(x: 24, y: 21))
                        p.addLine(to: .init(x: 20, y: 20))
                        p.addLine(to: .init(x: 16, y: 22))
                        p.addLine(to: .init(x: 19, y: 17))
                        p.addQuadCurve(to: .init(x: 12, y: 12), control: .init(x: 16, y: 12))
                        p.addLine(to: .init(x: 9, y: 16))
                        p.addLine(to: .init(x: 9, y: 12))
                        p.closeSubpath()
                    }.overlay(Circle().fill(.white).frame(width: 2, height: 2).offset(x: -5, y: -2))
                case .mariadb:
                    Image(systemName: "water.waves").font(.uiTitle)
                case .postgresql:
                    Image(systemName: "cylinder.split.1x2.fill").font(.uiTitle)
                case .nginx:
                    Image(systemName: "hexagon.fill").font(.uiTitle)
                        .overlay(Text("N").foregroundStyle(.white).font(.uiBody.weight(.heavy)))
                case .php:
                    Text("php").font(.uiBody.bold()).italic().fixedSize()
                }
            }.foregroundStyle(engine.color).frame(width: 24, height: 24)
        }.frame(width: 28, height: 28).accessibilityHidden(true)
    }
}

enum ServiceColumns {
    static let gap: CGFloat = 12
    static let version: CGFloat = 90
    static let port: CGFloat = 100
    static let status: CGFloat = 86
    static let height: CGFloat = 62
    static func actions(_ web: Bool) -> CGFloat { web ? 146 : 118 }
}

/// Shared by database servers, HTTP services and individual sites.
struct RunButton: View {
    let running: Bool
    let needsInstall: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: running ? "stop.fill" : needsInstall ? "arrow.down" : "play.fill")
                    .resizable().scaledToFit().frame(width: 10, height: 10)
                    .foregroundStyle(running ? Color.muted : Color.brew)
                Text(running ? tr("停止", "Stop") : needsInstall ? tr("安装", "Install") : tr("启动", "Start"))
            }
        }.buttonStyle(ControlButton())
    }
}

struct Status: View {
    let running: Bool
    let label: String
    init(running: Bool, installed: Bool) {
        self.running = running
        label = running ? tr("运行中", "Running") : installed ? tr("已停止", "Stopped") : tr("未安装", "Not installed")
    }
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(running ? Color.good : Color.muted.opacity(0.6)).frame(width: 7, height: 7)
            Text(label).lineLimit(1).minimumScaleFactor(0.9)
                .foregroundStyle(running ? Color.good : Color.muted)
                .font(.uiSmall.weight(.medium))
        }
    }
}

/// A plain trigger preserves the form's field layout on macOS 13, where Menu
/// otherwise replaces its label with an AppKit title and icon.
struct ChoiceField: View {
    let label: String
    let choices: [String]
    let index: Int?
    var detail = ""
    let choose: (Int) -> Void
    @State private var open = false
    @State private var hover: Int?

    var body: some View {
        let value = index.flatMap { choices.indices.contains($0) ? choices[$0] : nil } ?? tr("选择版本", "Choose a version")
        Button { open = true } label: {
            ChoiceLabel(title: value, detail: detail)
        }.buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(value)
            .popover(isPresented: $open) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices.indices, id: \.self) { i in
                            Button {
                                open = false
                                choose(i)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark").font(.uiSmall.bold())
                                        .foregroundStyle(Color.brew).opacity(index == i ? 1 : 0)
                                    Text(choices[i]).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                }.padding(.horizontal, 12).frame(height: 32)
                                    .background(hover == i ? Color.faint : index == i ? Color.selection : Color.clear)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).onHover { over in hover = over ? i : nil }
                        }
                    }.padding(.vertical, 4)
                }.frame(width: 264, height: CGFloat(min(choices.count, 8) * 32 + 8))
                    .font(.uiBody).foregroundStyle(Color.ink).background(Color.page)
            }
    }
}
