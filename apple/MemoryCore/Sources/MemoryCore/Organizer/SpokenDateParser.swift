import Foundation

/// A date or time the speaker said, resolved against "now".
public struct SpokenDate: Equatable, Sendable {
    public var date: Date
    /// `false` when only a day was said ("tomorrow", "kal"); `date` is then the start of that day.
    public var hasTime: Bool
    /// Indices of the tokens that expressed the date (so organizers can drop them from titles).
    public var tokenIndices: [Int]
    /// Unicode-scalar ranges in the parsed text that expressed the date.
    public var ranges: [Range<Int>]
}

/// Deterministic on-device parser for spoken dates in English and Hinglish (Roman + Devanagari).
///
/// Rules (documented in `docs/product-spec.md`, Items and reminders):
/// - "next Monday" / "agle somvar" and a bare weekday mean the coming one (never today).
/// - A bare hour 1–7 means PM, 8–11 means AM, 12 means noon; day parts (morning/subah, evening/shaam…)
///   override that.
/// - A time with no day that has already passed today moves to tomorrow.
/// - "kal" is read as tomorrow, because captures are about things to do.
public struct SpokenDateParser: Sendable {
    public var now: Date
    public var calendar: Calendar

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    public func parse(_ text: String) -> SpokenDate? {
        let tokens = SpokenTokenizer.tokenize(text)
        return parse(tokens: tokens, in: 0..<tokens.count)
    }

    // MARK: - Token-level parsing

    enum DayPart: Equatable {
        case morning, afternoon, evening, night

        var defaultHour: Int {
            switch self {
            case .morning: return 9
            case .afternoon: return 14
            case .evening: return 18
            case .night: return 21
            }
        }
    }

    enum Meridiem { case am, pm }

    struct ClockTime: Equatable {
        var hour: Int
        var minute: Int
        var meridiem: Meridiem?
        var isMidnight = false
    }

    private struct Found {
        var dayOffset: Int?
        var weekday: Int?
        var nextWeek = false
        var weekend = false
        var monthDay: (month: Int?, day: Int)?
        var time: ClockTime?
        var conflictingClocks = false
        var dayPart: DayPart?
        var relativeSeconds: TimeInterval?
        var relativeDays: Int?
        var used: [Int] = []

        mutating func record(_ clock: ClockTime) {
            if let time, time != clock { conflictingClocks = true }
            time = clock
        }
    }

    enum Reading {
        case undated, oneOff(SpokenDate), repeating(Set<Int>), conflictingClocks(Set<Int>)

        var date: SpokenDate? {
            if case let .oneOff(date) = self { return date }
            return nil
        }

        var timeWords: Set<Int> {
            switch self {
            case .undated: []
            case let .oneOff(date): Set(date.tokenIndices)
            case let .repeating(words), let .conflictingClocks(words): words
            }
        }
    }

    /// Parses dates within `range` of `tokens` (token indices in the result refer to `tokens`).
    public func parse(tokens: [SpokenToken], in range: Range<Int>) -> SpokenDate? {
        scan(tokens: tokens, in: range).date
    }

    /// Indices of the tokens in `range` that say a repeating time ("every Monday at 9", "har roz"),
    /// which `parse` skips.
    public func repeatingTokens(_ tokens: [SpokenToken], in range: Range<Int>) -> Set<Int> {
        if case let .repeating(words) = scan(tokens: tokens, in: range) { return words }
        return []
    }

    /// Organizers pass one action clause at a time: a repeat qualifies its clock in either word order.
    func scan(tokens: [SpokenToken], in range: Range<Int>) -> Reading {
        var found = Found()
        var repeated = Set<Int>()
        var i = range.lowerBound
        while i < range.upperBound {
            if let end = recurrenceEnd(tokens, at: i, in: range) {
                repeated.formUnion(i..<end)
                i = end
                continue
            }
            if let (end, apply) = matchAny(tokens, at: i, in: range) {
                var start = i
                while start - 1 >= range.lowerBound,
                      V.leadIns.contains(tokens[start - 1].key),
                      !found.used.contains(start - 1) {
                    start -= 1
                }
                var stop = end
                while stop < range.upperBound, V.trailers.contains(tokens[stop].key) {
                    stop += 1
                }
                apply(&found)
                found.used.append(contentsOf: start..<stop)
                i = stop
            } else {
                i += 1
            }
        }
        guard repeated.isEmpty else { return .repeating(repeated.union(found.used)) }
        guard !found.conflictingClocks else { return .conflictingClocks(Set(found.used)) }
        guard !found.used.isEmpty, let date = resolve(found) else { return .undated }
        let indices = Array(Set(found.used)).sorted()
        return .oneOff(SpokenDate(
            date: date.date,
            hasTime: date.hasTime,
            tokenIndices: indices,
            ranges: indices.map { tokens[$0].range }
        ))
    }

