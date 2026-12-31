import Foundation

public enum FetchError: Error, LocalizedError {
    case http(Int)
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .tooLarge: return "The answer is too large"
        }
    }
}

/// Fetches status pages, detecting per host whether it is Statuspage, incident.io or a `CloudFeed`.
public actor StatusFetcher {
    private enum Platform { case statuspage, incidentIO }

    /// Length of the uptime strip.
    public static let historyDays = 30
    /// `/uptime_showcase` refuses more components per request.
    private static let showcaseBatch = 60
    /// Bytes read of one answer, unpacked: a small gzip can hold gigabytes. The largest real one seen is 1.8 MB.
    static let maxBytes = 8 << 20

    private let session: URLSession
    private var platforms: [URL: Platform] = [:]
    /// Component names from incident.io pages, by page: with their groups, which the summary lacks.
    private var names: [URL: [String: String]] = [:]

    /// Caps a whole response at 30 s (the per-request timeout only counts idle time, so a page trickling bytes could
    /// hold a poll indefinitely), and within that waits for the network: right after wake Wi-Fi takes a few seconds.
    /// Keeps no cookies and no cache.
    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    public init(session: URLSession = StatusFetcher.session) {
        self.session = session
    }

    /// Reads the summary: status, incidents and components. The strip is read as well if `force` or `stripDue` says so;
    /// a failed strip read keeps the previous one while it covers the same components, and is retried in 5 minutes,
    /// or in an hour when the page refused it (4xx), as pages without history do.
    /// With a followed component gone from the page the whole page counts: a needless alarm beats a missed outage.
    public func poll(_ service: ServiceConfig, _ state: ServiceState, force: Bool, now: Date = Date()) async -> ServiceState {
        var s = state
        let base = service.url
        if let feed = CloudFeed(page: base) {
            s.status = await Result {
                let (status, incidents) = try await read(feed, now: now)
                s.known = status.level
                s.details = ServiceDetails(pageURL: base, incidents: incidents, uptime: nil)
                return status
            }
            return s
        }
        let summary: StatuspageSummary
        do { summary = try await summaryJSON(base) } catch {
            s.status = .failure(error)
            return s
        }
        let ids = Set(service.components ?? [])
        let watched = ids.isEmpty ? nil : summary.watched(ids)
        let page = watched?.status ?? summary.pageStatus
        let sameScope = (s.details?.watching == nil) == (watched == nil)
        var strip = sameScope ? s.details?.uptime : nil
        if force || !sameScope || stripDue(previous: s.known, current: page.level, lastRead: s.stripAt, now: now) {
            do {
                strip = try await uptime(base, summary: summary, only: watched == nil ? nil : ids, now: now)
                s.stripAt = now
            } catch FetchError.http(400..<500) {
                s.stripAt = now
            } catch {
                s.stripAt = now.addingTimeInterval(300 - stripInterval)
            }
        }
        s.status = .success(page)
        s.known = page.level
        s.details = summary.details(uptime: strip, watched: ids.isEmpty ? nil : summary.watched(ids, names: names[base] ?? [:]), ids: ids)
        return s
    }

    /// What can be followed on the page `base`; empty when it lists no components.
    public func components(_ base: URL) async throws -> [PageComponent] {
        if CloudFeed(page: base) != nil { return [] }
        let summary = try await summaryJSON(base)
        if platforms[base] != .statuspage, let host = base.host,
           let page = try? decodeIncidentIOPage(await get(base.appendingPathComponent("proxy/\(host)"))) {
            names[base] = page.componentNames
        }
        return summary.pageComponents(names: names[base] ?? [:])
    }

    /// How many components the page `base` lists.
    public func componentTotal(_ base: URL) async throws -> Int {
        if CloudFeed(page: base) != nil { return 0 }
        return try await summaryJSON(base).pageComponents().count
    }

    /// Whether `base` is a cloud provider's page, which lists no components.
    public static func isCloudFeed(_ base: URL) -> Bool { CloudFeed(page: base) != nil }

    /// Checks that `base` serves a status page and returns the page's own name, if it has one.
    /// - Throws: network errors, `FetchError.http`, or `DecodingError` when it is not a status page.
    public func pageName(_ base: URL) async throws -> String? {
        if let feed = CloudFeed(page: base) {
            _ = try await read(feed, now: Date())
            return feed.name
        }
        return try await summaryJSON(base).page.name?.capped(80)
    }

    private func read(_ feed: CloudFeed, now: Date) async throws -> (status: PageStatus, incidents: [Incident]) {
        try feed.decode(await get(feed.url), now: now)
    }

    private func summaryJSON(_ base: URL) async throws -> StatuspageSummary {
        try decodeStatuspage(await get(base.appendingPathComponent("api/v2/summary.json")))
    }

    private func uptime(_ base: URL, summary: StatuspageSummary, only ids: Set<String>? = nil, now: Date) async throws -> Uptime? {
        if platforms[base] != .statuspage, let host = base.host {
            let start = historyStart(days: Self.historyDays, now: now)
            let iso = ISO8601DateFormatter()
            do {
                let data = try await get(base.appendingPathComponent("proxy/\(host)/component_impacts"), query: [
                    "start_at": iso.string(from: start), "end_at": iso.string(from: now),
                ])
                platforms[base] = .incidentIO
                // Names only label the tooltip; the strip is drawn without them.
                let page = try? decodeIncidentIOPage(await get(base.appendingPathComponent("proxy/\(host)")))
                if let page { names[base] = page.componentNames }
                var impacts = try decodeImpacts(data)
                if let ids { impacts.componentImpacts.removeAll { !ids.contains($0.componentId) } }
                return impacts.uptime(days: Self.historyDays, now: now, names: page?.componentNames ?? [:])
            } catch FetchError.http(404) {
                platforms[base] = .statuspage
            }
        }
        let componentIDs = summary.componentIDs.filter { ids?.contains($0) ?? true }
        var batches: [UptimeShowcase] = []
        for i in stride(from: 0, to: componentIDs.count, by: Self.showcaseBatch) {
            let ids = componentIDs[i..<min(i + Self.showcaseBatch, componentIDs.count)]
            do {
                let data = try await get(base.appendingPathComponent("uptime_showcase"), query: ["components": ids.joined(separator: ",")])
                batches.append(try decodeShowcase(data))
            } catch {
                // The page may have moved to incident.io: detect it anew next time.
                platforms[base] = nil
                throw error
            }
        }
        return showcaseUptime(batches, days: Self.historyDays, names: summary.componentNames)
    }

    /// Whether `base` looks like a status page: a HEAD of its `summary.json` or cloud feed answers 200. Cheap enough to run while typing.
    public func answers(_ base: URL) async -> Bool {
        var req = URLRequest(url: CloudFeed(page: base)?.url ?? base.appendingPathComponent("api/v2/summary.json"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "HEAD"
        return ((try? await session.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    private func get(_ url: URL, query: [String: String] = [:]) async throws -> Data {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: parts.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, resp) = try await session.bytes(for: req)
        defer { bytes.task.cancel() }
        if let code = (resp as? HTTPURLResponse)?.statusCode, !(200..<300).contains(code) {
            throw FetchError.http(code)
        }
        return try await Self.collect(bytes)
    }

    /// Off the actor: on it each byte costs about ten times more, and other polls wait.
    private nonisolated static func collect(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw FetchError.tooLarge }
            data.append(byte)
        }
        return data
    }
}

extension Result where Failure == Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
