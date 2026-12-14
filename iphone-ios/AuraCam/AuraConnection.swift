import Foundation
import Security
import UIKit

/// Aura との共有鍵と、最後につながったアドレス
struct AuraCredentials: Codable, Equatable {
    var token: String
    var auraName: String?
    var lastHost: String?
    /// 最後につながったポート
    var port: Int = AuraDiscovery.defaultPort
    /// 一度でも接続に成功したか（起動時に自動接続するか）
    var paired: Bool = false

    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct Offer {
    let id: String
    let name: String
    let mime: String
}

enum AuraError: LocalizedError {
    case notConnected
    case http(Int)
    case unreachable
    case wrongCode

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Aura に接続されていません"
        case .http(let code): return "Aura からエラーが返りました (\(code))"
        case .unreachable: return "Aura が見つかりません。同じネットワークで AuraCam Link を開いているか確認してください"
        case .wrongCode: return "コードが違います。Aura に表示されている 6 桁を入力してください"
        }
    }
}

/// Aura との通信を担当する。制御は WebSocket、写真本体は HTTP。
@MainActor
final class AuraConnection: ObservableObject {
    enum State: Equatable {
        case idle
        case searching
        /// Aura は見つかったが、まだこの iPhone の鍵が登録されていない
        case waitingForAura
        case connected
        /// Aura はほかの端末（名前）とつながっている。自動では奪わない
        case occupied(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var credentials: AuraCredentials
    @Published private(set) var activeHost: String?

    var onMessage: (([String: Any]) -> Void)?
    /// Aura → iPhone のバイナリ＝Aura の画面キャストの JPEG
    var onCastFrame: ((Data) -> Void)?
    var onConnected: (() -> Void)?

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var userDisconnected = false
    private var retryDelay: TimeInterval = 1
    private var pingTimer: Timer?
    private var reconnectTask: Task<Void, Never>?
    private var previewInFlight = 0
    private var waitingForKeyframe = false
    /// 送信が詰まってキーフレームからやり直したい
    var onNeedKeyframe: (() -> Void)?
    /// 送信の詰まり具合から決めたビットレート（エンコーダにかける）
    var onTargetBitRate: ((Int) -> Void)?
    /// カメラ映像の H.264 エンコーダがハードウェアか（計測ログ用）
    var hardwareEncoder: Bool?
    private var bitRate = AuraConnection.maxBitRate
    private var maxInFlightThisSecond = 0
    private var slowSendThisSecond = false
    private var goodSeconds = 0
    private var rateWindowStart = CACurrentMediaTime()
    private static let maxBitRate = 4_000_000
    private static let minBitRate = 600_000
    /// ここまで溜まったら（回線が止まっている）さすがに捨てて、次のキーフレームから送り直す
    private static let hardInFlightLimit = 10

    private static let credentialsKey = "auraCredentials"
    /// ペアリング画面を開いている間は短い間隔で探し続ける
    private var pairingMode = false

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.credentialsKey),
           let c = try? JSONDecoder().decode(AuraCredentials.self, from: d) {
            credentials = c
        } else {
            credentials = AuraCredentials(token: AuraCredentials.newToken())
        }
        saveCredentials()
    }

    var isConnected: Bool { state == .connected }
    var isOccupied: Bool {
        if case .occupied = state { return true }
        return false
    }
    var isPaired: Bool { credentials.paired }
    var isBusy: Bool {
        if case .occupied = state { return true }
        return state == .searching || state == .waitingForAura
    }

    /// Aura のカメラに読ませる QR の中身
    var pairingQRString: String {
        let name = UIDevice.current.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "iPhone"
        return "auracam://key?t=\(credentials.token)&n=\(name)"
    }

    var baseURL: URL? {
        guard let h = activeHost else { return nil }
        return URL(string: "http://\(h):\(credentials.port)")
    }

    private func saveCredentials() {
        if let d = try? JSONEncoder().encode(credentials) {
            UserDefaults.standard.set(d, forKey: Self.credentialsKey)
        }
    }

    // MARK: - Connect / disconnect

    /// ペアリング画面を開いた：Aura が QR を読むのを待ちながら探し続ける
    func beginPairing() {
        pairingMode = true
        retryDelay = 1
        if !isConnected { connect() }
    }