    private func recurrenceEnd(_ t: [SpokenToken], at i: Int, in range: Range<Int>) -> Int? {
        let limit = range.upperBound
        let next = i + 1
        if V.frequencies.contains(t[i].key) {
            // "Remind me daily to stretch" qualifies the action, not the nearest clock.
            // In "send the daily report", the frequency describes the object instead.
            let modifiesNoun = i > range.lowerBound && next < limit && V.determiners.contains(t[i - 1].key)
            if !modifiesNoun || OV.reminderMarkers.longestMatch(in: t, at: next, limit: limit) != nil { return next }
        }
        guard V.repeatQuantifiers.contains(t[i].key), next < limit else { return nil }
        let j = t[next].raw == "other" ? next + 1 : next
        guard j < limit else { return nil }
        let unit = number(t, j, limit)?.1 ?? j
        if unit < limit, V.repeatUnits.contains(t[unit].key) { return unit + 1 }
        if V.frequencies.contains(t[j].key) { return j + 1 }
        return matchAny(t, at: j, in: range)?.0
    }

    private typealias Apply = (inout Found) -> Void

    private func matchAny(_ t: [SpokenToken], at i: Int, in range: Range<Int>) -> (Int, Apply)? {
        let limit = range.upperBound
        if let m = matchRelative(t, i, limit) { return m }
        if let m = matchDayWord(t, i, limit) { return m }
        if let m = matchWeekday(t, i, limit) { return m }
        if let m = matchMonthDay(t, i, range) { return m }
        if let m = matchTime(t, i, range) { return m }
        if let m = matchDayPart(t, i, limit) { return m }
        return nil
    }

    // "in 10 minutes", "in an hour", "in half an hour", "in 3 days", "10 minute mein", "do ghante baad"
    private func matchRelative(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Apply)? {
        func unitSeconds(_ key: String) -> (Double, isDays: Bool)? {
            if V.minuteUnits.contains(key) { return (60, false) }
            if V.hourUnits.contains(key) { return (3600, false) }
            if V.dayUnits.contains(key) { return (86400, true) }
            if V.weekUnits.contains(key) { return (7 * 86400, true) }
            return nil
        }
        // English: in/within/after + amount + unit
        if V.relativeLeads.contains(t[i].key), i + 1 < limit {
            var j = i + 1
            var amount: Double?
            if V.halfWords.contains(t[j].key), j + 2 < limit, V.articles.contains(t[j + 1].key) {
                amount = 0.5
                j += 2
            } else if V.articles.contains(t[j].key) {
                amount = 1
                j += 1
            } else if let (value, end) = number(t, j, limit) {
                amount = value
                j = end
            }
            if let amount, j < limit, let (unit, isDays) = unitSeconds(t[j].key) {
                let end = j + 1
                if isDays {
                    let days = Int((amount * unit / 86400).rounded())
                    return (end, { f in if f.relativeDays == nil { f.relativeDays = days } })
                }
                let seconds = amount * unit
                return (end, { f in if f.relativeSeconds == nil { f.relativeSeconds = seconds } })
            }
        }
        // Hinglish: amount + unit + mein/baad
        var j = i
        var amount: Double?
        if V.hindiHalf.contains(t[j].key) {
            amount = 0.5
            j += 1
        } else if let (value, end) = number(t, j, limit) {
            amount = value
            j = end
        }
        if let amount, j + 1 < limit, let (unit, isDays) = unitSeconds(t[j].key),
           V.hindiAfter.contains(t[j + 1].key) {
            let end = j + 2
            if isDays {
                let days = Int((amount * unit / 86400).rounded())
                return (end, { f in if f.relativeDays == nil { f.relativeDays = days } })
            }
            let seconds = amount * unit
            return (end, { f in if f.relativeSeconds == nil { f.relativeSeconds = seconds } })
        }
        return nil
    }

