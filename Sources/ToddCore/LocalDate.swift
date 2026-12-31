import Foundation

/// 時刻とタイムゾーンを持たない日付。`YYYY-MM-DD` で表す。
public struct LocalDate: Hashable, Comparable, Codable, RawRepresentable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    public init?(rawValue: String) { self.init(rawValue) }
    public var rawValue: String { description }

    public init?(_ string: String) {
        guard let match = string.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})/),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3)
        else { return nil }
        let components = DateComponents(year: year, month: month, day: day)
        guard components.isValidDate(in: Self.calendar) else { return nil }
        self.init(year: year, month: month, day: day)
    }

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public func adding(days: Int) -> LocalDate {
        let start = Self.calendar.date(from: DateComponents(year: year, month: month, day: day))!
        let moved = Self.calendar.date(byAdding: .day, value: days, to: start)!
        let components = Self.calendar.dateComponents([.year, .month, .day], from: moved)
        return LocalDate(year: components.year!, month: components.month!, day: components.day!)
    }

    public var description: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func < (lhs: LocalDate, rhs: LocalDate) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }
}

/// 日付の切り替え時刻を考慮して、日時がどの日に属するかを決める。
public struct DayBoundary: Sendable {
    public let startHour: Int
    public let timeZone: TimeZone

    public init(startHour: Int, timeZone: TimeZone = .current) {
        self.startHour = startHour
        self.timeZone = timeZone
    }

    public func day(of date: Date) -> LocalDate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // 時刻を引き算すると夏時間の切り替え日にずれるため、時の値で判断する。
        let components = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let day = LocalDate(year: components.year!, month: components.month!, day: components.day!)
        return components.hour! < startHour ? day.adding(days: -1) : day
    }
}

/// frontmatterに書く日時の形式。
enum Timestamp {
    static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
        date.formatted(style(timeZone))
    }

    /// ログの表に書く形式。読む場所の現地時間で、分まで書く。
    static func log(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d", parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!)
    }

    static func parse(_ string: String) -> Date? {
        if let date = try? Date(string, strategy: style(.gmt)) { return date }
        return try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private static func style(_ timeZone: TimeZone) -> Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone)
    }
}
