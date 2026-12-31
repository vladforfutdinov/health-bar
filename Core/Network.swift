import Foundation

/// Whether the internet answers: ICMP echo through `/sbin/ping`, which needs no privileges.
public enum NetworkCheck {
    public static let defaultHosts = ["1.1.1.1", "8.8.8.8"]
    public static let maxHosts = 5

    /// The addresses in `text`, separated by commas or spaces; `nil` when there are none, too many, or one is not an
    /// IPv4 address or host name.
    public static func hosts(from text: String) -> [String]? {
        let hosts = text.split { $0 == "," || $0.isWhitespace }.map(String.init)
        return isValid(hosts) ? hosts : nil
    }

    /// The first character can't be a dash, so a host is never read as an option of `ping`.
    static func isValid(_ hosts: [String]) -> Bool {
        (1...maxHosts).contains(hosts.count) && hosts.allSatisfy {
            $0.count <= 253 && $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*\z"#, options: .regularExpression) != nil
                && (!endsInNumber($0) || isIPv4($0))
        }
    }

    /// No domain name ends in a number, so such a host is a mistyped address unless it is a full one.
    private static func endsInNumber(_ host: String) -> Bool {
        host.split(separator: ".").last?.allSatisfy(\.isNumber) == true
    }

    private static func isIPv4(_ host: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, host, &address) == 1
    }

    /// `true` when any of `hosts` replies. Takes up to about 4 s when one doesn't.
    public static func anyReplies(_ hosts: [String]) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for host in hosts { group.addTask { await replies(host) } }
            return await group.contains(true)
        }
    }

    private static func replies(_ host: String) async -> Bool {
        let ping = Process()
        ping.executableURL = URL(fileURLWithPath: "/sbin/ping")
        // Up to 3 packets, done at the first reply, so one lost packet is not an outage.
        ping.arguments = ["-n", "-q", "-o", "-c", "3", "-t", "3", host]
        ping.standardInput = FileHandle.nullDevice
        ping.standardOutput = FileHandle.nullDevice
        ping.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { done in
            ping.terminationHandler = { done.resume(returning: $0.terminationReason == .exit && $0.terminationStatus == 0) }
            do { try ping.run() } catch {
                ping.terminationHandler = nil
                done.resume(returning: false)
                return
            }
            // `-t` doesn't cover the name lookup.
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { if ping.isRunning { ping.terminate() } }
        }
    }
}

/// Whether the services are unreachable because this Mac is offline: every read failed, and either `online` is `false`
/// (no reply to ping, or no network path) or, with `nil` (not known), each read failed for want of a connection.
public func noInternet(_ states: [ServiceState], online: Bool?) -> Bool {
    guard online != true, !states.isEmpty else { return false }
    return states.allSatisfy {
        guard case .failure(let error as URLError)? = $0.status else { return false }
        return online == false || error.code == .notConnectedToInternet
    }
}

/// Services with an outage, followed until each one recovers.
public struct RecoveryWatch: Sendable {
    private var pending: Set<URL> = []
    private var recovered: [ServiceConfig] = []
    /// Forgotten and not read since: whether they are down is not known yet.
    private var unread: Set<URL> = []

    /// - Parameter down: services last known to be down, waited for even if their next read fails.
    public init(down: [URL] = []) { pending = Set(down) }

    /// Whether `state` was read as degraded or worse.
    public static func isDown(_ state: ServiceState) -> Bool {
        guard case .success(let page)? = state.status else { return false }
        return page.level >= .degraded
    }

    /// Stops waiting for `url` without counting it as recovered, say when its status now means something else.
    public mutating func forget(_ url: URL) {
        pending.remove(url)
        recovered.removeAll { $0.url == url }
        unread.insert(url)
    }

    /// Takes in the current states; a service that can't be read keeps waiting, one no longer in `services` is dropped.
    /// - Returns: the names of the recovered services once none is waiting or still loading, else `nil`.
    public mutating func update(_ services: [ServiceConfig], _ states: [URL: ServiceState]) -> [String]? {
        pending.formIntersection(services.map(\.url))
        unread.formIntersection(services.map(\.url))
        for service in services {
            guard let state = states[service.url], case .success? = state.status else { continue }
            unread.remove(service.url)
            if Self.isDown(state) {
                pending.insert(service.url)
                recovered.removeAll { $0.url == service.url }
            } else if pending.remove(service.url) != nil {
                recovered.append(service)
            }
        }
        let loading = services.contains { states[$0.url]?.status == nil }
        return pending.isEmpty && unread.isEmpty && !loading ? recovered.map(\.name) : nil
    }
}