    // today/aaj, tonight, tomorrow/kal, day after tomorrow/parso, eod
    private func matchDayWord(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Apply)? {
        let k = t[i].key
        if let end = V.dayAfterTomorrow.longestMatch(in: t, at: i, limit: limit) {
            return (end, { f in if f.dayOffset == nil { f.dayOffset = 2 } })
        }
        if V.today.contains(k) {
            return (i + 1, { f in if f.dayOffset == nil { f.dayOffset = 0 } })
        }
        if V.tonight.contains(k) {
            return (i + 1, { f in
                if f.dayOffset == nil { f.dayOffset = 0 }
                if f.dayPart == nil { f.dayPart = .night }
            })
        }
        if V.tomorrow.contains(k) {
            return (i + 1, { f in if f.dayOffset == nil { f.dayOffset = 1 } })
        }
        if let end = V.endOfDay.longestMatch(in: t, at: i, limit: limit) {
            return (end, { f in
                if f.dayOffset == nil { f.dayOffset = 0 }
                f.record(ClockTime(hour: 18, minute: 0, meridiem: nil))
            })
        }
        return nil
    }

    // [next|this|coming|agle] monday/somvar, next week/agle hafte, (this) weekend
    private func matchWeekday(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Apply)? {
        var j = i
        if V.nextWords.contains(t[j].key), j + 1 < limit { j += 1 }
        if let wd = V.weekdays[t[j].key] {
            return (j + 1, { f in if f.weekday == nil { f.weekday = wd } })
        }
        if j > i, V.nextOnly.contains(t[i].key), V.weekUnits.contains(t[j].key) {
            return (j + 1, { f in f.nextWeek = true })
        }
        if V.weekendWords.contains(t[j].key) {
            return (j + 1, { f in f.weekend = true })
        }
        return nil
    }

    // 15 march, 15th of march, march 15, on the 15th, 15 tarikh
    private func matchMonthDay(_ t: [SpokenToken], _ i: Int, _ range: Range<Int>) -> (Int, Apply)? {
        let limit = range.upperBound
        if let (day, end) = dayOfMonth(t, i, limit) {
            var j = end
            if j < limit, V.ofWords.contains(t[j].key) { j += 1 }
            if j < limit, let month = V.months[t[j].key] {
                return (j + 1, { f in if f.monthDay == nil { f.monthDay = (month, day) } })
            }
            if end < limit, V.tarikh.contains(t[end].key) {
                return (end + 1, { f in if f.monthDay == nil { f.monthDay = (nil, day) } })
            }
            if i > range.lowerBound, V.theWords.contains(t[i - 1].key), t[i].raw.range(of: #"^\d{1,2}(st|nd|rd|th)$"#, options: .regularExpression) != nil {
                return (end, { f in if f.monthDay == nil { f.monthDay = (nil, day) } })
            }
        }
        if let month = V.months[t[i].key], i + 1 < limit, let (day, end) = dayOfMonth(t, i + 1, limit) {
            return (end, { f in if f.monthDay == nil { f.monthDay = (month, day) } })
        }
        return nil
    }

    private func dayOfMonth(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Int)? {
        let raw = t[i].raw
        if let n = Int(raw), (1...31).contains(n) { return (n, i + 1) }
        if let m = raw.range(of: #"^(\d{1,2})(st|nd|rd|th)$"#, options: .regularExpression) {
            let digits = raw[m].prefix { $0.isNumber }
            if let n = Int(digits), (1...31).contains(n) { return (n, i + 1) }
        }
        return nil
    }

