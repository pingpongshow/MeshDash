import Foundation

/// Builds the POSIX `TZ` string the firmware uses for its clock, such as
/// `EST5EDT,M3.2.0/2,M11.1.0/2`, from a time zone.
///
/// A zone that observes daylight saving time gets both names and the two
/// transition rules, worked out from the zone's coming transitions. A zone
/// that does not, or whose transitions follow no month-week-day rule, gets
/// its current name and offset alone.
func posixTimeZoneString(for zone: TimeZone, at date: Date = Date()) -> String {
    let fixed = posixName(zone.abbreviation(for: date), offset: zone.secondsFromGMT(for: date))
        + posixOffset(zone.secondsFromGMT(for: date))

    // Collect the next few transitions; two per year when the zone has DST.
    var transitions: [Date] = []
    var cursor = date
    while transitions.count < 8, let next = zone.nextDaylightSavingTimeTransition(after: cursor) {
        transitions.append(next)
        cursor = next
    }
    guard transitions.count >= 2 else { return fixed }

    // A moment just after each transition tells which period it begins.
    let starts = transitions.filter { zone.isDaylightSavingTime(for: $0.addingTimeInterval(60)) }
    let ends = transitions.filter { !zone.isDaylightSavingTime(for: $0.addingTimeInterval(60)) }
    guard let firstStart = starts.first, let firstEnd = ends.first,
          let startRule = posixTransitionRule(for: starts, in: zone),
          let endRule = posixTransitionRule(for: ends, in: zone) else { return fixed }

    let daylightMoment = firstStart.addingTimeInterval(60)
    let standardMoment = firstEnd.addingTimeInterval(60)
    let standardOffset = zone.secondsFromGMT(for: standardMoment)
    let daylightOffset = zone.secondsFromGMT(for: daylightMoment)
    guard standardOffset != daylightOffset else { return fixed }

    var result = posixName(zone.abbreviation(for: standardMoment), offset: standardOffset)
        + posixOffset(standardOffset)
        + posixName(zone.abbreviation(for: daylightMoment), offset: daylightOffset)
    // Daylight time is taken to be one hour ahead unless the string says otherwise.
    if daylightOffset != standardOffset + 3600 { result += posixOffset(daylightOffset) }
    return result + "," + startRule + "," + endRule
}

/// A zone name as POSIX accepts it: three or more letters as they are, and
/// anything else as the UTC offset in angle brackets, such as `<+0530>`.
func posixName(_ abbreviation: String?, offset: Int) -> String {
    if let abbreviation, abbreviation.count >= 3,
       abbreviation.unicodeScalars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") }) {
        return abbreviation
    }
    let magnitude = abs(offset)
    let hours = magnitude / 3600
    let minutes = magnitude % 3600 / 60
    let sign = offset < 0 ? "-" : "+"
    return minutes == 0
        ? String(format: "<%@%02d>", sign, hours)
        : String(format: "<%@%02d%02d>", sign, hours, minutes)
}

/// An offset from UTC written the POSIX way, which counts hours west of
/// Greenwich as positive: UTC-5 is `5`, and UTC+5:30 is `-5:30`.
func posixOffset(_ secondsEastOfGMT: Int) -> String {
    posixClock(-secondsEastOfGMT)
}

/// Seconds as `h`, `h:mm` or `h:mm:ss`, leaving out trailing zero parts.
private func posixClock(_ seconds: Int) -> String {
    let magnitude = abs(seconds)
    let hours = magnitude / 3600
    let minutes = magnitude % 3600 / 60
    let secs = magnitude % 60
    var text = (seconds < 0 ? "-" : "") + String(hours)
    if minutes != 0 || secs != 0 { text += String(format: ":%02d", minutes) }
    if secs != 0 { text += String(format: ":%02d", secs) }
    return text
}

/// The `M<month>.<week>.<weekday>/<time>` rule that produces the given
/// transitions, which are successive years' occurrences of the same change.
/// Nil when they do not fall in one month on one weekday at one time.
private func posixTransitionRule(for occurrences: [Date], in zone: TimeZone) -> String? {
    // A change at midnight on "the first Sunday on or after the 2nd" fits no
    // week of Sundays, but is the end of the first Saturday: try it both ways.
    posixTransitionRule(for: occurrences, in: zone, asEndOfPreviousDay: false)
        ?? posixTransitionRule(for: occurrences, in: zone, asEndOfPreviousDay: true)
}

private func posixTransitionRule(for occurrences: [Date], in zone: TimeZone,
                                 asEndOfPreviousDay: Bool) -> String? {
    struct Occurrence: Equatable {
        var month: Int
        var weekday: Int
        var secondsIntoDay: Int
    }
    var common: Occurrence?
    var ordinals: [Int] = []
    var allInLastWeek = true

    for instant in occurrences {
        // The rule is stated in the wall-clock time in force until the change.
        let offsetBefore = zone.secondsFromGMT(for: instant.addingTimeInterval(-1))
        guard let wallZone = TimeZone(secondsFromGMT: offsetBefore) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = wallZone
        let parts = calendar.dateComponents([.month, .day, .weekday, .hour, .minute, .second], from: instant)
        guard let month = parts.month, var day = parts.day, let weekday = parts.weekday,
              let hour = parts.hour, let minute = parts.minute, let second = parts.second,
              let daysInMonth = calendar.range(of: .day, in: .month, for: instant)?.count else { return nil }

        var occurrence = Occurrence(month: month, weekday: weekday - 1,
                                    secondsIntoDay: hour * 3600 + minute * 60 + second)
        if asEndOfPreviousDay {
            // Midnight read as 24:00 on the day before, within the same month.
            guard occurrence.secondsIntoDay == 0, day > 1 else { return nil }
            day -= 1
            occurrence.weekday = (occurrence.weekday + 6) % 7
            occurrence.secondsIntoDay = 86_400
        }
        if let common, common != occurrence { return nil }
        common = occurrence
        ordinals.append((day - 1) / 7 + 1)
        if day + 7 <= daysInMonth { allInLastWeek = false }
    }
    guard let common, let firstOrdinal = ordinals.first else { return nil }

    // Week 5 means "the last one in the month". A single year cannot tell
    // "last" from "fourth", so that is decided across all the years seen.
    let week: Int
    if allInLastWeek {
        week = 5
    } else if ordinals.allSatisfy({ $0 == firstOrdinal }) {
        week = firstOrdinal
    } else {
        return nil
    }
    return "M\(common.month).\(week).\(common.weekday)/\(posixClock(common.secondsIntoDay))"
}