    /// ペアリング画面を閉じた
    func endPairing() {
        pairingMode = false
        if !isConnected && !credentials.paired { disconnect() }
    }

    /// Aura に表示された 6 桁コードでペアリング
    func pair(code: String) async throws {
        let digits = code.filter(\.isNumber)
        let endpoints = await candidateEndpoints()
        guard !endpoints.isEmpty else { throw AuraError.unreachable }
        for ep in endpoints {
            guard let url = URL(string: "http://\(ep.host):\(ep.port)/api/pair") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["pin": digits, "name": UIDevice.current.name])
            guard let (data, resp) = try? await session.data(for: req) else { continue }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 403 { throw AuraError.wrongCode }
            guard code == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = obj["token"] as? String else { continue }
            credentials.token = token
            credentials.auraName = obj["name"] as? String
            credentials.lastHost = ep.host
            credentials.port = ep.port
            saveCredentials()
            connect(force: true)
            return
        }
        throw AuraError.unreachable
    }

    /// ペアリングを解除し、鍵を作り直す
    func forget() {
        disconnect()
        credentials = AuraCredentials(token: AuraCredentials.newToken())
        saveCredentials()
    }

    /// force：ほかの端末がつながっていても、こちらに切り替える（ユーザーが選んだとき）
    func connect(force: Bool = false) {
        userDisconnected = false
        replacedBy = nil
        reconnectTask?.cancel()
        reconnectTask = Task { await self.establish(force: force) }
    }

    func disconnect() {
        userDisconnected = true
        reconnectTask?.cancel()
        teardown()
        state = .idle
    }

    private func teardown() {
        generation += 1
        pingTimer?.invalidate()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        previewInFlight = 0
        waitingForKeyframe = false
        bitRate = Self.maxBitRate
        goodSeconds = 0
        onTargetBitRate?(bitRate)
    }

    /// ok のとき、ほかの端末がつながっていればその名前
    private enum PingResult { case ok(busyWith: String?), unauthorized, unreachable }
    /// Aura からほかの端末に切り替えられた（その端末の名前）
    private var replacedBy: String?
    /// 空くのを待つ間の確認間隔（確認するだけで接続は奪わない）
    private static let occupiedPollInterval: TimeInterval = 5

    /// 前回のアドレス → Bonjour / サブネット探索 の順に Aura の候補を集める
    private func candidateEndpoints() async -> [AuraEndpoint] {
        var endpoints: [AuraEndpoint] = []
        if let last = credentials.lastHost, await AuraDiscovery.probe(last, port: credentials.port) {
            endpoints.append(AuraEndpoint(host: last, port: credentials.port))
        }
        for ep in await AuraDiscovery.find(preferredPort: credentials.port) where !endpoints.contains(ep) {
            endpoints.append(ep)
        }
        return endpoints
    }

    private func establish(force: Bool = false) async {
        teardown()
        if state != .waitingForAura, !isOccupied { state = .searching }

        let endpoints = await candidateEndpoints()
        if Task.isCancelled { return }
        guard !endpoints.isEmpty else {
            scheduleReconnect(reason: AuraError.unreachable.localizedDescription)
            return
        }

        var found: AuraEndpoint?
        var busyWith: String?
        var sawUnauthorized = false
        for ep in endpoints {
            switch await ping(ep) {
            case .ok(let other):
                found = found ?? ep
                busyWith = other
            case .unauthorized: sawUnauthorized = true
            case .unreachable: break
            }
            if found != nil { break }
        }
        if Task.isCancelled { return }
        guard let ep = found else {
            if sawUnauthorized {
                // Aura はいるが鍵が違う → Aura 側で QR を読む（またはコード入力）のを待つ
                teardown()
                state = .waitingForAura
                scheduleRetry(after: pairingMode ? 1.5 : 5)
            } else {
                scheduleReconnect(reason: AuraError.unreachable.localizedDescription)
            }
            return
        }

        // ほかの端末が使っている間は、自分から奪わない（ペアリング中・ユーザーが切り替えを選んだときは除く）
        if let other = busyWith, !force, !pairingMode {
            teardown()
            state = .occupied(other)
            activeHost = ep.host
            scheduleRetry(after: Self.occupiedPollInterval)
            return
        }

        let host = ep.host
        activeHost = host
        credentials.lastHost = host
        credentials.port = ep.port
        saveCredentials()

        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = host
        comps.port = ep.port
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "t", value: credentials.token)]
        guard let url = comps.url else { return }

        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 64 * 1024 * 1024
        task = t
        let gen = generation
        t.resume()
        receive(t, gen: gen)

        do {
            try await sendJSON(["type": "hello", "name": UIDevice.current.name, "app": 1])
        } catch {
            scheduleReconnect(reason: error.localizedDescription)
            return
        }
        guard gen == generation else { return }
        state = .connected
        retryDelay = 1
        if !credentials.paired || credentials.auraName == nil {
            credentials.paired = true
            if credentials.auraName == nil { credentials.auraName = await fetchAuraName(host: host) }
            saveCredentials()
        }
        startPing(t, gen: gen)
        onConnected?()
    }

    private func ping(_ ep: AuraEndpoint) async -> PingResult {
        guard let url = URL(string: "http://\(ep.host):\(ep.port)/api/ping") else { return .unreachable }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        req.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.encodeHeader(UIDevice.current.name), forHTTPHeaderField: "X-Device-Name")
        do {
            let (data, resp) = try await session.data(for: req)
            switch (resp as? HTTPURLResponse)?.statusCode {
            case 200:
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if obj?["busy"] as? Bool == true {
                    let name = (obj?["peer"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "別の端末"
                    return .ok(busyWith: name)
                }
                return .ok(busyWith: nil)
            case 401: return .unauthorized
            default: return .unreachable
            }
        } catch {
            return .unreachable
        }
    }

    private func fetchAuraName(host: String) async -> String? {
        guard let url = URL(string: "http://\(host):\(credentials.port)/api/hello"),
              let (data, _) = try? await session.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["name"] as? String
    }

    private func scheduleRetry(after delay: TimeInterval) {
        reconnectTask?.cancel()
        reconnectTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return }
            await self.establish()
        }
    }

    private func scheduleReconnect(reason: String) {
        teardown()
        guard !userDisconnected, credentials.paired || pairingMode else {
            state = .idle
            return
        }
        state = .failed(reason)
        let delay = pairingMode ? 1.5 : retryDelay
        retryDelay = min(retryDelay * 2, 10)
        scheduleRetry(after: delay)
    }

    private func receive(_ t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure(let error):
                    if let other = self.replacedBy {
                        // ほかの端末に切り替えられた：取り返しに行かず、空くのを待つ
                        self.teardown()
                        self.state = .occupied(other)
                        self.scheduleRetry(after: Self.occupiedPollInterval)
                    } else {
                        self.scheduleReconnect(reason: "切断: \(error.localizedDescription)")
                    }
                case .success(let message):
                    switch message {
                    case .string(let s):
                        if let data = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            if obj["type"] as? String == "replaced" {
                                self.replacedBy = obj["by"] as? String ?? "別の端末"
                            } else if obj["type"] as? String == "rekey", let token = obj["token"] as? String, !token.isEmpty {
                                // Aura がこの端末専用のキーをくれた（以前の共有キーからの移行）
                                self.credentials.token = token
                                self.saveCredentials()
                            } else {
                                self.onMessage?(obj)
                            }
                        }
                    case .data(let d):
                        self.onCastFrame?(d)
                    @unknown default:
                        break
                    }
                    self.receive(t, gen: gen)
                }
            }
        }
    }

    private func startPing(_ t: URLSessionWebSocketTask, gen: Int) {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            t.sendPing { error in
                guard let error else { return }
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    self.scheduleReconnect(reason: "応答なし: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Messages

    func sendJSON(_ obj: [String: Any]) async throws {
        guard let task else { throw AuraError.notConnected }
        let data = try JSONSerialization.data(withJSONObject: obj)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    func send(_ obj: [String: Any]) {
        Task { try? await sendJSON(obj) }
    }

    /// ライブプレビュー用 JPEG。前のフレームが送り終わっていなければ捨てる（遅延を溜めない）
    /// 映像フレーム（VideoPacket 形式）を送る。同時送信は 3 枚まで。
    /// 詰まり始めたらフレームは捨てずにビットレートを下げ、空いてきたら少しずつ戻す（適応ビットレート）。
    /// 以前は 3 枚溜まった時点で P フレームを捨ててキーフレームまで待ったので、そのたびに約 1 秒止まっていた。
    /// 回線がほぼ止まって hardInFlightLimit まで溜まったときだけ捨てて、キーフレームから送り直す
    func sendPreview(_ packet: Data, keyframe: Bool) {
        guard state == .connected, let task else { return }
        if let line = StreamTrace.shared.line() { send(["type": "trace", "line": line + " bitrate=\(bitRate / 1000)k encoderHW=\(hardwareEncoder.map { $0 ? "yes" : "no" } ?? "?")"]) }
        adaptBitRate()
        if waitingForKeyframe && !keyframe {
            StreamTrace.shared.dropped(full: false, startedWaiting: false)
            return
        }
        if previewInFlight >= Self.hardInFlightLimit {
            StreamTrace.shared.dropped(full: true, startedWaiting: !waitingForKeyframe)
            if !waitingForKeyframe {
                waitingForKeyframe = true
                onNeedKeyframe?()
            }
            return
        }
        waitingForKeyframe = false
        previewInFlight += 1
        maxInFlightThisSecond = max(maxInFlightThisSecond, previewInFlight)
        StreamTrace.shared.sentFrame()
        let gen = generation
        let start = CACurrentMediaTime()
        task.send(.data(packet)) { [weak self] _ in
            let took = CACurrentMediaTime() - start
            StreamTrace.shared.completed(after: took)
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.previewInFlight -= 1
                if took > 0.15 { self.slowSendThisSecond = true }
            }
        }
    }

    /// 1 秒ごとに：詰まっていたら 3 割下げる。3 秒続けて空いていたら 15% 上げる
    private func adaptBitRate() {
        let now = CACurrentMediaTime()
        guard now - rateWindowStart >= 1 else { return }
        rateWindowStart = now
        let congested = maxInFlightThisSecond >= 3 || slowSendThisSecond
        maxInFlightThisSecond = previewInFlight
        slowSendThisSecond = false
        var next = bitRate
        if congested {
            goodSeconds = 0
            next = max(Self.minBitRate, Int(Double(bitRate) * 0.7))
        } else {
            goodSeconds += 1
            if goodSeconds >= 3 {
                goodSeconds = 0
                next = min(Self.maxBitRate, Int(Double(bitRate) * 1.15))
            }
        }
        if next != bitRate {
            bitRate = next
            onTargetBitRate?(next)
        }
    }

    // MARK: - HTTP

    private func request(_ path: String, method: String = "GET") throws -> URLRequest {
        guard let base = baseURL else { throw AuraError.notConnected }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    /// 写真本体を Aura に送る。source: capture / library / share / roll
    func uploadPhoto(_ data: Data, filename: String, mime: String, source: String, assetId: String? = nil) async throws {
        var req = try request("api/photo", method: "POST")
        req.timeoutInterval = 120
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        req.setValue(Self.encodeHeader(filename), forHTTPHeaderField: "X-File-Name")
        req.setValue(source, forHTTPHeaderField: "X-Source")
        if let assetId { req.setValue(Self.encodeHeader(assetId), forHTTPHeaderField: "X-Asset-Id") }
        let (_, resp) = try await session.upload(for: req, from: data)
        try Self.check(resp)
    }

    func uploadThumbnail(_ jpeg: Data, assetId: String, created: Date, preview: Bool = false) async throws {
        var req = try request("api/thumb", method: "POST")
        if preview { req.setValue("1", forHTTPHeaderField: "X-Preview") }
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.encodeHeader(assetId), forHTTPHeaderField: "X-Asset-Id")
        req.setValue(String(Int64(created.timeIntervalSince1970 * 1000)), forHTTPHeaderField: "X-Created")
        let (_, resp) = try await session.upload(for: req, from: jpeg)
        try Self.check(resp)
    }

    /// Aura から送られてきた写真をダウンロード
    func download(_ offer: Offer) async throws -> (Data, String) {
        var req = try request("api/outbox/\(offer.id)")
        req.timeoutInterval = 120
        let (data, resp) = try await session.data(for: req)
        try Self.check(resp)
        let name = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-File-Name")?
            .removingPercentEncoding ?? offer.name
        return (data, name)
    }

    private static func check(_ resp: URLResponse) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw AuraError.http(code) }
    }

    private static let headerAllowed: CharacterSet = {
        var s = CharacterSet()
        s.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s
    }()

    static func encodeHeader(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: headerAllowed) ?? s
    }
}