    // at 5, 5 pm, 5:30, 17:00, five thirty pm, half past five, saade paanch baje, 9 baje, noon, midnight
    private func matchTime(_ t: [SpokenToken], _ i: Int, _ range: Range<Int>) -> (Int, Apply)? {
        let limit = range.upperBound
        let k = t[i].key
        if V.noon.contains(k) {
            return (i + 1, { $0.record(ClockTime(hour: 12, minute: 0, meridiem: .pm)) })
        }
        if V.midnight.contains(k) {
            return (i + 1, { $0.record(ClockTime(hour: 0, minute: 0, meridiem: .am, isMidnight: true)) })
        }
        var j = i
        let hasLead = V.timeLeads.contains(t[j].key)
        if hasLead {
            j += 1
            guard j < limit else { return nil }
        }
        // half past five / quarter past five / quarter to five
        if j + 2 < limit {
            if V.halfWords.contains(t[j].key) || V.quarterWords.contains(t[j].key),
               V.pastWords.contains(t[j + 1].key) || V.toWords.contains(t[j + 1].key),
               let (hv, end) = hourNumber(t, j + 2, limit), hv >= 1, hv <= 12, hv == hv.rounded() {
                let h = Int(hv)
                let isPast = V.pastWords.contains(t[j + 1].key)
                let quarter = V.quarterWords.contains(t[j].key)
                var hour = h
                var minute: Int
                if isPast {
                    minute = quarter ? 15 : 30
                } else {
                    minute = quarter ? 45 : 30
                    hour = h == 1 ? 12 : h - 1
                }
                var stop = end
                var meridiem: Meridiem?
                if let (m, e) = meridiemAt(t, stop, limit) {
                    meridiem = m
                    stop = e
                }
                if stop < limit, V.baje.contains(t[stop].key) { stop += 1 }
                let time = ClockTime(hour: hour, minute: minute, meridiem: meridiem)
                return (stop, { $0.record(time) })
            }
        }
        // Single-token clocks: 5pm, 5:30, 5:30pm, 17:00
        if let clock = clockToken(t[j].raw) {
            var stop = j + 1
            var time = clock
            if time.meridiem == nil, let (m, e) = meridiemAt(t, stop, limit) {
                time.meridiem = m
                stop = e
            }
            if stop < limit, V.baje.contains(t[stop].key) { stop += 1 }
            if time.hour > 23 || time.minute > 59 { return nil }
            if time.meridiem != nil && (time.hour < 1 || time.hour > 12) { return nil }
            let final = time
            return (stop, { $0.record(final) })
        }
        // Spoken hour (+ optional minutes) with a marker
        guard let (hourValue, afterHour) = hourNumber(t, j, limit) else { return nil }
        var hour = Int(hourValue)
        var minute = Int(((hourValue - Double(hour)) * 60).rounded())
        var stop = afterHour
        var minutesSpoken = false
        if minute == 0, stop < limit, let (mins, e) = minuteNumber(t, stop, limit) {
            minute = mins
            stop = e
            minutesSpoken = true
        }
        var meridiem: Meridiem?
        var marked = hasLead
        if let (m, e) = meridiemAt(t, stop, limit) {
            meridiem = m
            stop = e
            marked = true
        }
        if stop + 1 < limit, t[stop].key == V.oKey, t[stop + 1].key == V.clockKey {
            stop += 2
            marked = true
        } else if stop < limit, V.oclock.contains(t[stop].key) {
            stop += 1
            marked = true
        }
        if stop < limit, V.baje.contains(t[stop].key) {
            stop += 1
            marked = true
        }
        // "9 in the morning" / "6 shaam ko": the day part right after a number marks it as a time.
        if !marked, stop < limit {
            var p = stop
            if V.relativeLeads.contains(t[p].key) || V.theWords.contains(t[p].key) { p += 1 }
            if p < limit, V.theWords.contains(t[p].key) { p += 1 }
            if p < limit, V.dayParts[t[p].key] != nil { marked = true }
        }
        // "subah 9" / "evening 6": a day part right before the number.
        if !marked, j > range.lowerBound {
            var p = j - 1
            if p > range.lowerBound, V.koWords.contains(t[p].key) { p -= 1 }
            if V.dayParts[t[p].key] != nil || V.tonight.contains(t[p].key) { marked = true }
        }
        guard marked else { return nil }
        if hour > 23 || minute > 59 { return nil }
        if meridiem != nil && (hour < 1 || hour > 12) { return nil }
        if minutesSpoken && hour > 12 && meridiem != nil { return nil }
        if hour == 24 { hour = 0 }
        let time = ClockTime(hour: hour, minute: minute, meridiem: meridiem)
        return (stop, { $0.record(time) })
    }

    private func matchDayPart(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Apply)? {
        var j = i
        var isThis = false
        if V.thisWords.contains(t[j].key), j + 1 < limit, V.dayParts[t[j + 1].key] != nil {
            isThis = true
            j += 1
        }
        guard let part = V.dayParts[t[j].key] else { return nil }
        let thisDay = isThis
        return (j + 1, { f in
            if f.dayPart == nil { f.dayPart = part }
            if thisDay && f.dayOffset == nil { f.dayOffset = 0 }
        })
    }

