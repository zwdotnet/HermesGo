import Foundation

/// Thread-safe cached date formatters (avoids allocating DateFormatter / ISO8601DateFormatter per row or redraw).
public enum SharedDateFormatters {
    private static let lock = NSLock()

    private static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let monthDaySlashFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM/dd"
        return f
    }()

    private static let monthDayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let monthDayChineseTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM'月'dd'日' HH:mm"
        return f
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func hhmm(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return hhmmFormatter.string(from: date)
    }

    public static func monthDaySlash(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return monthDaySlashFormatter.string(from: date)
    }

    public static func monthDayTime(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return monthDayTimeFormatter.string(from: date)
    }

    public static func monthDayChineseTime(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return monthDayChineseTimeFormatter.string(from: date)
    }

    public static func dayKey(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return dayKeyFormatter.string(from: date)
    }

    public static func parseISO8601(_ string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return isoFractionalFormatter.date(from: string) ?? isoBasicFormatter.date(from: string)
    }
}
