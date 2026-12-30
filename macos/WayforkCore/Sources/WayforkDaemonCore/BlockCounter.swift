import Foundation
import WayforkCore

/// `Blocked N today` (F18, docs/design/05-daemon.md, "Block list"): counts sing-box's own
/// log lines for the `block-ads` rule — a `reject` from the route rule or a `predefined`
/// answer from the DNS rule — since local midnight. In memory only; lost with the daemon.
public struct BlockCounter: Sendable, Equatable {
    private var count = 0
    private var day: Date?

    public init() {}

    /// sing-box 1.14 prints `rule_set=block-ads && !(…)` with exceptions and
    /// `predefined(NXDOMAIN)` for a blocked lookup. Also accept the older shapes.
    public static func isBlockedLine(_ line: String) -> Bool {
        guard let tag = line.range(of: "rule_set=\(SingBoxConfigGenerator.blockListTag)") else {
            return false
        }
        let tail = line[tag.upperBound...]
        guard tail.first == " " || tail.first == "]" else { return false }
        if tail.hasSuffix(" => reject") {
            return line.contains("router: match[") || line.contains("router: pre-match[")
        }
        return line.contains("dns: match[")
            && (tail.hasSuffix(" => predefined(NXDOMAIN)") || tail.hasSuffix(" => predefined"))
    }

    /// One Clash /logs record. Skip unrelated traffic before decoding the escaped "=>".
    public static func isBlockedEvent(_ line: String) -> Bool {
        struct Entry: Decodable {
            let type: String
            let payload: String
        }
        guard line.contains("rule_set=\(SingBoxConfigGenerator.blockListTag)"),
            let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8))
        else { return false }
        return entry.type == "debug" && isBlockedLine(entry.payload)
    }

    public mutating func record(at date: Date = Date(), calendar: Calendar = .current) {
        rollOver(at: date, calendar: calendar)
        count += 1
    }

    /// The count for the day `date` is in; zero once midnight has passed.
    public mutating func value(at date: Date = Date(), calendar: Calendar = .current) -> Int {
        rollOver(at: date, calendar: calendar)
        return count
    }

    public mutating func reset() {
        count = 0
        day = nil
    }

    private mutating func rollOver(at date: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: date)
        if day != today {
            day = today
            count = 0
        }
    }
}