    // MARK: - Numbers

    private func clockToken(_ raw: String) -> ClockTime? {
        guard let m = raw.range(of: #"^(\d{1,2})(:(\d{2}))?(am|pm)?$"#, options: .regularExpression), m == raw.startIndex..<raw.endIndex else { return nil }
        let hasColon = raw.contains(":")
        let hasMeridiem = raw.hasSuffix("am") || raw.hasSuffix("pm")
        guard hasColon || hasMeridiem else { return nil }
        let body = hasMeridiem ? String(raw.dropLast(2)) : raw
        let parts = body.split(separator: ":")
        guard let h = Int(parts[0]) else { return nil }
        let minute = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let meridiem: Meridiem? = hasMeridiem ? (raw.hasSuffix("am") ? .am : .pm) : nil
        return ClockTime(hour: h, minute: minute, meridiem: meridiem)
    }

    private func meridiemAt(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Meridiem, Int)? {
        guard i < limit else { return nil }
        let k = t[i].raw
        if k == "am" { return (.am, i + 1) }
        if k == "pm" { return (.pm, i + 1) }
        if i + 1 < limit, t[i + 1].raw == "m" {
            if k == "a" { return (.am, i + 2) }
            if k == "p" { return (.pm, i + 2) }
        }
        return nil
    }

    /// An hour said as digits, English words, Hindi words, or Hindi fractions (saade/sava/paune/dedh/dhai).
    private func hourNumber(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Double, Int)? {
        guard i < limit else { return nil }
        let k = t[i].key
        if let frac = V.hindiFractionPrefix[k], i + 1 < limit, let (base, end) = simpleNumber(t, i + 1, limit), base >= 1, base <= 12 {
            return (base + frac, end)
        }
        if let v = V.hindiFractionWhole[k] { return (v, i + 1) }
        if let (v, end) = simpleNumber(t, i, limit), v >= 0, v <= 24 { return (v, end) }
        return nil
    }

    private func minuteNumber(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Int, Int)? {
        guard i < limit else { return nil }
        if let n = Int(t[i].raw), t[i].raw.count == 2, (0...59).contains(n) { return (n, i + 1) }
        if t[i].key == V.ohKey, i + 1 < limit, let u = V.englishUnits[t[i + 1].key], u < 10 { return (u, i + 2) }
        if let tens = V.englishTens[t[i].key] {
            if i + 1 < limit, let u = V.englishUnits[t[i + 1].key], u < 10 { return (tens + u, i + 2) }
            return (tens, i + 1)
        }
        if let teen = V.englishTeens[t[i].key] { return (teen, i + 1) }
        return nil
    }

    /// Digits, English 1–99 words, or Hindi 1–60 words.
    func number(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Double, Int)? {
        if let v = V.hindiFractionWhole[t[i].key] { return (v, i + 1) }
        if let frac = V.hindiFractionPrefix[t[i].key], i + 1 < limit, let (base, end) = simpleNumber(t, i + 1, limit) {
            return (base + frac, end)
        }
        return simpleNumber(t, i, limit)
    }

    private func simpleNumber(_ t: [SpokenToken], _ i: Int, _ limit: Int) -> (Double, Int)? {
        guard i < limit else { return nil }
        if let n = Int(t[i].raw) { return (Double(n), i + 1) }
        let k = t[i].key
        if let tens = V.englishTens[k] {
            if i + 1 < limit, let u = V.englishUnits[t[i + 1].key], u < 10 { return (Double(tens + u), i + 2) }
            return (Double(tens), i + 1)
        }
        if let n = V.englishUnits[k] ?? V.englishTeens[k] ?? V.hindiNumbers[k] { return (Double(n), i + 1) }
        return nil
    }

    // MARK: - Resolution

    private func resolve(_ f: Found) -> (date: Date, hasTime: Bool)? {
        let cal = calendar
        if let seconds = f.relativeSeconds {
            return (now.addingTimeInterval(seconds), true)
        }
        let today = cal.startOfDay(for: now)
        var day: Date?
        if let d = f.relativeDays {
            day = cal.date(byAdding: .day, value: d, to: today)
        } else if let off = f.dayOffset {
            day = cal.date(byAdding: .day, value: off, to: today)
        } else if let wd = f.weekday {
            let current = cal.component(.weekday, from: today)
            var ahead = (wd - current + 7) % 7
            if ahead == 0 { ahead = 7 }
            day = cal.date(byAdding: .day, value: ahead, to: today)
        } else if f.nextWeek {
            let current = cal.component(.weekday, from: today)
            var ahead = (2 - current + 7) % 7
            if ahead == 0 { ahead = 7 }
            day = cal.date(byAdding: .day, value: ahead, to: today)
        } else if f.weekend {
            let current = cal.component(.weekday, from: today)
            let ahead = (current == 7 || current == 1) ? 0 : (7 - current)
            day = cal.date(byAdding: .day, value: ahead, to: today)
        } else if let md = f.monthDay {
            day = nextOccurrence(month: md.month, day: md.day, from: today, calendar: cal)
            if day == nil { return nil }
        }
        let dayWasSaid = day != nil

        var hour: Int?
        var minute = 0
        var extraDay = 0
        if let time = f.time {
            let h = resolveHour(time, part: f.dayPart)
            hour = h.hour
            minute = time.minute
            extraDay = h.extraDay
        } else if let part = f.dayPart {
            hour = part.defaultHour
        }

        guard dayWasSaid || hour != nil else { return nil }
        let baseDay = day ?? today
        guard let hour else { return (baseDay, false) }
        guard var date = cal.date(bySettingHour: hour, minute: minute, second: 0, of: baseDay) else { return nil }
        if extraDay > 0, let shifted = cal.date(byAdding: .day, value: extraDay, to: date) {
            date = shifted
        }
        if !dayWasSaid && date <= now, let shifted = cal.date(byAdding: .day, value: 1, to: date) {
            date = shifted
        }
        return (date, true)
    }

    private func resolveHour(_ time: ClockTime, part: DayPart?) -> (hour: Int, extraDay: Int) {
        let h = time.hour
        if time.isMidnight { return (0, 1) }
        if let m = time.meridiem {
            switch m {
            case .am: return (h == 12 ? 0 : h, part == .night && h < 5 ? 1 : 0)
            case .pm: return (h < 12 ? h + 12 : h, 0)
            }
        }
        if h >= 13 || h == 0 { return (h, 0) }
        if let part {
            switch part {
            case .morning: return (h, 0)
            case .afternoon: return (h == 12 ? 12 : (h <= 7 ? h + 12 : h), 0)
            case .evening: return (h == 12 ? 12 : h + 12, 0)
            case .night:
                if h == 12 { return (0, 1) }
                if h <= 4 { return (h, 1) }
                return (h + 12, 0)
            }
        }
        if (1...7).contains(h) { return (h + 12, 0) }
        return (h, 0)
    }

    private func nextOccurrence(month: Int?, day: Int, from today: Date, calendar cal: Calendar) -> Date? {
        let comps = cal.dateComponents([.year, .month, .day], from: today)
        guard let year = comps.year, let currentMonth = comps.month, let currentDay = comps.day else { return nil }
        if let month {
            for y in [year, year + 1] {
                if y == year && (month < currentMonth || (month == currentMonth && day < currentDay)) { continue }
                if let d = validDate(year: y, month: month, day: day, cal: cal) { return d }
            }
            return nil
        }
        for offset in 0..<3 {
            guard let base = cal.date(byAdding: .month, value: offset, to: cal.date(from: DateComponents(year: year, month: currentMonth, day: 1))!) else { continue }
            let c = cal.dateComponents([.year, .month], from: base)
            if offset == 0 && day < currentDay { continue }
            if let d = validDate(year: c.year!, month: c.month!, day: day, cal: cal) { return d }
        }
        return nil
    }

    private func validDate(year: Int, month: Int, day: Int, cal: Calendar) -> Date? {
        guard let d = cal.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let c = cal.dateComponents([.month, .day], from: d)
        return (c.month == month && c.day == day) ? cal.startOfDay(for: d) : nil
    }
}

/// Vocabulary for `SpokenDateParser`, stored as phonetic keys.
enum V {
    static func keys(_ words: [String]) -> Set<String> {
        Set(words.flatMap { SpokenTokenizer.tokenize($0).map(\.key) })
    }

