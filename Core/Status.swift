import Foundation

/// Ordered by severity, so `max()` is the worst.
public enum Level: Int, Comparable, Sendable {
    case ok, maintenance, degraded, outage

    public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

    /// Statuspage `status.indicator` / incident `impact`.
    public init(indicator: String) {
        switch indicator {
        case "none": self = .ok
        case "maintenance": self = .maintenance
        case "minor": self = .degraded
        case "major", "critical": self = .outage
        default: self = .degraded
        }
    }

    /// Component status from Statuspage or incident.io.
    public init(componentStatus: String) {
        switch componentStatus {
        case "operational": self = .ok
        case "under_maintenance": self = .maintenance
        case "major_outage", "full_outage": self = .outage
        default: self = .degraded
        }
    }
}

public struct Incident: Equatable, Sendable {
    public var name: String
    /// `investigating`, `identified`, `monitoring`, `in_progress`…
    public var stage: String
    /// Open for long without news, or only a notice: listed in the tooltip only, and left out of the service's level.
    public var longRunning = false
    /// `false` when it touches none of the components the user follows: listed in the tooltip only.
    public var watched = true
    /// When it began, if the page says so.
    public var since: Date?

    /// `name — stage · 35 min`.
    public func line(now: Date = Date()) -> String {
        "\(name) — \(stage)" + (since.flatMap { age(since: $0, now: now) }.map { " · " + $0 } ?? "")
    }
}

/// Whole minutes under an hour, hours under two days, then days; `nil` for a time in the future.
public func age(since: Date, now: Date = Date()) -> String? {
    guard since <= now else { return nil }
    let minutes = Int(now.timeIntervalSince(since) / 60)
    switch minutes {
    case ..<60: return "\(max(minutes, 1)) min"
    case ..<(48 * 60): return "\(minutes / 60) h"
    default: return "\(minutes / 1440) d"
    }
}

/// The page-wide indicator from `/api/v2/status.json`.
public struct PageStatus: Equatable, Sendable {
    public var level: Level
    public var description: String
}

/// Time one component spent in one non-operational status during a day.
public struct Outage: Equatable, Sendable {
    /// Display name, `Group · Component` when the component is in a group.
    public var component: String
    /// Component status as the platform names it, e.g. `major_outage`, `partial_outage`, `degraded_performance`.
    public var status: String
    public var seconds: TimeInterval

    public var level: Level { Level(componentStatus: status) }
}

public struct UptimeDay: Equatable, Sendable {
    /// Start of the day.
    public var date: Date
    /// Most severe first.
    public var outages: [Outage]

    public init(date: Date, outages: [Outage]) {
        self.date = date
        self.outages = outages.sorted { ($0.level, $0.seconds) > ($1.level, $1.seconds) }
    }

    public var level: Level { outages.first?.level ?? .ok }
}

/// Per-day history for the uptime strip.
public struct Uptime: Equatable, Sendable {
    /// Oldest first.
    public var days: [UptimeDay]
    /// Uptime of the worst component over the same days, 0–100.
    public var percent: Double
}

/// What is read on the slow schedule: active incidents and the uptime strip.
public struct ServiceDetails: Equatable, Sendable {
    /// The page's own address for people; `nil` when it isn't a web one, since a click opens it.
    public var pageURL: URL?
    public var incidents: [Incident]
    /// `nil` when the history endpoint failed; the strip is then left out.
    public var uptime: Uptime?
    /// Set when the service follows chosen components and all of them are on the page.
    public var watching: Watching?
    /// How many components the page lists.
    public var componentTotal = 0
}

/// A component of a status page, as offered for choosing.
public struct PageComponent: Equatable, Sendable, Identifiable {
    public var id: String
    /// `Group · Component`, or the bare name outside a group.
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The followed components of a page.
public struct Watching: Equatable, Sendable {
    public var names: [String]
    /// `name — status` of the other components that have a problem.
    public var elsewhere: [String]
}

/// One service as the app last saw it.
public struct ServiceState: Sendable {
    public var status: Result<PageStatus, Error>?
    /// Last successfully read level, kept through failed reads so a change is still detected.
    public var known: Level?
    public var details: ServiceDetails?
    public var detailsAt: Date?

    public init() {}
}

/// Details are read hourly, and at once when the level changes.
public func detailsDue(previous: Level?, current: Level, lastFetch: Date?, now: Date) -> Bool {
    guard let previous, let lastFetch, previous == current else { return true }
    return now.timeIntervalSince(lastFetch) >= 3600
}

/// Indices of `states` for the menu: problems first, worst first, failed reads after them; the rest, loading ones
/// included, keep their order.
public func problemsFirst(_ states: [ServiceState]) -> [Int] {
    func rank(_ state: ServiceState) -> Int {
        switch state.status {
        case .success(let page): return page.level.rawValue + (page.level == .ok ? 0 : 1)
        case .failure: return 1
        case nil: return 0
        }
    }
    let ranks = states.map(rank)
    return states.indices.sorted { (-ranks[$0], $0) < (-ranks[$1], $1) }
}

/// Sectors of the bar icon, clockwise from 12 o'clock, independent of the services' order: as many as services, at
/// most `limit`. Each status other than OK takes a share proportional to how many services have it (at least one
/// sector when any do), worst first; OK fills the rest. `nil` is not loaded or unreachable.
public func iconSectors(_ levels: [Level?], limit: Int = 10) -> [Level?] {
    let limit = min(levels.count, limit)
    var sectors: [Level?] = []
    for kind in [Level.outage, .degraded, .maintenance, nil] as [Level?] {
        let count = levels.filter { $0 == kind }.count
        guard count > 0 else { continue }
        let share = max(1, Int((Double(count) / Double(levels.count) * Double(limit)).rounded()))
        sectors += Array(repeating: kind, count: min(share, limit - sectors.count))
    }
    return sectors + Array(repeating: .ok, count: limit - sectors.count)
}
