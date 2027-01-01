import XCTest
@testable import HealthBarCore

final class StatusTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func testLevelMapping() {
        XCTAssertEqual(Level(indicator: "none"), .ok)
        XCTAssertEqual(Level(indicator: "minor"), .degraded)
        XCTAssertEqual(Level(indicator: "major"), .outage)
        XCTAssertEqual(Level(indicator: "critical"), .outage)
        XCTAssertEqual(Level(indicator: "maintenance"), .maintenance)
        XCTAssertEqual(Level(componentStatus: "operational"), .ok)
        XCTAssertEqual(Level(componentStatus: "degraded_performance"), .degraded)
        XCTAssertEqual(Level(componentStatus: "partial_outage"), .degraded)
        XCTAssertEqual(Level(componentStatus: "major_outage"), .outage)
        XCTAssertEqual(Level(componentStatus: "full_outage"), .outage)
        XCTAssertEqual(Level(componentStatus: "under_maintenance"), .maintenance)
    }

    func testProblemsFirst() {
        let failed = state(.failure(FetchError.http(500))), loading = state(nil)
        XCTAssertEqual(problemsFirst([page(.ok), failed, page(.maintenance), loading, page(.degraded), page(.outage), page(.degraded), page(.ok)]),
                       [5, 4, 6, 2, 1, 0, 3, 7])
        XCTAssertEqual(problemsFirst([]), [])
    }

    func testIconSectors() {
        XCTAssertEqual(iconSectors([.ok, .degraded, nil]), [.degraded, nil, .ok], "up to 10: one per service, worst first")
        XCTAssertEqual(iconSectors([]), [])
        let ok = [Level?](repeating: .ok, count: 60)
        XCTAssertEqual(iconSectors(ok), Array(repeating: .ok, count: 10))
        var oneDown = ok
        oneDown[30] = .outage
        XCTAssertEqual(iconSectors(oneDown).filter { $0 == .outage }.count, 1, "any problem shows")
        var many = ok
        for i in 0..<18 { many[i] = .degraded }
        for i in 18..<24 { many[i] = .outage }
        XCTAssertEqual(iconSectors(many), [.outage, .degraded, .degraded, .degraded] + Array(repeating: .ok, count: 6),
                       "proportional: 6/60 → 1, 18/60 → 3, worst first")
        XCTAssertEqual(iconSectors([Level?](repeating: nil, count: 30)), Array(repeating: nil, count: 10), "still loading")
        XCTAssertEqual(iconSectors([Level?](repeating: .outage, count: 30) + [.degraded]).count, 10, "never more than the limit")
    }

    func testStatusJSON() throws {
        let json = #"{"page":{"id":"x","name":"GitHub","url":"https://www.githubstatus.com"},"status":{"indicator":"major","description":"Partial System Outage"}}"#
        XCTAssertEqual(try decodeStatuspage(Data(json.utf8)).pageStatus, PageStatus(level: .outage, description: "Partial System Outage"))
        XCTAssertEqual(try decodeStatuspage(Data(json.utf8)).page.name, "GitHub")
    }

    func testRealStatuspageSummaries() throws {
        let gh = try decodeStatuspage(fixture("github-summary"))
        XCTAssertEqual(gh.pageStatus, PageStatus(level: .ok, description: "All Systems Operational"))
        XCTAssertEqual(gh.componentIDs.count, 12)

        let vercel = try decodeStatuspage(fixture("vercel-summary"))
        XCTAssertEqual(vercel.componentIDs.count, 59, "8 group ids left out: they expand to their children")
        XCTAssertEqual(vercel.componentNames.count, 59)
        XCTAssertEqual(vercel.componentNames["k8z1d2ll8hb3"], "CDN · ARN1 - Stockholm, Sweden")
        XCTAssertEqual(gh.componentNames.values.sorted().first, "API Requests", "no group: bare name")

        let openai = try decodeStatuspage(fixture("openai-summary")).details(uptime: nil)
        XCTAssertEqual(openai.incidents.count, 1)
        XCTAssertEqual(openai.incidents[0].stage, "monitoring")
    }

    func testScheduledMaintenanceIsNotAnIncident() throws {
        XCTAssertTrue(try decodeStatuspage(fixture("supabase-summary")).details(uptime: nil).incidents.isEmpty)
    }

    func testIncidentsAndActiveMaintenance() throws {
        let json = """
        {"page":{"url":"https://example.com"},
         "status":{"indicator":"minor","description":"Partial System Outage"},
         "incidents":[{"id":"x1","name":"Edge errors","status":"investigating","impact":"minor","shortlink":null,
           "incident_updates":[{"body":"Newest"},{"body":"Older"}]}],
         "scheduled_maintenances":[
           {"id":"m1","name":"DB upgrade","status":"in_progress","impact":"maintenance","shortlink":"https://stspg.io/m1"},
           {"id":"m2","name":"Later","status":"scheduled","impact":"maintenance","shortlink":null}]}
        """
        let s = try decodeStatuspage(Data(json.utf8)).details(uptime: nil)
        XCTAssertEqual(s.incidents.map(\.name), ["Edge errors", "DB upgrade"])
        XCTAssertEqual(s.incidents[1].stage, "in_progress")
        XCTAssertNil(s.incidents[0].since)
    }

    func testOnlyWebPageAddressesAreOpened() throws {
        for (url, web) in [("https://example.com/x", true), ("HTTP://example.com", true), ("file:///System/Applications/Calculator.app", false),
                           ("x-apple.systempreferences:com.apple.preference", false), ("javascript:alert(1)", false), ("https:///x", false)] {
            let json = #"{"page":{"url":"\#(url)"},"status":{"indicator":"none","description":""}}"#
            let details = try decodeStatuspage(Data(json.utf8)).details(uptime: nil)
            XCTAssertEqual(details.pageURL, web ? URL(string: url) : nil, url)
        }
    }

    func testIncidentStart() throws {
        let json = """
        {"page":{"url":"https://example.com"},"status":{"indicator":"minor","description":""},
         "incidents":[{"name":"A","status":"x","created_at":"2026-11-10T10:00:00.000Z","started_at":"2026-11-10T09:00:00Z"},
                      {"name":"B","status":"x","created_at":"2026-11-10T10:00:00.000Z","started_at":null},
                      {"name":"C","status":"x","created_at":"yesterday","started_at":5}],
         "scheduled_maintenances":[{"name":"D","status":"in_progress","created_at":"2026-11-01T00:00:00Z","scheduled_for":"2026-11-10T08:00:00Z"}]}
        """
        let since = try decodeStatuspage(Data(json.utf8)).details(uptime: nil).incidents.map(\.since)
        XCTAssertEqual(since, [date("2026-11-10T09:00:00Z"), date("2026-11-10T10:00:00Z"), nil, date("2026-11-10T08:00:00Z")])
    }

    private let page3 = """
        {"page":{"url":"https://example.com"},"status":{"indicator":"major","description":"Partial System Outage"},
         "components":[{"id":"g","name":"Cloud","group":true,"status":"major_outage"},
           {"id":"a","name":"Actions","group_id":"g","status":"operational"},
           {"id":"c","name":"Copilot","group_id":"g","status":"major_outage"},
           {"id":"p","name":"Pages","status":"degraded_performance"},
           {"id":"q","name":"Queue","status":"partial_outage"},
           {"id":"v","name":"Visit www.example.com for more information","status":"operational"},
           {"id":"x","name":"Odd","status":7}],
         "incidents":[{"name":"Copilot is down","status":"identified","components":[{"id":"g"},{"id":"c"}]},
                      {"name":"Unspecified","status":"investigating"}]}
        """

    func testFollowedComponents() throws {
        let page = try decodeStatuspage(Data(page3.utf8))
        XCTAssertEqual(page.pageComponents().map(\.name), ["Cloud · Actions", "Cloud · Copilot", "Pages", "Queue"])
        let calm = try XCTUnwrap(page.watched(["a"]))
        XCTAssertEqual(calm.status, PageStatus(level: .ok, description: "Operational"))
        XCTAssertEqual(calm.watching, Watching(names: ["Cloud · Actions"],
                                               elsewhere: ["Cloud · Copilot — major outage", "Pages — degraded performance", "Queue — partial outage"]))
        XCTAssertEqual(page.details(uptime: nil, watched: calm, ids: ["a"]).incidents.map(\.watched), [false, false])
        let down = try XCTUnwrap(page.watched(["a", "c"]))
        XCTAssertEqual(down.status, PageStatus(level: .outage, description: "Major Outage"))
        XCTAssertEqual(page.details(uptime: nil, watched: down, ids: ["a", "c"]).incidents.map(\.watched), [true, true])
        XCTAssertEqual(page.watched(["p", "q"])?.status.description, "Partial Outage")
        XCTAssertEqual(down.watching.elsewhere, ["Pages — degraded performance", "Queue — partial outage"], "watched ones are not elsewhere")
        XCTAssertEqual(page.watched(["a"], names: ["a": "CI · Actions"])?.watching.names, ["CI · Actions"])
        XCTAssertNil(page.watched(["a", "gone"]), "one is gone: the whole page counts")
        XCTAssertNil(page.watched(["x"]), "no readable status")
        XCTAssertEqual(page.details(uptime: nil).incidents.map(\.watched), [true, true], "whole page")
        XCTAssertEqual(page.details(uptime: nil).componentTotal, 4)
        XCTAssertEqual(page.details(uptime: nil, watched: calm, ids: ["a"]).componentTotal, 4)
    }

    func testIncidentsOfFollowedComponents() throws {
        let json = """
        {"page":{"url":"https://example.com"},"status":{"indicator":"major","description":""},
         "components":[{"id":"g","name":"Cloud","group":true},{"id":"a","name":"A","group_id":"g","status":"operational"},
                       {"id":"c","name":"C","group_id":"g","status":"major_outage"}],
         "incidents":[{"name":"Group only","status":"x","components":[{"id":"g"}]}],
         "scheduled_maintenances":[{"name":"M","status":"in_progress","components":[{"id":"c"}]}]}
        """
        let page = try decodeStatuspage(Data(json.utf8))
        let flags = { (ids: Set<String>) in page.details(uptime: nil, watched: page.watched(ids), ids: ids).incidents.map(\.watched) }
        XCTAssertEqual(flags(["a"]), [false, false])
        XCTAssertEqual(flags(["c"]), [true, true])
    }

    /// Answers by path; counts the requests.
    private final class Stub: URLProtocol {
        static var bodies: [String: String] = [:]
        static var asked: [String] = []
        /// Status by path for answers with a body; 200 if absent.
        static var codes: [String: Int] = [:]
        static func fetcher() -> StatusFetcher {
            let setup = URLSessionConfiguration.ephemeral
            setup.protocolClasses = [Stub.self]
            return StatusFetcher(session: URLSession(configuration: setup))
        }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let url = request.url!, body = Self.bodies[url.path]
            Self.asked.append(url.path + (url.query.map { "?" + $0 } ?? ""))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: body == nil ? 404 : Self.codes[url.path] ?? 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((body ?? "").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Answers after a moment (longer for hosts starting with "late", by their number), or times out for "silent" ones; counts the requests running at once.
    private final class Slow: URLProtocol {
        static let lock = NSLock()
        /// `last`: how many ran when the last one started.
        static var running = 0, most = 0, last = 0, asked = 0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Self.lock.withLock { Self.asked += 1; Self.running += 1; Self.last = Self.running; Self.most = max(Self.most, Self.running) }
            let host = request.url!.host!, silent = host.hasPrefix("silent")
            let late = host.hasPrefix("late") ? Double(host.filter(\.isNumber))! * 0.005 : 0
            DispatchQueue.global().asyncAfter(deadline: .now() + (silent ? 0.3 : 0.03 + late)) { [self] in
                Self.lock.withLock { Self.running -= 1 }
                if silent { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"page":{"url":"https://example.com"},"status":{"indicator":"none","description":"D"},"components":[{"id":"a","name":"A","status":"operational"}]}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        static func fetcher() -> StatusFetcher {
            let setup = URLSessionConfiguration.ephemeral
            setup.protocolClasses = [Slow.self]
            return StatusFetcher(session: URLSession(configuration: setup))
        }
        /// Reads all `hosts` at once, each `times` in a row; returns how many were read, or -1 when it takes over 10 s:
        /// a lost place in the queue leaves reads waiting for ever.
        static func read(_ hosts: [String], _ fetcher: StatusFetcher, times: Int = 1) async -> Int {
            lock.withLock { if running == 0 { most = 0; asked = 0 } }
            let reads = Task {
                await withTaskGroup(of: Bool.self) { group in
                    for host in hosts {
                        group.addTask {
                            for _ in 0..<times {
                                guard (try? await fetcher.componentTotal(URL(string: "https://\(host).example.com")!)) == 1 else { return false }
                            }
                            return true
                        }
                    }
                    return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
                }
            }
            let done = XCTestExpectation(description: "read")
            Task { _ = await reads.value; done.fulfill() }
            return await XCTWaiter().fulfillment(of: [done], timeout: 10) == .completed ? await reads.value : -1
        }
    }

    func testEightRequestsAtOnce() async {
        let fetcher = Slow.fetcher(), hosts = (0..<30).map { "s\($0)" }
        for _ in 1...2 {
            let read = await Slow.read(hosts, fetcher)
            XCTAssertEqual(read, 30)
            XCTAssertEqual(Slow.most, 8)
        }
    }

    func testOneSilentPageKeepsTheLimit() async {
        let read = await Slow.read(["silent"] + (0..<100).map { "s\($0)" }, Slow.fetcher())
        XCTAssertEqual(read, 100)
        XCTAssertEqual(Slow.most, 8)
    }

    func testNoInternetStartsTheWholeQueue() async {
        let fetcher = Slow.fetcher()
        var read = await Slow.read((0..<30).map { "silent\($0)" }, fetcher)
        XCTAssertEqual(read, 0)
        XCTAssertEqual(Slow.asked, 30)
        XCTAssertGreaterThan(Slow.most, 8, "the rest are not tried in turn")
        read = await Slow.read((0..<30).map { "s\($0)" }, fetcher)
        XCTAssertEqual(read, 30)
        XCTAssertEqual(Slow.most, 8, "the limit is back")
    }

    func testEightSilentPagesLeaveTheRest() async throws {
        let fetcher = Slow.fetcher()
        async let silent = Slow.read((0..<8).map { "silent\($0)" }, fetcher)
        try await Task.sleep(nanoseconds: 100_000_000)
        let read = await Slow.read((0..<60).map { "late\($0)" }, fetcher, times: 2), unread = await silent
        XCTAssertEqual(read, 60)
        XCTAssertEqual(unread, 0)
        XCTAssertGreaterThan(Slow.most, 8, "all start at once")
        XCTAssertLessThanOrEqual(Slow.last, 8, "the limit is back for their second requests")
    }

    func testPollingFollowedComponents() async throws {
        let fetcher = Stub.fetcher()
        Stub.bodies = ["/api/v2/summary.json": page3, "/uptime_showcase": #"{"values":[{"component":"a","thirty":99.5}],"timelines":{"a":{"days":[{"date":"2026-12-01","outages":{}}]}}}"#]
        let now = date("2026-12-31T12:00:00Z"), url = URL(string: "https://example.com")!
        var state = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["a"]), ServiceState(), force: false, now: now)
        XCTAssertEqual(try state.status?.get().level, .ok)
        XCTAssertEqual(state.details?.uptime?.percent, 99.5)
        XCTAssertTrue(Stub.asked.contains("/uptime_showcase?components=a"), "the strip is of the followed components")
        Stub.asked = []
        state = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["a"]), state, force: false, now: now.addingTimeInterval(60))
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "one request between strips")
        XCTAssertEqual(state.details?.uptime?.percent, 99.5, "the strip is kept")
        state = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["gone"]), state, force: false, now: now.addingTimeInterval(120))
        XCTAssertEqual(try state.status?.get().level, .outage, "whole page")
        XCTAssertNil(state.details?.watching)
        Stub.asked = []
        state.known = .ok
        state = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["a"]), state, force: false, now: now.addingTimeInterval(180))
        XCTAssertTrue(Stub.asked.contains("/uptime_showcase?components=a"), "back to the selection: its own strip")
    }

    func testPollingWholePage() async throws {
        let fetcher = Stub.fetcher()
        let summary = { (indicator: String, incidents: String) in
            #"{"page":{"url":"https://example.com"},"status":{"indicator":"\#(indicator)","description":"D"},"components":[{"id":"a","name":"A","status":"operational"}],"incidents":[\#(incidents)]}"#
        }
        let strip = { (percent: Double) in #"{"values":[{"component":"a","thirty":\#(percent)}],"timelines":{"a":{"days":[{"date":"2026-12-01","outages":{}}]}}}"# }
        let service = ServiceConfig(name: "E", url: URL(string: "https://example.com")!), start = date("2026-12-31T12:00:00Z")
        func poll(_ state: ServiceState, minute: Double, force: Bool = false) async -> ServiceState {
            Stub.asked = []
            return await fetcher.poll(service, state, force: force, now: start.addingTimeInterval(minute * 60))
        }
        Stub.bodies = ["/api/v2/summary.json": summary("none", ""), "/uptime_showcase": strip(99.5)]
        var state = await poll(ServiceState(), minute: 0)
        XCTAssertEqual(state.details?.uptime?.percent, 99.5)

        Stub.bodies["/api/v2/summary.json"] = summary("none", #"{"name":"New","status":"investigating"}"#)
        state = await poll(state, minute: 1)
        XCTAssertEqual(state.details?.incidents.map(\.name), ["New"], "seen at once though the page stays green")
        XCTAssertEqual(try state.status?.get().level, .ok)
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "one request between strips")

        Stub.bodies["/api/v2/summary.json"] = nil
        state = await poll(state, minute: 2)
        XCTAssertThrowsError(try state.status?.get())
        XCTAssertEqual(state.known, .ok)

        Stub.bodies = ["/api/v2/summary.json": summary("major", ""), "/uptime_showcase": "busy"]
        state = await poll(state, minute: 3)
        XCTAssertEqual(try state.status?.get().level, .outage)
        XCTAssertEqual(state.details?.incidents, [], "not the ones read before")
        XCTAssertTrue(Stub.asked.contains("/uptime_showcase?components=a"), "another level: the strip is due")
        XCTAssertEqual(state.details?.uptime?.percent, 99.5, "a failed strip read keeps the strip")

        Stub.bodies["/proxy/example.com/component_impacts"] = #"{"component_impacts":[]}"#
        state = await poll(state, minute: 7)
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "not yet 5 minutes")
        state = await poll(state, minute: 8)
        XCTAssertEqual(state.details?.uptime?.percent, 100, "the page moved to incident.io")
        state = await poll(state, minute: 67)
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "not yet an hour")
        state = await poll(state, minute: 67, force: true)
        XCTAssertGreaterThan(Stub.asked.count, 1, "forced")

        Stub.bodies["/proxy/example.com/component_impacts"] = nil
        let narrowed = ServiceConfig(name: "E", url: service.url, components: ["a"])
        state = await fetcher.poll(narrowed, state, force: false, now: start.addingTimeInterval(68 * 60))
        XCTAssertNotNil(state.details?.watching)
        XCTAssertNil(state.details?.uptime, "the kept strip was of the whole page")

        Stub.bodies["/uptime_showcase"] = nil
        state = await poll(state, minute: 69)
        XCTAssertTrue(Stub.asked.contains("/uptime_showcase?components=a"), "back to the whole page")
        state = await poll(state, minute: 128)
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "refused with 404: not yet an hour")
        state = await poll(state, minute: 129)
        XCTAssertGreaterThan(Stub.asked.count, 1)

        Stub.bodies["/uptime_showcase"] = strip(99.5)
        Stub.codes = ["/uptime_showcase": 429]
        defer { Stub.codes = [:] }
        state = await poll(state, minute: 130, force: true)
        Stub.codes = [:]
        state = await poll(state, minute: 134)
        XCTAssertEqual(Stub.asked, ["/api/v2/summary.json"], "too many requests: not yet 5 minutes")
        state = await poll(state, minute: 135)
        XCTAssertEqual(state.details?.uptime?.percent, 99.5, "too many requests: asked again in 5 minutes")
    }

    func testAnswerTooLarge() async throws {
        let fetcher = Stub.fetcher(), url = URL(string: "https://example.com")!
        let page = #"{"page":{"name":"\#(String(repeating: "n", count: 100))","url":"https://example.com"},"status":{"indicator":"none","description":""}}"#
        Stub.bodies = ["/api/v2/summary.json": page + String(repeating: " ", count: StatusFetcher.maxBytes - page.utf8.count)]
        let name = try await fetcher.pageName(url)
        XCTAssertEqual(name, String(repeating: "n", count: 80) + "…")
        Stub.bodies["/api/v2/summary.json"]! += " "
        do { _ = try await fetcher.pageName(url); XCTFail("read whole") } catch FetchError.tooLarge {}
    }

    func testUnreadableEntriesAreSkipped() throws {
        let json = #"{"page":{"url":"https://a.com"},"status":{"indicator":"minor","description":"D"},"components":[{"id":"a","name":null,"status":"operational"},{"id":"b","name":"B","status":"operational"}],"incidents":[{"name":null},{"name":"I","status":"s"}],"scheduled_maintenances":[{"name":null}]}"#
        let page = try decodeStatuspage(Data(json.utf8))
        XCTAssertEqual(page.pageStatus.level, .degraded)
        XCTAssertEqual(page.pageComponents().map(\.id), ["b"])
        XCTAssertEqual(page.details(uptime: nil).incidents.map(\.name), ["I"])
    }

    func testLongTextFromPagesIsCut() throws {
        let long = String(repeating: "x", count: 1000)
        let summary = try decodeStatuspage(Data(#"{"page":{"url":"https://a.com"},"status":{"indicator":"none","description":""},"components":[{"id":"a","name":"A","status":"operational"},{"id":"b","name":"\#(long)","status":"\#(long)"}]}"#.utf8))
        XCTAssertEqual(summary.pageComponents().map(\.name.count), [1, 201])
        XCTAssertEqual(summary.watched(["a"])?.watching.elsewhere.map(\.count), [201 + 3 + 81])
        let io = try decodeIncidentIOPage(Data(#"{"summary":{"structure":{"items":[{"component":{"component_id":"a","name":"\#(long)"}},{"group":{"name":"G","components":[{"component_id":"b","name":"\#(long)"}]}}]}}}"#.utf8))
        XCTAssertEqual(io.componentNames.mapValues(\.count), ["a": 201, "b": 201])
        let outage = Outage(component: long, status: long, seconds: 1)
        XCTAssertEqual([outage.component.count, outage.status.count], [201, 81])
        XCTAssertEqual(Incident(name: "", stage: long).stage.count, 301)
        XCTAssertEqual(("x" + String(repeating: "\u{301}", count: 1000)).capped(3).unicodeScalars.count, 4)
        XCTAssertEqual(PageStatus(level: .ok, description: long).description.count, 81)
        XCTAssertEqual(Incident(name: long, stage: long).name.count, 301)
        XCTAssertEqual("abc".capped(3), "abc")
    }

    func testFollowedComponentsOnIncidentIO() async throws {
        let fetcher = Stub.fetcher(), url = URL(string: "https://io.example.com")!
        Stub.bodies = [
            "/api/v2/summary.json": #"{"page":{"url":"https://io.example.com"},"status":{"indicator":"none","description":""},"components":[{"id":"a","name":"eu","status":"operational"},{"id":"b","name":"eu","status":"operational"}]}"#,
            "/proxy/io.example.com": #"{"summary":{"structure":{"items":[{"group":{"name":"Auth","components":[{"component_id":"a","name":"eu"}]}},{"group":{"name":"Storage","components":[{"component_id":"b","name":"eu"}]}}]}}}"#,
            "/proxy/io.example.com/component_impacts": #"{"component_impacts":[{"component_id":"b","start_at":"2026-12-30T00:00:00Z","end_at":"2026-12-31T00:00:00Z","status":"full_outage"}]}"#,
        ]
        let total = try await fetcher.componentTotal(url), cloud = try await fetcher.componentTotal(URL(string: "https://status.dev.azure.com")!)
        XCTAssertEqual([total, cloud], [2, 0])
        let offered = try await fetcher.components(url)
        XCTAssertEqual(offered.map(\.name), ["Auth · eu", "Storage · eu"], "the summary alone gives two of the same")
        let now = date("2026-12-31T12:00:00Z")
        let a = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["a"]), ServiceState(), force: false, now: now)
        XCTAssertEqual(a.details?.uptime?.percent, 100, "b's outage is not a's")
        XCTAssertEqual(a.details?.watching?.names, ["Auth · eu"])
        let b = await fetcher.poll(ServiceConfig(name: "E", url: url, components: ["b"]), ServiceState(), force: false, now: now)
        XCTAssertLessThan(try XCTUnwrap(b.details?.uptime?.percent), 100)
    }

    func testFollowedComponentsInConfig() throws {
        let read = { (s: String) in try JSONDecoder().decode(ServiceConfig.self, from: Data(s.utf8)).components }
        XCTAssertNil(try read(#"{"name":"A","url":"https://a.com"}"#))
        XCTAssertNil(try read(#"{"name":"A","url":"https://a.com","components":[]}"#))
        let config = Config(ungrouped: [ServiceConfig(name: "A", url: URL(string: "https://a.com")!, components: ["x"])], groups: [])
        XCTAssertEqual(try Config.importing(config.exported()).ungrouped.first?.components, ["x"])
    }

    func testIncidentAge() {
        let now = date("2026-12-31T12:00:00Z")
        for (seconds, text) in [(-5, nil), (10, "1 min"), (35 * 60 + 59, "35 min"), (3600, "1 h"), (47 * 3600, "47 h"), (48 * 3600, "2 d")] as [(Double, String?)] {
            XCTAssertEqual(age(since: now.addingTimeInterval(-seconds), now: now), text, "\(seconds)")
        }
        var incident = Incident(name: "Slow", stage: "investigating")
        XCTAssertEqual(incident.line(now: now), "Slow — investigating")
        incident.since = date("2026-12-31T11:25:00Z")
        XCTAssertEqual(incident.line(now: now), "Slow — investigating · 35 min")
    }

    func testPingHosts() {
        XCTAssertEqual(NetworkCheck.hosts(from: " 1.1.1.1,8.8.8.8  router.local "), ["1.1.1.1", "8.8.8.8", "router.local"])
        for bad in ["", " , ", "-f", "1.1.1.1 -s", "a;b", "::1", "1.1.1.256", "10.0.0", "1.1.1.1.1", String(repeating: "a", count: 254), "1.1.1.1\0", "1 2 3 4 5 6"] {
            XCTAssertNil(NetworkCheck.hosts(from: bad), bad)
        }
    }

    func testPingReplies() async {
        let one = await NetworkCheck.anyReplies(["192.0.2.1", "127.0.0.1"]), none = await NetworkCheck.anyReplies(["192.0.2.1"])
        XCTAssertTrue(one)
        XCTAssertFalse(none, "192.0.2.0/24 is reserved for documentation")
    }

    func testNetworkSettingsInConfig() throws {
        let old = try JSONDecoder().decode(Config.self, from: Data(#"{"refreshSeconds":60,"groups":[]}"#.utf8))
        XCTAssertFalse(old.showsNetwork)
        XCTAssertEqual(old.pingHosts, ["1.1.1.1", "8.8.8.8"])
        var set = old
        set.showsNetwork = true
        set.pingHosts = ["10.0.0.1"]
        let read = try Config.importing(set.exported())
        XCTAssertTrue(read.showsNetwork)
        XCTAssertEqual(read.pingHosts, ["10.0.0.1"])
        let hostile = try Config.importing(Data(#"{"refreshSeconds":60,"groups":[],"pingHosts":["-f"]}"#.utf8))
        XCTAssertEqual(hostile.pingHosts, ["1.1.1.1", "8.8.8.8"])
    }

    private func state(_ status: Result<PageStatus, Error>?) -> ServiceState {
        var state = ServiceState()
        state.status = status
        return state
    }

    private func page(_ level: Level) -> ServiceState { state(.success(PageStatus(level: level, description: ""))) }

    func testNoInternet() {
        let offline = state(.failure(URLError(.notConnectedToInternet))), slow = state(.failure(URLError(.timedOut)))
        XCTAssertTrue(noInternet([offline, offline], online: nil))
        XCTAssertFalse(noInternet([offline, slow], online: nil), "a timeout alone may be the service's fault")
        XCTAssertTrue(noInternet([offline, slow], online: false))
        XCTAssertFalse(noInternet([offline], online: true))
        XCTAssertFalse(noInternet([slow, page(.ok)], online: false), "ping blocked, services reachable")
        XCTAssertFalse(noInternet([slow, state(.failure(FetchError.http(500)))], online: false), "a server answered")
        XCTAssertFalse(noInternet([offline, state(nil)], online: false), "still loading")
        XCTAssertFalse(noInternet([], online: false))
    }

    func testRecoveryWatch() {
        let services = ["a", "b", "c"].map { ServiceConfig(name: $0, url: URL(string: "https://\($0).com")!) }
        func states(_ a: ServiceState, _ b: ServiceState, _ c: ServiceState) -> [URL: ServiceState] {
            [services[0].url: a, services[1].url: b, services[2].url: c]
        }
        let ok = page(.ok), down = page(.outage), failed = state(.failure(URLError(.timedOut)))
        var watch = RecoveryWatch()
        XCTAssertNil(watch.update(services, states(down, page(.degraded), page(.maintenance))))
        XCTAssertNil(watch.update(services, states(ok, page(.degraded), ok)), "b still down")
        XCTAssertNil(watch.update(services, states(ok, failed, ok)), "unreadable is not recovered")
        XCTAssertNil(watch.update(services, [:]), "refresh clears the states")
        XCTAssertNil(watch.update(services, states(ok, page(.maintenance), down)), "c went down meanwhile")
        XCTAssertEqual(watch.update(services, states(ok, ok, ok)), ["a", "b", "c"])
        var early = RecoveryWatch()
        XCTAssertNil(early.update(services, [:]), "started during a refresh")
        XCTAssertNil(early.update(services, states(down, ok, ok)))
        XCTAssertEqual(early.update(services, states(ok, ok, ok)), ["a"])
        var again = RecoveryWatch()
        XCTAssertNil(again.update(services, states(down, down, ok)))
        XCTAssertNil(again.update(services, states(ok, down, ok)))
        XCTAssertNil(again.update(services, states(down, down, ok)), "a fails again")
        XCTAssertEqual(again.update(services, states(ok, ok, ok)), ["a", "b"], "named once")
        var refreshed = RecoveryWatch(down: [services[0].url])
        XCTAssertNil(refreshed.update(services, [:]), "started during a refresh")
        XCTAssertNil(refreshed.update(services, states(failed, ok, ok)), "known to be down before, and not read since")
        XCTAssertEqual(refreshed.update(services, states(ok, ok, ok)), ["a"])
        let twins = ["a", "b"].map { ServiceConfig(name: "Status", url: URL(string: "https://\($0).com")!) }
        var same = RecoveryWatch()
        XCTAssertNil(same.update(twins, states(down, down, ok)))
        XCTAssertEqual(same.update(twins, states(ok, ok, ok)), ["Status", "Status"])
        var narrowed = RecoveryWatch()
        XCTAssertNil(narrowed.update(services, states(down, ok, ok)))
        narrowed.forget(services[0].url)
        XCTAssertNil(narrowed.update(services, states(failed, ok, ok)), "not read since")
        XCTAssertEqual(narrowed.update(services, states(ok, ok, ok)), [], "another choice of components is not a recovery")
        var deleted = RecoveryWatch()
        XCTAssertNil(deleted.update(services, states(down, ok, ok)))
        XCTAssertEqual(deleted.update(Array(services.dropFirst()), states(down, ok, ok)), [], "a deleted: nothing to report")
    }

    func testShowcaseUptimeTakesWorstComponentPerDay() throws {
        let a = """
        {"components":{"a":"<svg/>"},"values":[{"component":"a","ninety":99.9,"sixty":99.9,"thirty":99.95}],
         "timelines":{"a":{"component":{},"days":[
           {"date":"2026-11-08","outages":{},"related_events":[]},
           {"date":"2026-11-09","outages":{"p":600},"related_events":[]},
           {"date":"2026-11-10","outages":{},"related_events":[]}]}}}
        """
        let b = """
        {"components":{},"values":[{"component":"b","ninety":100,"sixty":100,"thirty":99.5}],
         "timelines":{"b":{"component":{"code":"b","name":"Pages"},"days":[
           {"date":"2026-11-08","outages":{"m":411},"related_events":[]},
           {"date":"2026-11-09","outages":{},"related_events":[]},
           {"date":"2026-11-10","outages":{"p":5,"m":0},"related_events":[]}]}}}
        """
        let batches = try [a, b].map { try decodeShowcase(Data($0.utf8)) }
        let u = try XCTUnwrap(showcaseUptime(batches, days: 3, names: ["a": "Git · Push"], calendar: utc))
        XCTAssertEqual(u.days.map(\.level), [.outage, .degraded, .degraded])
        XCTAssertEqual(u.percent, 99.5)
        XCTAssertEqual(u.days[0].date, date("2026-11-08T00:00:00Z"))
        XCTAssertEqual(u.days[0].outages, [Outage(component: "Pages", status: "major_outage", seconds: 411)], "showcase name when not in names")
        XCTAssertEqual(u.days[1].outages, [Outage(component: "Git · Push", status: "partial_outage", seconds: 600)])
        XCTAssertEqual(u.days[2].outages.map(\.seconds), [5], "zero-second outages are dropped")
        XCTAssertEqual(showcaseUptime(batches, days: 2)?.days.map(\.level), [.degraded, .degraded], "keeps the newest days")
        XCTAssertNil(showcaseUptime([], days: 3))
    }

    func testIncidentIOImpactsUptime() throws {
        let json = """
        {"component_impacts":[
          {"id":"1","component_id":"c1","start_at":"2026-11-08T23:00:00.5Z","end_at":"2026-11-09T01:00:00.5Z","status":"full_outage","status_page_incident_id":"i1"},
          {"id":"2","component_id":"c2","start_at":"2026-11-10T10:00:00.03Z","end_at":null,"status":"partial_outage","status_page_incident_id":"i2"},
          {"id":"3","component_id":"c3","start_at":"2026-11-07T10:00:00Z","end_at":"2026-11-07T11:00:00Z","status":"full_outage","status_page_incident_id":"i3"}],
         "component_uptimes":[],"incident_links":[]}
        """
        let u = try decodeImpacts(Data(json.utf8)).uptime(days: 3, now: date("2026-11-10T12:00:00Z"), names: ["c1": "APIs · Chat"], calendar: utc)
        XCTAssertEqual(u.days.map(\.level), [.outage, .outage, .degraded], "c3 ended before the window")
        XCTAssertEqual(u.days.map(\.date), [date("2026-11-08T00:00:00Z"), date("2026-11-09T00:00:00Z"), date("2026-11-10T00:00:00Z")])
        XCTAssertEqual(u.days[0].outages.map(\.component), ["APIs · Chat"])
        XCTAssertEqual(u.days[0].outages[0].seconds, 3599.5, accuracy: 0.01, "split at midnight")
        XCTAssertEqual(u.days[1].outages[0].seconds, 3600.5, accuracy: 0.01)
        XCTAssertEqual(u.days[2].outages.map(\.component), ["c2"], "id when the name is unknown")
        XCTAssertEqual(u.days[2].outages[0].status, "partial_outage")
        XCTAssertEqual(u.days[2].outages[0].seconds, 7199.97, accuracy: 0.01, "ongoing: counted up to now")
        // window 60 h; worst component c1 down 2 h (c2: 2 h × 0.3)
        XCTAssertEqual(u.percent, 100 * (1 - 2.0 / 60), accuracy: 0.001)
    }

    func testIncidentIOComponentNames() throws {
        let json = """
        {"summary":{"name":"Supabase","structure":{"items":[
          {"group":{"id":"g1","name":"Branching","hidden":false,"components":[{"component_id":"c1","name":"ap-east-1","hidden":false}]}},
          {"component":{"component_id":"c2","name":"Auth","hidden":false}}]}}}
        """
        XCTAssertEqual(try decodeIncidentIOPage(Data(json.utf8)).componentNames, ["c1": "Branching · ap-east-1", "c2": "Auth"])
    }

    func testDayOrdersOutagesBySeverityThenDuration() {
        let day = UptimeDay(date: Date(), outages: [
            Outage(component: "a", status: "partial_outage", seconds: 900),
            Outage(component: "b", status: "major_outage", seconds: 60),
            Outage(component: "c", status: "partial_outage", seconds: 1800),
        ])
        XCTAssertEqual(day.outages.map(\.component), ["b", "c", "a"])
        XCTAssertEqual(day.level, .outage)
        XCTAssertEqual(UptimeDay(date: Date(), outages: []).level, .ok)
    }

    func testDetailsSchedule() {
        let t0 = date("2026-11-10T12:00:00Z")
        func due(_ prev: Level?, _ cur: Level, after minutes: Double?) -> Bool {
            stripDue(previous: prev, current: cur, lastRead: minutes.map { _ in t0 }, now: t0.addingTimeInterval((minutes ?? 0) * 60))
        }
        XCTAssertTrue(due(nil, .ok, after: 1), "first status read")
        XCTAssertTrue(due(.ok, .ok, after: nil), "never fetched")
        XCTAssertTrue(due(.ok, .degraded, after: 1), "status changed")
        XCTAssertTrue(due(.degraded, .ok, after: 1), "recovered")
        XCTAssertFalse(due(.ok, .ok, after: 59))
        XCTAssertTrue(due(.ok, .ok, after: 60))
        XCTAssertFalse(due(.degraded, .degraded, after: 15), "no faster schedule while not OK")
        XCTAssertFalse(due(.degraded, .degraded, after: 59))
        XCTAssertTrue(due(.degraded, .degraded, after: 60))
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "HealthBarTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func scratchFile(_ contents: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("services.json")
        if let contents { try Data(contents.utf8).write(to: file) }
        return file
    }

    func testConfigDefaultsWhenNothingStoredOrImported() throws {
        let defaults = scratchDefaults()
        XCTAssertEqual(Config.load(from: defaults, legacyFile: try scratchFile(nil)), .default)
        XCTAssertNotNil(defaults.data(forKey: Config.defaultsKey), "stored on first load")
    }

    func testDefaultShowsTheOriginalFive() {
        XCTAssertEqual(Config.default.services.map(\.name), ["GitHub", "OpenAI", "Claude", "Vercel", "Supabase"])
        let urls = Config.catalog.flatMap(\.services).map(\.url)
        XCTAssertEqual(Set(urls).count, urls.count, "no page listed twice")
    }

    func testConfigImportsLegacyFileOnce() throws {
        let defaults = scratchDefaults()
        let file = try scratchFile(#"{"refreshSeconds":50,"services":[{"name":"Mine","url":"https://status.npmjs.org"},{"name":"X","url":"https://x.example"}]}"#)
        let imported = Config.load(from: defaults, legacyFile: file)
        XCTAssertEqual(imported.refreshSeconds, 60)
        XCTAssertEqual(imported.services.map(\.name), ["X", "npm"], "exactly the legacy pages; catalog names win")
        XCTAssertEqual(imported.ungrouped.map(\.name), ["X"], "pages outside the catalog go outside the groups")

        try Data(#"{"refreshSeconds":900,"services":[]}"#.utf8).write(to: file)
        XCTAssertEqual(Config.load(from: defaults, legacyFile: file), imported, "the file is not read again")
    }

    func testConfigMalformedLegacyFileFallsBackToDefault() throws {
        XCTAssertEqual(Config.load(from: scratchDefaults(), legacyFile: try scratchFile("{")), .default)
    }

    func testConfigSaveRoundTrip() throws {
        let defaults = scratchDefaults()
        var config = Config.default
        config.refreshSeconds = 300
        config.groups.swapAt(0, 1)
        config.groups[0].services[0].enabled = false
        let mine = config.addGroup(named: "Mine")
        config.add(ServiceConfig(name: "Y", url: URL(string: "https://y.example")!), toGroup: mine)
        config.save(to: defaults)
        XCTAssertEqual(Config.load(from: defaults, legacyFile: try scratchFile(nil)), config)
    }

    func testStoredConfigGainsNewCatalogPagesDisabled() {
        let new = ServiceConfig(name: "New", url: URL(string: "https://new.example")!, enabled: true)
        let catalog = Config.catalog + [ServiceGroup(name: "Fresh", services: [new])]
        var trimmed = Config.default
        trimmed.groups[0].services.removeLast()
        let merged = trimmed.addingMissing(from: catalog)
        XCTAssertEqual(merged.groups.last, ServiceGroup(name: "Fresh", services: [ServiceConfig(name: "New", url: new.url, enabled: false)]))
        var renamed = Config.default
        renamed.groups[0].name = "Renamed"
        XCTAssertEqual(renamed.addingMissing(from: Config.catalog).groups.count, Config.catalog.count, "matched by id, not name")
        XCTAssertEqual(merged.groups[0].services.last?.url, Config.catalog[0].services.last?.url, "re-added to its group")
        XCTAssertEqual(merged.services, Config.default.services, "nothing new is shown")
    }

    func testUserGroups() throws {
        var config = Config.default
        let id = config.addGroup(named: "Mine")
        let page = ServiceConfig(name: "Z", url: URL(string: "https://z.example")!)
        config.add(page, toGroup: id)
        XCTAssertEqual(config.groups.last?.services, [page])
        XCTAssertTrue(Config.isCustom(page.url))
        XCTAssertFalse(Config.isCustom(URL(string: "https://www.githubstatus.com")!))
        XCTAssertEqual(config.services.last, page)

        let old = try JSONDecoder().decode(ServiceGroup.self, from: Data(#"{"name":"AI","services":[]}"#.utf8))
        XCTAssertEqual(old.id, "AI", "stored before ids: the name")
    }

    func testReplacingAService() {
        var c = Config.default
        let gh = c.groups[0].services[0]
        var renamed = gh
        renamed.name = "GH"
        c.replace(gh.url, with: renamed, inGroup: "Git, CI")
        XCTAssertEqual(c.groups[0].services[0], renamed, "same group: in place")

        let mine = c.addGroup(named: "Mine")
        c.replace(gh.url, with: renamed, inGroup: mine)
        XCTAssertEqual(c.groups.last?.services, [renamed], "other group: moved to its end")
        XCTAssertEqual(c.group(of: gh.url), mine)
        XCTAssertFalse(c.groups[0].services.contains(renamed))
    }

    func testUngroupedServices() throws {
        let url = { (name: String) in Config.catalog.flatMap(\.services).first { $0.name == name }!.url }
        var c = Config.default
        let solo = ServiceConfig(name: "Solo", url: URL(string: "https://solo.example")!)
        c.add(solo, toGroup: Config.noGroup)
        XCTAssertEqual(c.services.first, solo, "ungrouped come first")
        XCTAssertEqual(c.group(of: solo.url), Config.noGroup)

        let gh = c.groups[0].services[0]
        c.replace(gh.url, with: gh, inGroup: Config.noGroup)
        XCTAssertEqual(c.ungrouped.map(\.name), ["Solo", "GitHub"], "moved out of a group")
        c.replace(solo.url, with: solo, inGroup: "AI")
        XCTAssertEqual(c.groups[1].services.last, solo)

        let mine = c.addGroup(named: "Mine")
        c.replace(solo.url, with: solo, inGroup: mine)
        c.removeGroup(mine, keepingServices: true)
        XCTAssertEqual(c.ungrouped.last, solo, "kept: moved outside the groups")
        let other = c.addGroup(named: "Other")
        c.replace(solo.url, with: solo, inGroup: other)
        c.removeGroup(other, keepingServices: false)
        XCTAssertFalse(c.contains(solo.url))

        c.remove(url("GitHub"))
        XCTAssertFalse(c.contains(url("GitHub")))
        XCTAssertFalse(c.addingMissing(from: Config.catalog).contains(url("GitHub")), "a deleted catalog page stays deleted")
        c.removeGroup("AI", keepingServices: false)
        XCTAssertFalse(c.addingMissing(from: Config.catalog).groups.contains { $0.id == "AI" }, "nor does a deleted catalog group")

        let stored = try JSONDecoder().decode(Config.self, from: Data(#"{"refreshSeconds":60,"groups":[]}"#.utf8))
        XCTAssertEqual(stored.ungrouped, [], "stored before ungrouped existed")
    }

    func testShiftingServicesAndGroups() {
        var c = Config.default
        let gh = c.groups[0].services[0].url, bb = c.groups[0].services[1].url
        c.shift(gh, by: 1)
        XCTAssertEqual(c.groups[0].services.prefix(2).map(\.url), [bb, gh])
        c.shift(gh, by: -5)
        XCTAssertEqual(c.groups[0].services.first?.url, gh, "stops at the top")
        XCTAssertEqual(c.position(of: gh)?.index, 0)
        XCTAssertEqual(c.position(of: gh)?.count, c.groups[0].services.count)
        c.shiftGroup("AI", by: -1)
        XCTAssertEqual(c.groups.prefix(2).map(\.id), ["AI", "Git, CI"])
        c.shiftGroup("AI", by: -1)
        XCTAssertEqual(c.groups.first?.id, "AI", "stops at the top")
    }

    func testExportImportRoundTrip() throws {
        var c = Config.default
        c.refreshSeconds = 300
        c.groups[0].services[1].enabled = true
        c.add(ServiceConfig(name: "Solo", url: URL(string: "https://solo.example")!), toGroup: Config.noGroup)
        c.remove(c.groups[1].services[0].url)
        XCTAssertEqual(try Config.importing(c.exported()), c)

        let legacy = Data(#"{"refreshSeconds":45,"services":[{"name":"X","url":"https://x.example"}]}"#.utf8)
        XCTAssertEqual(try Config.importing(legacy).services.map(\.name), ["X"], "0.2.x files import too")
        XCTAssertThrowsError(try Config.importing(Data("{}".utf8)))
    }

    func testUnreadableStoredConfigIsKept() throws {
        let defaults = scratchDefaults()
        let newer = Data(#"{"refreshSeconds":"60","groups":[]}"#.utf8)
        defaults.set(newer, forKey: Config.defaultsKey)
        XCTAssertEqual(Config.load(from: defaults, legacyFile: try scratchFile(nil)), .default)
        XCTAssertEqual(defaults.data(forKey: Config.unreadableKey), newer, "kept before it is replaced")
    }

    func testImportDropsRepeatedAddresses() throws {
        let legacy = Data(#"{"refreshSeconds":60,"services":[{"name":"X","url":"https://x.example"},{"name":"X2","url":"https://x.example"}]}"#.utf8)
        XCTAssertEqual(try Config.importing(legacy).ungrouped.map(\.name), ["X"])
        var c = Config.default
        c.add(ServiceConfig(name: "Dup", url: c.groups[0].services[0].url), toGroup: Config.noGroup)
        let back = try Config.importing(c.exported())
        XCTAssertEqual(back.ungrouped.map(\.name), ["Dup"], "first one wins")
        XCTAssertFalse(back.groups[0].services.contains { $0.url == c.groups[0].services[0].url })
    }

    func testPageURLFromTypedText() {
        XCTAssertEqual(ServiceConfig.pageURL(from: " status.example.com/ ")?.absoluteString, "https://status.example.com")
        XCTAssertEqual(ServiceConfig.pageURL(from: "http://x.example//")?.absoluteString, "http://x.example")
        XCTAssertEqual(ServiceConfig.pageURL(from: "https://example.com/status")?.absoluteString, "https://example.com/status")
        XCTAssertNil(ServiceConfig.pageURL(from: ""))
        XCTAssertNil(ServiceConfig.pageURL(from: "ftp://x.example"))
        XCTAssertNil(ServiceConfig.pageURL(from: "not a url"))
    }

    func testRefreshIntervalSnapsToChoices() {
        XCTAssertEqual(Config.snapped(1), 30)
        XCTAssertEqual(Config.snapped(60), 60)
        XCTAssertEqual(Config.snapped(90), 120, "tie goes to the longer interval")
        XCTAssertEqual(Config.snapped(100_000), 900)
        XCTAssertEqual([Int.min, .max].map(Config.snapped), [30, 900])
    }

    private func read(_ page: String, _ json: String, encoding: String.Encoding = .utf8) throws -> (status: PageStatus, incidents: [Incident]) {
        let feed = try XCTUnwrap(CloudFeed(page: URL(string: page)!))
        return try feed.decode(XCTUnwrap(json.data(using: encoding)), now: date("2026-12-07T12:00:00Z"))
    }

    func testCloudFeedByAddress() {
        let feed = { (s: String) in CloudFeed(page: ServiceConfig.pageURL(from: s)!)?.url.absoluteString }
        XCTAssertEqual(feed("health.aws.amazon.com/health/status"), "https://health.aws.amazon.com/public/currentevents")
        XCTAssertEqual(feed("status.cloud.google.com/"), "https://status.cloud.google.com/incidents.json")
        XCTAssertEqual(feed("https://www.google.com/appsstatus/dashboard/"), "https://www.google.com/appsstatus/dashboard/incidents.json")
        XCTAssertEqual(feed("https://azure.status.microsoft/en-gb/status/history/"), "https://azure.status.microsoft/en-us/status/feed/")
        XCTAssertEqual(feed("status.azure.com"), "https://azure.status.microsoft/en-us/status/feed/")
        XCTAssertEqual(feed("status.dev.azure.com"), "https://status.dev.azure.com/_apis/status/health?api-version=7.1-preview.1")
        XCTAssertNil(feed("www.google.com"))
        XCTAssertNil(feed("www.githubstatus.com"))
    }

    func testGoogleFeed() throws {
        let ended = #"{"begin":"2026-10-20T06:00:00+00:00","end":"2026-10-20T12:08:00+00:00","external_desc":"Old","service_name":"GCS","status_impact":"SERVICE_OUTAGE"}"#
        let open = #"{"begin":"2026-12-07T06:00:00+00:00","external_desc":"**Summary:**\nElevated errors.\n**Description:**\nMore","service_name":"Gmail","status_impact":"SERVICE_DISRUPTION"}"#
        let outage = #"{"end":null,"external_desc":"Down","service_name":"Chat","status_impact":"SERVICE_OUTAGE"}"#
        let page = "https://status.cloud.google.com"
        let quiet = try read(page, "[\(ended)]")
        XCTAssertEqual(quiet.status, PageStatus(level: .ok, description: "All Systems Operational"))
        XCTAssertEqual(quiet.incidents, [])
        let one = try read(page, "[\(ended),\(open)]")
        XCTAssertEqual(one.status.level, .degraded)
        XCTAssertEqual(one.incidents, [Incident(name: "Gmail: Elevated errors.", stage: "service disruption", since: date("2026-12-07T06:00:00Z"))])
        let two = try read(page, "[\(open),\(outage)]")
        XCTAssertEqual(two.status.level, .outage)
        XCTAssertEqual(two.incidents.map(\.name), ["Chat: Down", "Gmail: Elevated errors."], "worst first")
        for text in [#"**Description**\nSlow."#, "**Title:** Slow.", "**Title** : Slow.", "Slow."] {
            let json = #"[{"external_desc":"\#(text)","service_name":"Drive","status_impact":"SERVICE_DISRUPTION"}]"#
            XCTAssertEqual(try read(page, json).incidents.map(\.name), ["Drive: Slow."], text)
        }
        XCTAssertThrowsError(try read(page, "<html></html>"))
    }

    func testAWSFeed() throws {
        func event(_ summary: String, status: Int, updated: String) -> String {
            let t = Int(date(updated).timeIntervalSince1970)
            return #"{"date":"1772369485","region_name":"UAE","status":"3","service_name":"EC2","summary":"\#(summary)","event_log":[{"status":\#(status),"timestamp":\#(t)},{"status":"3","timestamp":1772369485}]}"#
        }
        let page = "https://health.aws.amazon.com/health/status"
        let old = event("Old", status: 3, updated: "2026-11-30T11:59:59Z")
        let stale = try read(page, "[\(old)]", encoding: .utf16)
        XCTAssertEqual(stale.status, PageStatus(level: .ok, description: "No New Incidents"))
        XCTAssertEqual(stale.incidents, [Incident(name: "Old", stage: "EC2, UAE", longRunning: true, since: date("2026-03-01T12:51:25Z"))])
        let new = try read(page, "[\(old),\(event("New", status: 1, updated: "2026-11-30T12:00:01Z"))]")
        XCTAssertEqual(new.status.level, .degraded)
        XCTAssertEqual(new.incidents.map(\.name), ["New", "Old"], "long-running last")
        XCTAssertEqual(try read(page, "[\(event("New", status: 3, updated: "2026-12-07T11:00:00Z"))]").status.level, .outage)
        let resolved = try read(page, "[\(event("Done", status: 0, updated: "2026-12-07T11:00:00Z")),\(event("[RESOLVED] Done", status: 1, updated: "2026-12-07T11:00:00Z"))]")
        XCTAssertEqual(resolved.status, PageStatus(level: .ok, description: "All Systems Operational"))
        XCTAssertEqual(resolved.incidents, [])
    }

    func testOracleFeedWithoutPageURL() throws {
        let oracle = try read("https://ocistatus.oraclecloud.com", #"{"page":{"name":"OCI"},"status":{"description":"Normal Performance","indicator":"none"}}"#)
        XCTAssertEqual(oracle.status, PageStatus(level: .ok, description: "Normal Performance"))
    }

    func testAzureFeed() throws {
        func rss(_ items: String) -> String { #"<?xml version="1.0" encoding="utf-8"?><rss version="2.0"><channel><title>Azure Status</title>\#(items)</channel></rss>"# }
        let notice = "<item><title>CrowdStrike Falcon agent guidance</title><description>&lt;p&gt;x&lt;/p&gt;</description></item>"
        let china = "<item><category>Azure Databricks</category><category>China East</category><title>Service Management Issues </title></item>"
        let frontDoor = "<item><category>Network Infrastructure</category><category>East US</category><category>West US</category><title>Azure Front Door &amp; CDN</title><pubDate>Wed, 29 Oct 2025 16:00:00 Z</pubDate></item>"
        let page = "https://azure.status.microsoft/en-us/status"
        XCTAssertEqual(try read(page, rss("")).status, PageStatus(level: .ok, description: "All Systems Operational"))
        let quiet = try read(page, rss(notice))
        XCTAssertEqual(quiet.status.level, .ok)
        XCTAssertEqual(quiet.incidents, [Incident(name: "CrowdStrike Falcon agent guidance", stage: "notice", longRunning: true)])
        let busy = try read(page, rss(notice + china + frontDoor))
        XCTAssertEqual(busy.status.level, .degraded)
        XCTAssertEqual(Set(busy.incidents.map { "\($0.name) — \($0.stage)" }), [
            "Service Management Issues — Azure Databricks, China East",
            "Azure Front Door & CDN — Network Infrastructure and 2 more",
            "CrowdStrike Falcon agent guidance — notice",
        ])
        XCTAssertEqual(try read(page, rss(frontDoor)).incidents.first?.since, date("2025-10-29T16:00:00Z"))
        let entity = #"<!DOCTYPE rss [<!ENTITY a "expanded">]><rss><channel><item><title>&a;</title></item></channel></rss>"#
        for bad in ["<html><body></body></html>", "{}", "<rss><channel>", "<rss></rss>", entity, "<!-- <rss/> -->" + entity] {
            XCTAssertThrowsError(try read(page, bad), bad) { XCTAssertTrue($0 is DecodingError, bad) }
        }
    }

    func testAzureDevOpsFeed() throws {
        func health(_ overall: String, _ services: String = "") -> String {
            #"{"lastUpdated":"2026-11-30T12:30:17.89Z","status":{"health":"\#(overall)","message":"Message"},"services":[\#(services)]}"#
        }
        let boards = #"{"id":"Boards","geographies":[{"id":"US","name":"United States","health":"healthy"},{"id":"IN","name":"India","health":"advisory"}]}"#
        let repos = #"{"id":"Repos","geographies":[{"id":"EU","name":"Europe","health":"unhealthy"},{"id":"UK","name":"United Kingdom","health":"unhealthy"}]}"#
        let page = "https://status.dev.azure.com"
        for (value, level) in [("healthy", Level.ok), ("advisory", .maintenance), ("degraded", .degraded), ("unhealthy", .outage), ("new", .degraded)] {
            XCTAssertEqual(try read(page, health(value)).status, PageStatus(level: level, description: "Message"), value)
        }
        XCTAssertEqual(try read(page, health("unhealthy", "\(boards),\(repos)")).incidents, [
            Incident(name: "Repos", stage: "unhealthy: Europe, United Kingdom"),
            Incident(name: "Boards", stage: "advisory: India"),
        ])
        XCTAssertThrowsError(try read(page, "<html></html>"))
    }
}