    static func map<T>(_ pairs: [(String, T)]) -> [String: T] {
        var out: [String: T] = [:]
        for (word, value) in pairs {
            for tok in SpokenTokenizer.tokenize(word) where out[tok.key] == nil {
                out[tok.key] = value
            }
        }
        return out
    }

    static let today = keys(["today", "aaj", "aj", "आज"])
    static let tonight = keys(["tonight", "tonite"])
    static let tomorrow = keys(["tomorrow", "tmrw", "kal", "कल"])
    static let dayAfterTomorrow = SpokenPhraseSet([
        "(the)? day after tomorrow", "parso", "parson", "parsoon", "परसों", "परसो"
    ])
    static let endOfDay = SpokenPhraseSet(["eod", "end of (the)? day", "end of day"])

    static let nextWords = keys(["next", "coming", "this", "agle", "agla", "agli", "अगले", "अगला", "अगली"])
    static let nextOnly = keys(["next", "coming", "agle", "agla", "agli", "अगले", "अगला", "अगली"])
    static let thisWords = keys(["this", "aaj", "आज"])
    static let weekendWords = keys(["weekend", "वीकेंड"])
    static let weekdays: [String: Int] = map([
        ("sunday", 1), ("ravivar", 1), ("raviwar", 1), ("itvaar", 1), ("itwar", 1), ("रविवार", 1), ("इतवार", 1),
        ("monday", 2), ("somvar", 2), ("somwar", 2), ("सोमवार", 2),
        ("tuesday", 3), ("mangalvar", 3), ("mangalwar", 3), ("मंगलवार", 3),
        ("wednesday", 4), ("budhvar", 4), ("budhwar", 4), ("बुधवार", 4),
        ("thursday", 5), ("guruvar", 5), ("guruwar", 5), ("brihaspativar", 5), ("गुरुवार", 5), ("बृहस्पतिवार", 5),
        ("friday", 6), ("shukravar", 6), ("shukrawar", 6), ("शुक्रवार", 6),
        ("saturday", 7), ("shanivar", 7), ("shaniwar", 7), ("शनिवार", 7)
    ])
    static let months: [String: Int] = map([
        ("january", 1), ("jan", 1), ("जनवरी", 1),
        ("february", 2), ("feb", 2), ("फरवरी", 2), ("फ़रवरी", 2),
        ("march", 3), ("मार्च", 3),
        ("april", 4), ("apr", 4), ("अप्रैल", 4),
        ("may", 5), ("मई", 5),
        ("june", 6), ("जून", 6),
        ("july", 7), ("जुलाई", 7),
        ("august", 8), ("aug", 8), ("अगस्त", 8),
        ("september", 9), ("sept", 9), ("sep", 9), ("सितंबर", 9), ("सितम्बर", 9),
        ("october", 10), ("oct", 10), ("अक्टूबर", 10),
        ("november", 11), ("nov", 11), ("नवंबर", 11), ("नवम्बर", 11),
        ("december", 12), ("dec", 12), ("दिसंबर", 12), ("दिसम्बर", 12)
    ])
    static let tarikh = keys(["tarikh", "tareekh", "tarik", "तारीख", "तारीख़"])
    static let ofWords = keys(["of"])
    static let theWords = keys(["the"])
    static let articles = keys(["a", "an", "one", "ek", "एक"])
    static let koWords = keys(["ko", "को"])

