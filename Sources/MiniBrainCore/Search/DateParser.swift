import Foundation

/// A span of time: [start, end). A day, a month, a year or a relative range.
public struct DateRange: Equatable, Sendable {
    public var start: Date
    public var end: Date
}

/// Lenient date reader for search. Accepts:
///
///     2026-11-02  2026/11/02  2026.11.02          (year first)
///     2-Nov-2026  2 Nov 2026  2 November, 2026    (day, month name, year)
///     Nov 2 2026  November 2, 2026                (month name, day, year)
///     02/11/2026  2.11.26                         (numeric: day/month by locale,
///                                                  unless one part is > 12)
///     2 Nov  Nov 2                                (this year)
///     Nov 2026  2026-11                           (whole month)
///     2026                                        (whole year)
///     today  yesterday  tomorrow
///     3 days ago  2 weeks ago  1 month ago  1 year ago
///     this week|month|year   last week|month|year
public struct DateParser: Sendable {
    public var calendar: Calendar
    /// Numeric dates like 02/11/2026: day first (India, UK) or month first (US).
    public var dayFirst: Bool
    public var now: @Sendable () -> Date

    public init(calendar: Calendar, dayFirst: Bool = DateParser.localeIsDayFirst(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.calendar = calendar
        self.dayFirst = dayFirst
        self.now = now
    }

    public static func localeIsDayFirst(_ locale: Locale = .current) -> Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "dMy", options: 0, locale: locale) ?? "d/M/y"
        guard let d = format.firstIndex(of: "d"), let m = format.firstIndex(of: "M") else { return true }
        return d < m
    }

    static let months: [String: Int] = {
        var map: [String: Int] = [:]
        let names = ["january", "february", "march", "april", "may", "june", "july",
                     "august", "september", "october", "november", "december"]
        for (i, name) in names.enumerated() {
            map[name] = i + 1
            map[String(name.prefix(3))] = i + 1
        }
        map["sept"] = 9
        return map
    }()

    /// Parses `text`, or returns nil when it isn't a date.
    public func range(_ text: String) -> DateRange? {
        let raw = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let relative = relative(raw) { return relative }
        let parts = raw.split(whereSeparator: { " -/.,".contains($0) }).map(String.init)
        guard (1...3).contains(parts.count) else { return nil }
        let nums = parts.map { Int($0) }
        let monthAt = parts.firstIndex { Self.months[$0] != nil }
        let thisYear = calendar.component(.year, from: now())

        func year(_ y: Int, digits: Int) -> Int { digits <= 2 ? 2000 + y : y }

        switch parts.count {
        case 3:
            if let m = monthAt {
                let month = Self.months[parts[m]]!
                let others = [0, 1, 2].filter { $0 != m }
                guard let a = nums[others[0]], let b = nums[others[1]] else { return nil }
                if m == 0 { return day(year(b, digits: parts[others[1]].count), month, a) }         // Nov 2 2026
                if m == 1 {
                    if parts[0].count == 4 { return day(a, month, b) }                              // 2026 Nov 2
                    return day(year(b, digits: parts[2].count), month, a)                          // 2 Nov 2026
                }
                return nil
            }
            guard let a = nums[0], let b = nums[1], let c = nums[2] else { return nil }
            if parts[0].count == 4 { return day(a, b, c) }                                          // 2026-11-02
            let y = year(c, digits: parts[2].count)
            if a > 12 { return day(y, b, a) }
            if b > 12 { return day(y, a, b) }
            return dayFirst ? day(y, b, a) : day(y, a, b)
        case 2:
            if let m = monthAt {
                let month = Self.months[parts[m]]!
                guard let n = nums[m == 0 ? 1 : 0] else { return nil }
                let digits = parts[m == 0 ? 1 : 0].count
                if digits == 4 { return monthRange(n, month) }                                     // Nov 2026
                return day(thisYear, month, n)                                                      // 2 Nov / Nov 2
            }
            guard let a = nums[0], let b = nums[1] else { return nil }
            if parts[0].count == 4 { return monthRange(a, b) }                                      // 2026-11
            return nil
        default:
            if let month = Self.months[parts[0]] { return monthRange(thisYear, month) }             // November
            if parts[0].count == 4, let y = nums[0] { return yearRange(y) }                         // 2026
            if parts[0].count == 8, let n = nums[0] { return day(n / 10000, n / 100 % 100, n % 100) } // 20261102
            return nil
        }
    }

    func day(_ y: Int, _ m: Int, _ d: Int) -> DateRange? {
        let comps = DateComponents(year: y, month: m, day: d)
        guard comps.isValidDate(in: calendar), let start = calendar.date(from: comps),
              let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return DateRange(start: start, end: end)
    }

    func monthRange(_ y: Int, _ m: Int) -> DateRange? {
        guard (1...12).contains(m), let start = calendar.date(from: DateComponents(year: y, month: m, day: 1)),
              let end = calendar.date(byAdding: .month, value: 1, to: start) else { return nil }
        return DateRange(start: start, end: end)
    }

    func yearRange(_ y: Int) -> DateRange? {
        guard (1900...2200).contains(y), let start = calendar.date(from: DateComponents(year: y, month: 1, day: 1)),
              let end = calendar.date(byAdding: .year, value: 1, to: start) else { return nil }
        return DateRange(start: start, end: end)
    }

    func relative(_ raw: String) -> DateRange? {
        let today = calendar.startOfDay(for: now())
        func days(_ offset: Int) -> DateRange? {
            guard let start = calendar.date(byAdding: .day, value: offset, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return DateRange(start: start, end: end)
        }
        switch raw {
        case "today": return days(0)
        case "yesterday": return days(-1)
        case "tomorrow": return days(1)
        default: break
        }
        let words = raw.split(separator: " ").map(String.init)
        let units: [String: Calendar.Component] = ["day": .day, "week": .weekOfYear, "month": .month, "year": .year]
        func unit(_ word: String) -> Calendar.Component? { units[word.hasSuffix("s") ? String(word.dropLast()) : word] }
        // "3 days ago": that day (for days) / that point onwards in day steps
        if words.count == 3, words[2] == "ago", let n = Int(words[0]), let u = unit(words[1]) {
            guard let start = calendar.date(byAdding: u, value: -n, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return DateRange(start: start, end: end)
        }
        // "this week" / "last month" …
        if words.count == 2, ["this", "last"].contains(words[0]), let u = unit(words[1]), u != .day,
           let current = calendar.dateInterval(of: u, for: today) {
            if words[0] == "this" { return DateRange(start: current.start, end: current.end) }
            guard let start = calendar.date(byAdding: u, value: -1, to: current.start) else { return nil }
            return DateRange(start: start, end: current.start)
        }
        return nil
    }
}
