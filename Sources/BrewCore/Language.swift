import Foundation
import os

public enum AppLanguage: String, CaseIterable, Codable, Sendable {
    case system, chinese, english

    public func resolved(using languages: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard self == .system else { return self }
        for identifier in languages {
            switch Locale.Language(identifier: identifier).languageCode?.identifier {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }

    public var locale: Locale {
        Locale(identifier: resolved() == .chinese ? "zh-Hans" : "en")
    }

    // Views and background work share one app language. Never change macOS language defaults.
    private static let active = OSAllocatedUnfairLock(initialState: AppLanguage.system.resolved())
    public func apply() {
        let selected = resolved()
        Self.active.withLock { $0 = selected }
    }
    static var current: AppLanguage { active.withLock { $0 } }
}

public func tr(_ chinese: @autoclosure () -> String, _ english: @autoclosure () -> String) -> String {
    AppLanguage.current == .chinese ? chinese() : english()
}