    static let dayParts: [String: SpokenDateParser.DayPart] = map([
        ("morning", .morning), ("subah", .morning), ("subha", .morning), ("सुबह", .morning),
        ("afternoon", .afternoon), ("dopahar", .afternoon), ("dopehar", .afternoon), ("दोपहर", .afternoon),
        ("evening", .evening), ("shaam", .evening), ("sham", .evening), ("शाम", .evening),
        ("night", .night), ("raat", .night), ("rat", .night), ("रात", .night)
    ])
    static let noon = keys(["noon", "midday"])
    static let midnight = keys(["midnight"])
    static let baje = keys(["baje", "bje", "bajey", "bej", "बजे", "baja", "बजा"])
    static let oclock = keys(["oclock"])
    static let oKey = SpokenTokenizer.tokenize("o").first!.key
    static let clockKey = SpokenTokenizer.tokenize("clock").first!.key
    static let ohKey = SpokenTokenizer.tokenize("oh").first!.key
    static let timeLeads = keys(["at", "by", "around", "before", "till", "until", "@"])
    static let halfWords = keys(["half"])
    static let quarterWords = keys(["quarter"])
    static let pastWords = keys(["past", "after"])
    static let toWords = keys(["to", "before"])

    static let relativeLeads = keys(["in", "within", "after"])
    static let hindiAfter = keys(["mein", "me", "main", "baad", "bad", "में", "बाद"])
    static let hindiHalf = keys(["aadha", "aadhe", "adha", "adhe", "आधा", "आधे"])
    static let minuteUnits = keys(["minute", "minutes", "min", "mins", "minat", "मिनट"])
    static let hourUnits = keys(["hour", "hours", "hr", "hrs", "ghanta", "ghante", "ghanton", "घंटा", "घंटे", "घण्टे"])
    static let dayUnits = keys(["day", "days", "din", "दिन"])
    static let weekUnits = keys(["week", "weeks", "hafte", "hafta", "हफ्ते", "हफ़्ते", "हफ्ता"])

