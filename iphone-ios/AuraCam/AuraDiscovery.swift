import Foundation
import Network

/// 見つかった Aura のアドレス（ポートは 8765 が他のアプリに使われていると 8766〜8770 になる）
struct AuraEndpoint: Hashable {
    let host: String
    let port: Int
}

/// 同じネットワーク上の Aura（AuraCam アプリ）を探す。
/// 1) Bonjour (_auracam._tcp)  2) 自分のサブネット (/24 まで) を総当たりで /api/hello
enum AuraDiscovery {
    static let serviceType = "_auracam._tcp"
    static let defaultPort = 8765
    /// Aura が使う可能性のあるポート
    static let candidatePorts = Array(8765...8770)

    private static let probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1.2
        c.timeoutIntervalForResource = 1.5
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// 見つかった Aura の一覧。サブネット探索では preferredPort を先に試す
    static func find(preferredPort: Int) async -> [AuraEndpoint] {
        async let bonjour = bonjourEndpoints(timeout: 1.5)
        async let scanned = scanSubnets(ports: [preferredPort] + candidatePorts.filter { $0 != preferredPort })
        var result: [AuraEndpoint] = []
        for ep in await bonjour where !result.contains(ep) {
            if await probe(ep.host, port: ep.port) { result.append(ep) }
        }
        for ep in await scanned where !result.contains(where: { $0.host == ep.host }) { result.append(ep) }
        return result
    }

    /// /api/hello が AuraCam として応答するか
    static func probe(_ host: String, port: Int) async -> Bool {
        guard let url = URL(string: "http://\(host):\(port)/api/hello") else { return false }
        do {
            let (data, resp) = try await probeSession.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return obj["app"] as? String == "auracam"
        } catch {
            return false
        }
    }

    // MARK: - Bonjour

    private static func bonjourEndpoints(timeout: TimeInterval) async -> [AuraEndpoint] {
        let queue = DispatchQueue(label: "auracam.bonjour")
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: NWParameters())
        var endpoints: [NWEndpoint] = []
        browser.browseResultsChangedHandler = { results, _ in
            endpoints = results.map(\.endpoint)
        }
        browser.start(queue: queue)
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        browser.cancel()
        let found = queue.sync { endpoints }

        var endpointsFound: [AuraEndpoint] = []
        for ep in found {
            if let e = await resolve(ep, queue: queue), !endpointsFound.contains(e) { endpointsFound.append(e) }
        }
        return endpointsFound
    }

    /// Bonjour のサービス名を IPv4 アドレスとポートに解決する
    private static func resolve(_ endpoint: NWEndpoint, queue: DispatchQueue) async -> AuraEndpoint? {
        await withCheckedContinuation { cont in
            let params = NWParameters.tcp
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ip.version = .v4
            }
            let conn = NWConnection(to: endpoint, using: params)
            var done = false
            let finish: (AuraEndpoint?) -> Void = { ep in
                guard !done else { return }
                done = true
                conn.cancel()
                cont.resume(returning: ep)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = conn.currentPath?.remoteEndpoint,
                       let h = hostString(host) {
                        finish(AuraEndpoint(host: h, port: Int(port.rawValue)))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) { finish(nil) }
        }
    }

    private static func hostString(_ host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let a):
            return a.rawValue.map { String($0) }.joined(separator: ".")
        case .name(let name, _):
            return name
        default:
            return nil
        }
    }

    // MARK: - Subnet scan

    /// 各ホストについて ports を順に試す（先に並んだポートほど先に試す）
    private static func scanSubnets(ports: [Int]) async -> [AuraEndpoint] {
        let hosts = localSubnetHosts()
        let candidates = ports.flatMap { p in hosts.map { AuraEndpoint(host: $0, port: p) } }
        guard !candidates.isEmpty else { return [] }
        return await withTaskGroup(of: AuraEndpoint?.self) { group in
            var found: [AuraEndpoint] = []
            var index = 0
            let parallel = 128
            while index < min(parallel, candidates.count) {
                let ep = candidates[index]
                group.addTask { await probe(ep.host, port: ep.port) ? ep : nil }
                index += 1
            }
            while let r = await group.next() {
                if let r { found.append(r) }
                if index < candidates.count {
                    let ep = candidates[index]
                    group.addTask { await probe(ep.host, port: ep.port) ? ep : nil }
                    index += 1
                }
            }
            return found
        }
    }

    /// テザリング (bridge*) と Wi-Fi (en*) のサブネット内のアドレス。大きいネットワークは /24 に絞る
    static func localSubnetHosts() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var perInterface: [(name: String, hosts: [String])] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let ifa = p.pointee
            ptr = ifa.ifa_next
            guard let addr = ifa.ifa_addr, let mask = ifa.ifa_netmask,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("bridge") || name.hasPrefix("en") else { continue }

            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            var m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if m < 0xFFFF_FF00 { m = 0xFFFF_FF00 }
            let network = ip & m
            let broadcast = network | ~m
            guard broadcast > network + 1 else { continue }
            var hosts: [String] = []
            for a in (network + 1)..<broadcast where a != ip {
                hosts.append("\(a >> 24 & 0xFF).\(a >> 16 & 0xFF).\(a >> 8 & 0xFF).\(a & 0xFF)")
            }
            perInterface.append((name, hosts))
        }
        // テザリングのほうが台数が少なく速いので先に
        perInterface.sort { $0.name.hasPrefix("bridge") && !$1.name.hasPrefix("bridge") }
        var seen = Set<String>()
        return perInterface.flatMap { $0.hosts }.filter { seen.insert($0).inserted }
    }
}
