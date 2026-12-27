// SPDX-License-Identifier: MIT

import Foundation

/// dm: 的自然日边界由本地时区决定。结束边界取下一天/月/年的起点，兼容夏令时。
enum FileSearchDate {
    static func range(_ expression: Substring, now: Date = Date(), calendar: Calendar = .current) -> Range<Double>? {
        let parts = expression.components(separatedBy: "..")
        if parts.count == 2 {
            guard let from = period(parts[0], now: now, calendar: calendar),
                  let to = period(parts[1], now: now, calendar: calendar), from.start < to.end else { return nil }
            return from.start.timeIntervalSince1970..<to.end.timeIntervalSince1970
        }
        guard parts.count == 1 else { return nil }
        let op = [">=", "<=", ">", "<", "="].first { expression.hasPrefix($0) } ?? ""
        let text = String(expression.dropFirst(op.count))
        if let interval = period(text, now: now, calendar: calendar) {
            let start = interval.start.timeIntervalSince1970, end = interval.end.timeIntervalSince1970
            switch op {
            case ">=": return start..<Double.infinity
            case ">": return end..<Double.infinity
            case "<=": return -Double.infinity..<end
            case "<": return -Double.infinity..<start
            default: return start..<end
            }
        }
        guard op.isEmpty, let unit = text.last, let n = Int(text.dropLast()), n > 0 else { return nil }
        let component: Calendar.Component
        switch unit {
        case "d" where n <= 36_500: component = .day
        case "w" where n <= 5_200: component = .weekOfYear
        case "m" where n <= 1_200: component = .month
        case "y" where n <= 100: component = .year
        default: return nil
        }
        guard let from = calendar.date(byAdding: component, value: -n, to: now) else { return nil }
        return from.timeIntervalSince1970..<Double.infinity
    }

    private static func period(_ text: String, now: Date, calendar: Calendar) -> DateInterval? {
        switch text {
        case "today": return calendar.dateInterval(of: .day, for: now)
        case "yesterday":
            return calendar.date(byAdding: .day, value: -1, to: now).flatMap { calendar.dateInterval(of: .day, for: $0) }
        case "thisweek": return calendar.dateInterval(of: .weekOfYear, for: now)
        case "thismonth": return calendar.dateInterval(of: .month, for: now)
        case "thisyear": return calendar.dateInterval(of: .year, for: now)
        default: break
        }
        let fields = text.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count), fields[0].count == 4,
              fields.dropFirst().allSatisfy({ $0.count == 2 }),
              fields.allSatisfy({ $0.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }),
              let year = Int(fields[0]), year > 0 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let month = fields.count >= 2 ? Int(fields[1]) : 1
        let day = fields.count == 3 ? Int(fields[2]) : 1
        let date = DateComponents(year: year, month: month, day: day)
        guard date.isValidDate(in: gregorian), let from = gregorian.date(from: date) else { return nil }
        let unit: Calendar.Component = fields.count == 3 ? .day : fields.count == 2 ? .month : .year
        return gregorian.dateInterval(of: unit, for: from)
    }
}