    static let englishUnits: [String: Int] = map([
        ("one", 1), ("two", 2), ("three", 3), ("four", 4), ("five", 5), ("six", 6), ("seven", 7),
        ("eight", 8), ("nine", 9), ("ten", 10), ("eleven", 11), ("twelve", 12)
    ])
    static let englishTeens: [String: Int] = map([
        ("thirteen", 13), ("fourteen", 14), ("fifteen", 15), ("sixteen", 16), ("seventeen", 17),
        ("eighteen", 18), ("nineteen", 19)
    ])
    static let englishTens: [String: Int] = map([
        ("twenty", 20), ("thirty", 30), ("forty", 40), ("fifty", 50)
    ])
    static let hindiNumbers: [String: Int] = map([
        ("ek", 1), ("एक", 1), ("do", 2), ("दो", 2), ("teen", 3), ("tin", 3), ("तीन", 3),
        ("char", 4), ("chaar", 4), ("चार", 4), ("paanch", 5), ("panch", 5), ("पांच", 5), ("पाँच", 5),
        ("chhe", 6), ("chhah", 6), ("che", 6), ("छह", 6), ("छः", 6), ("छे", 6),
        ("saat", 7), ("सात", 7), ("aath", 8), ("आठ", 8), ("nau", 9), ("नौ", 9), ("das", 10), ("दस", 10),
        ("gyarah", 11), ("gyaarah", 11), ("ग्यारह", 11), ("barah", 12), ("baarah", 12), ("बारह", 12),
        ("pandrah", 15), ("पंद्रह", 15), ("bees", 20), ("बीस", 20), ("pachchees", 25), ("पच्चीस", 25),
        ("tees", 30), ("तीस", 30), ("chalis", 40), ("chaalis", 40), ("चालीस", 40),
        ("pachaas", 50), ("pachas", 50), ("पचास", 50)
    ])
    static let hindiFractionPrefix: [String: Double] = map([
        ("saade", 0.5), ("sade", 0.5), ("saadhe", 0.5), ("साढ़े", 0.5), ("साढे", 0.5),
        ("sava", 0.25), ("sawa", 0.25), ("सवा", 0.25),
        ("paune", -0.25), ("pone", -0.25), ("पौने", -0.25)
    ])
    static let hindiFractionWhole: [String: Double] = map([
        ("dedh", 1.5), ("derh", 1.5), ("डेढ़", 1.5), ("डेढ", 1.5),
        ("dhai", 2.5), ("dhaai", 2.5), ("ढाई", 2.5)
    ])

    /// Words that belong to a date phrase when right before it ("on Monday", "by 5 pm", "for tomorrow").
    static let leadIns = keys(["on", "at", "by", "for", "before", "around", "till", "until", "the", "this", "coming", "next", "in"])
    /// Postpositions that belong to a Hinglish date phrase ("kal tak", "shaam ko").
    static let trailers = keys(["ko", "tak", "को", "तक", "wala", "vala", "wali"])
    static let repeatQuantifiers = keys(["every", "each", "har", "हर"])
    static let frequencies = keys(["daily", "weekly", "monthly", "yearly", "roz", "rozana", "रोज़", "रोज", "रोज़ाना", "रोजाना"])
    static let determiners = keys(["a", "an", "the", "my", "our", "your", "their"])
    static let repeatUnits = minuteUnits.union(hourUnits).union(dayUnits).union(weekUnits)
        .union(keys(["month", "months", "year", "years", "weekday", "weekdays"]))
}
