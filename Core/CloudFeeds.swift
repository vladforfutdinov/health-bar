import Foundation

/// A cloud provider's own status feed, for pages that don't serve Statuspage JSON. Recognised by address.
enum CloudFeed: Equatable {
    /// `base` + `/incidents.json`: Google Cloud, Firebase, Google Workspace.
    case google(base: String, name: String)
    case aws
    case oracle

    init?(page: URL) {
        switch page.host?.lowercased() {
        case "health.aws.amazon.com", "status.aws.amazon.com": self = .aws
        case "ocistatus.oraclecloud.com": self = .oracle
        case "status.cloud.google.com": self = .google(base: "https://status.cloud.google.com", name: "Google Cloud")
        case "status.firebase.google.com": self = .google(base: "https://status.firebase.google.com", name: "Firebase")
        case "www.google.com" where page.path.hasPrefix("/appsstatus/dashboard"):
            self = .google(base: "https://www.google.com/appsstatus/dashboard", name: "Google Workspace")
        default: return nil
        }
    }

    var name: String {
        switch self {
        case .google(_, let name): return name
        case .aws: return "AWS"
        case .oracle: return "Oracle Cloud"
        }
    }

    var url: URL {
        switch self {
        case .google(let base, _): return URL(string: base + "/incidents.json")!
        case .aws: return URL(string: "https://health.aws.amazon.com/public/currentevents")!
        case .oracle: return URL(string: "https://ocistatus.oraclecloud.com/api/v2/status.json")!
        }
    }

    func decode(_ data: Data, now: Date) throws -> (status: PageStatus, incidents: [Incident]) {
        switch self {
        case .google: return summary(try decoder().decode([GoogleIncident].self, from: data).compactMap(\.active))
        case .aws: return summary(try decodeAWSEvents(data).compactMap { $0.active(now: now) })
        case .oracle:
            let status = try decoder().decode(OracleStatus.self, from: data).status
            return (PageStatus(level: Level(indicator: status.indicator), description: status.description), [])
        }
    }
}

/// The worst level among incidents that aren't long-running; those are listed last.
private func summary(_ active: [(level: Level, incident: Incident)]) -> (status: PageStatus, incidents: [Incident]) {
    let current = active.filter { !$0.incident.longRunning }.sorted { $0.level > $1.level }
    let old = active.filter(\.incident.longRunning)
    let level = current.first?.level ?? .ok
    let description: String
    switch level {
    case .outage: description = "Service Outage"
    case .degraded, .maintenance: description = "Degraded Service"
    case .ok: description = old.isEmpty ? "All Systems Operational" : "No New Incidents"
    }
    return (PageStatus(level: level, description: description), (current + old).map(\.incident))
}

/// Oracle's `status.json` lacks the `page.url` that Statuspage has, and there is no `summary.json`.
private struct OracleStatus: Decodable {
    let status: StatuspageSummary.Status
}

private struct GoogleIncident: Decodable {
    let end: Date?
    let externalDesc: String
    let serviceName: String
    let statusImpact: String

    /// `nil` once the incident has ended.
    var active: (level: Level, incident: Incident)? {
        guard end == nil else { return nil }
        let stage = statusImpact.replacingOccurrences(of: "_", with: " ").lowercased()
        return (statusImpact == "SERVICE_OUTAGE" ? .outage : .degraded, Incident(name: "\(serviceName): \(headline)", stage: stage))
    }

    /// First line of the Markdown description, without its bold "Summary", "Title" or "Description" label.
    private var headline: String {
        externalDesc
            .replacingOccurrences(of: #"^\s*\*\*(summary|title|description)\s*:?\s*\*\*\s*:?"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "**", with: "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces)) }
            .first { !$0.isEmpty } ?? "incident"
    }
}

/// AWS writes the same numbers as strings in some places and as integers in others.
private struct LooseInt: Decodable {
    let value: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let int = try? c.decode(Int.self) { value = int; return }
        guard let int = Int(try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an integer")
        }
        value = int
    }
}

private struct AWSEvent: Decodable {
    struct Update: Decodable { let status: LooseInt; let timestamp: LooseInt }

    /// With no update for this long an event no longer sets the level: AWS keeps regional events open for months,
    /// and they would hide a new one.
    static let longRunningAfter: TimeInterval = 7 * 86400

    let date: LooseInt
    let status: LooseInt
    let summary: String
    let serviceName: String?
    let regionName: String?
    let eventLog: [Update]?

    /// `nil` once resolved. Status 1 is "informational" but is what AWS gives most real incidents, so it counts as degraded.
    func active(now: Date) -> (level: Level, incident: Incident)? {
        let last = eventLog?.max { $0.timestamp.value < $1.timestamp.value }
        let status = (last?.status ?? status).value
        guard status != 0, !summary.hasPrefix("[RESOLVED]") else { return nil }
        let updated = Date(timeIntervalSince1970: TimeInterval((last?.timestamp ?? date).value))
        let place = [serviceName, regionName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        return (status == 3 ? .outage : .degraded, Incident(
            name: summary, stage: place.isEmpty ? "ongoing" : place,
            longRunning: now.timeIntervalSince(updated) > Self.longRunningAfter))
    }
}

/// The feed is UTF-16 with a byte order mark.
private func decodeAWSEvents(_ data: Data) throws -> [AWSEvent] {
    let utf16 = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
    let json = utf16 ? String(data: data, encoding: .utf16).map { Data($0.utf8) } : nil
    return try decoder().decode([AWSEvent].self, from: json ?? data)
}
