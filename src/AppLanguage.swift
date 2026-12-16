import Foundation

enum AppLanguage: String, CaseIterable {
    case english = "en"
    case chinese = "zh-Hans"

    private static let preference = "workbench.language"

    static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: preference) ?? "") ?? .english
    }

    var title: String {
        switch self {
        case .english: return "English"
        case .chinese: return "简体中文"
        }
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.preference)
    }

    private static let phrases: [String: String] = {
        guard let url = Bundle.main.url(forResource: "Localizable", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return entries
    }()

    func translation(for key: String) -> String {
        self == .english ? Self.phrases[key] ?? key : key
    }
}

struct AppPhrase: ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var values: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            values.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) { key += literal }

        mutating func appendInterpolation<T>(_ value: T) {
            key += "{\(values.count)}"
            values.append(String(describing: value))
        }
    }

    let key: String
    let values: [String]

    init(stringLiteral value: String) {
        key = value
        values = []
    }

    init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        values = stringInterpolation.values
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)

    func resolve(in language: AppLanguage) -> String {
        var result = language.translation(for: key)
        guard !values.isEmpty else { return result }
        let matches = Self.placeholder.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result),
                  let indexRange = Range(match.range(at: 1), in: result),
                  let index = Int(result[indexRange]), values.indices.contains(index) else { continue }
            result.replaceSubrange(range, with: values[index])
        }
        return result
    }
}

func L(_ phrase: AppPhrase) -> String {
    phrase.resolve(in: .current)
}
