import Foundation
import AVFoundation

/// Talk + lullaby + sound-library actions against the Owlet bridge REST API
/// (`http://host:8088`). Stateless — built on demand from the bridge settings.
struct OwletControl {
    let base: String   // e.g. http://192.168.1.204:8088

    init?(settings: OwletBridgeSettings) {
        guard settings.isComplete else { return nil }
        base = "http://\(settings.hostTrimmed):\(settings.vitalsPort)"
    }

    /// A sound file in the bridge's library.
    struct Sound: Identifiable, Equatable {
        var id: String { name }
        let name: String          // file name used by /api/play (e.g. "lullaby.mp3")
        let displayName: String
    }

    /// One of the camera's BUILT-IN sound-machine tracks (white noise, ocean,
    /// lullabies…). These play on the camera itself via its native audio player
    /// (`/api/lullaby/*`) — the reliable path — unlike uploaded MP3s, which have
    /// to be pushed to the speaker channel. The camera reports only a UUID and a
    /// duration; it has no names, so the UI numbers them.
    struct CameraTrack: Identifiable, Equatable {
        var id: String { uuid }
        let uuid: String
        let durationMs: Int
        var index: Int = 0
        var displayName: String {
            durationMs > 0 ? "Camera sound \(index)" : "Camera sound \(index) (empty)"
        }
        var isPlayable: Bool { durationMs > 0 }
    }

    // MARK: Lullabies / sounds

    /// `GET /api/sounds` — parsed leniently (array of strings, array of objects,
    /// or `{ "sounds": [...] }`).
    func listSounds(completion: @escaping ([Sound]) -> Void) {
        guard let url = URL(string: base + "/api/sounds") else { completion([]); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let sounds = OwletControl.parseSounds(data)
            DispatchQueue.main.async { completion(sounds) }
        }.resume()
    }

    /// `POST /api/play/<camera>`  body `{"file": "<name>"}` — plays a sound on the
    /// camera speaker.
    func play(camera: String, file: String, completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/play/" + encode(camera)) else { completion(false, nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["file": file])
        send(req, completion)
    }

    /// `DELETE /api/sounds/<name>` (filename is URL-encoded into the path).
    func deleteSound(_ name: String, completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/sounds/" + encode(name)) else { completion(false, nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        send(req, completion)
    }

    /// `POST /api/sounds` — multipart upload of a new sound file (field name `file`).
    func uploadSound(filename: String, data: Data, mime: String,
                     completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/sounds") else { completion(false, nil); return }
        let req = multipart(url: url, field: "file", filename: filename, data: data, mime: mime)
        send(req, completion)
    }

    // MARK: Camera sound machine (native player — the reliable path)

    /// `GET /api/lullaby/<camera>/tracks` — the camera's built-in tracks.
    func listCameraTracks(camera: String, completion: @escaping ([CameraTrack]) -> Void) {
        guard let url = URL(string: base + "/api/lullaby/" + encode(camera) + "/tracks") else {
            completion([]); return
        }
        var req = URLRequest(url: url); req.timeoutInterval = 12
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let tracks = OwletControl.parseCameraTracks(data)
            DispatchQueue.main.async { completion(tracks) }
        }.resume()
    }

    /// `POST /api/lullaby/<camera>/play` — play a built-in track on the camera.
    /// `repeat` loops it like a sound machine; `timeoutMs` is an optional camera-
    /// side sleep timer (0 = none).
    func playCameraTrack(camera: String, uuid: String, repeatTrack: Bool = true,
                         timeoutMs: Int = 0,
                         completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/lullaby/" + encode(camera) + "/play") else {
            completion(false, nil); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["uuid": uuid, "repeat": repeatTrack]
        if timeoutMs > 0 { body["timeout_ms"] = timeoutMs }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        send(req, completion)
    }

    /// `POST /api/lullaby/<camera>/stop`
    func stopCameraSound(camera: String, completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/lullaby/" + encode(camera) + "/stop") else {
            completion(false, nil); return
        }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        send(req, completion)
    }

    // MARK: Two-way talk

    /// `POST /api/talk/<camera>` — multipart audio clip pushed to the speaker. The
    /// bridge transcodes any ffmpeg-readable input, so AAC/m4a is fine. The form
    /// field name is `audio`. Fails with 409 if the camera stream isn't live yet.
    func talk(camera: String, audio: Data, filename: String, mime: String,
              completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/talk/" + encode(camera)) else { completion(false, nil); return }
        let req = multipart(url: url, field: "audio", filename: filename, data: audio, mime: mime)
        send(req, completion)
    }

    /// `POST /api/talk/<camera>/stop`
    func stopTalk(camera: String, completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let url = URL(string: base + "/api/talk/" + encode(camera) + "/stop") else { completion(false, nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        send(req, completion)
    }

    // MARK: Helpers

    private func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s
    }

    /// Run a request; report success plus, on failure, the bridge's own error
    /// message (it returns `{"ok":false,"error":"…"}` for cases like a stream that
    /// isn't live yet) so the UI can show something actionable.
    private func send(_ req: URLRequest, _ completion: @escaping (Bool, String?) -> Void) {
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                DispatchQueue.main.async { completion(false, error.localizedDescription) }
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200..<300).contains(code)
            var message: String?
            if !ok, let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                message = (obj["error"] as? String) ?? (obj["message"] as? String)
            }
            DispatchQueue.main.async { completion(ok, message) }
        }.resume()
    }

    private func multipart(url: URL, field: String, filename: String, data: Data, mime: String) -> URLRequest {
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        let pre = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n"
        body.append(Data(pre.utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = body
        return req
    }

    /// Parse `/api/lullaby/<cam>/tracks` -> `{ok, items:[{uuid,duration_ms}]}`.
    /// Numbers real (non-empty) tracks 1..N for display; keeps only playable ones.
    static func parseCameraTracks(_ data: Data?) -> [CameraTrack] {
        guard let data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else { return [] }
        var out: [CameraTrack] = []
        var n = 0
        for it in items {
            guard let uuid = it["uuid"] as? String else { continue }
            let dur = (it["duration_ms"] as? Int) ?? Int((it["duration_ms"] as? Double) ?? 0)
            guard dur > 0 else { continue }          // skip empty placeholder slots
            n += 1
            out.append(CameraTrack(uuid: uuid, durationMs: dur, index: n))
        }
        return out
    }

    static func parseSounds(_ data: Data?) -> [Sound] {
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let array: [Any]
        if let a = obj as? [Any] { array = a }
        else if let d = obj as? [String: Any], let a = d["sounds"] as? [Any] { array = a }
        else { return [] }
        return array.compactMap { item -> Sound? in
            if let name = item as? String {
                return Sound(name: name, displayName: prettyName(name))
            }
            if let d = item as? [String: Any] {
                let name = (d["file"] as? String) ?? (d["name"] as? String) ?? (d["filename"] as? String)
                guard let name else { return nil }
                let display = (d["name"] as? String) ?? prettyName(name)
                return Sound(name: name, displayName: display)
            }
            return nil
        }
    }

    static func prettyName(_ file: String) -> String {
        let base = (file as NSString).deletingPathExtension
        return base.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
    }
}

/// Records a short clip from the mic for push-to-talk, then hands back the data.
final class TalkRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?

    func start() {
        let session = AVAudioSession.sharedInstance()
        // Same category/options as AudioController.listenConfiguration, so
        // holding Talk never re-routes the listen-in audio (mode stays .default
        // too: .voiceChat would move playout to the earpiece on iPhone).
        try? session.setCategory(.playAndRecord, mode: .default,
                                 options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
        try? session.setActive(true)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("talk-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        recorder = try? AVAudioRecorder(url: url, settings: settings)
        fileURL = url
        if recorder?.record() == true {
            isRecording = true
            Haptics.rigid()
        }
    }

    /// Stops recording and returns the recorded clip (m4a/AAC).
    func stop() -> (data: Data, filename: String, mime: String)? {
        recorder?.stop()
        isRecording = false
        // Restore the shared listen-in playback session.
        AudioController.shared.activate()
        guard let url = fileURL, let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.removeItem(at: url)
        return (data, url.lastPathComponent, "audio/m4a")
    }
}

// MARK: - BridgeGate: the Owlet bridge through Frigate's login

/// Routes every request to the Owlet bridge through Frigate's password-protected port.
///
/// The bridge answers on the home network with no password at all: its admin page, the baby's
/// vitals, the camera's speaker and its video were open to any device on the Wi-Fi. Frigate's web
/// server now carries a protected door for it (`/api/apex-owlet/…` for the bridge's own API,
/// `/api/apex-owlet-rtc/…` for the video offer), behind the same Frigate login the cameras use, so
/// the bridge's own ports can be closed to everything else.
///
/// Nothing at the call sites changes: this is a `URLProtocol`, so the vitals poll, the sound
/// machine, talk and the video offer keep asking for `http://<bridge>:8088/…` / `:1985/…` and are
/// carried through the door with a login. If the door can't be used (no Frigate login saved, an
/// older server without it, a wrong password) the request goes to the bridge directly, as before.
final class BridgeGate: @unchecked Sendable {
    static let shared = BridgeGate()

    private let lock = NSLock()
    private var owletHost = ""
    private var vitalsPort = 8088
    private var controlPort = 1985
    private var frigateBase: String?
    private var username = ""
    private var password = ""
    private var token: String?
    private var waiters: [(String?) -> Void] = []
    private var loggingIn = false
    /// The door failed (unreachable, login refused): go direct until then, instead of paying a
    /// timeout (or a refused login, which Frigate rate-limits) on every 3-second vitals poll.
    private var skipUntil = Date.distantPast
    /// Frigate turned a login down (wrong password, or too many tries): no new try before this.
    private var loginHoldUntil = Date.distantPast
    /// "Too many logins" answers in a row. The first one is usually Frigate's one-per-second rule
    /// (two devices opening at once), so it only costs a couple of seconds.
    private var busyLogins = 0
    /// Why the last login failed, for the camera pane.
    private var _loginProblem: String?
    var loginProblem: String? { lock.lock(); defer { lock.unlock() }; return _loginProblem }

    /// Never routed back through `BridgeGateProtocol`.
    let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = []
        configuration.timeoutIntervalForRequest = 12
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static func install() {
        URLProtocol.registerClass(BridgeGateProtocol.self)
    }

    func configure(owlet: OwletBridgeSettings, connection: ConnectionSettings, password: String?) {
        lock.lock(); defer { lock.unlock() }
        let base: String? = connection.mode == .frigate && connection.isComplete && !(password ?? "").isEmpty
            ? "\(connection.scheme)://\(connection.hostTrimmed):\(connection.frigatePort)" : nil
        let user = connection.username.trimmingCharacters(in: .whitespaces)
        if base != frigateBase || user != username || (password ?? "") != self.password {
            token = nil
            skipUntil = .distantPast
            loginHoldUntil = .distantPast
            _loginProblem = nil
        }
        owletHost = owlet.hostTrimmed
        vitalsPort = owlet.vitalsPort
        controlPort = owlet.controlPort
        frigateBase = base
        username = user
        self.password = password ?? ""
    }

    /// Whether `url` is a call to the bridge that the door can carry.
    func handles(_ url: URL) -> Bool { securedURL(for: url) != nil }

    /// The same call, through Frigate: nil when it isn't a bridge call or there's no door to use.
    func securedURL(for url: URL) -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let frigateBase, !owletHost.isEmpty, url.scheme == "http", url.host == owletHost,
              Date() >= skipUntil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path: String
        if url.port == vitalsPort {
            path = "/api/apex-owlet" + (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath)
        } else if url.port == controlPort, parts.path == "/api/webrtc" {
            path = "/api/apex-owlet-rtc/webrtc"
        } else if url.port == controlPort, parts.path == "/api/streams" {
            path = "/api/apex-owlet-rtc/streams"
        } else {
            return nil
        }
        guard let base = URLComponents(string: frigateBase) else { return nil }
        parts.scheme = base.scheme
        parts.host = base.host
        parts.port = base.port
        parts.percentEncodedPath = path
        return parts.url
    }

    func skip(for seconds: TimeInterval) {
        lock.lock(); skipUntil = Date().addingTimeInterval(seconds); lock.unlock()
    }

    /// Drop `stale` only, so two cameras noticing the same expired token cause one new login.
    func forgetToken(_ stale: String) {
        lock.lock(); if token == stale { token = nil }; lock.unlock()
    }

    /// The Frigate token, logging in when there isn't one. One login at a time; nil when it fails.
    func withToken(_ completion: @escaping (String?) -> Void) {
        lock.lock()
        if let token { lock.unlock(); completion(token); return }
        guard let frigateBase, let url = URL(string: frigateBase + "/api/login") else {
            lock.unlock(); completion(nil); return
        }
        if Date() < loginHoldUntil { lock.unlock(); completion(nil); return }
        waiters.append(completion)
        if loggingIn { lock.unlock(); return }
        loggingIn = true
        let user = username, pass = password
        let body = try? JSONSerialization.data(withJSONObject: ["user": user, "password": pass])
        lock.unlock()

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 8
        session.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            var found: String?
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let fields = http.allHeaderFields as? [String: String] {
                found = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
                    .first { $0.name == "frigate_token" }?.value
            }
            self.lock.lock()
            self.loggingIn = false
            guard self.frigateBase == frigateBase, self.username == user, self.password == pass else {
                // The login was changed while this one was on its way: its answer says nothing
                // about the new one.
                let waiting = self.waiters
                self.waiters = []
                self.lock.unlock()
                waiting.forEach { self.withToken($0) }
                return
            }
            self.token = found
            // No login: stay off the door for a moment, or for five minutes when it was refused
            // (Frigate limits wrong-password attempts, and the vitals poll would spend them all).
            if found == nil {
                switch (response as? HTTPURLResponse)?.statusCode {
                case 429:
                    self._loginProblem = "Frigate is limiting logins. Trying again shortly."
                    self.loginHoldUntil = Date().addingTimeInterval([2, 6, 20][min(self.busyLogins, 2)])
                    self.busyLogins += 1
                    self.skipUntil = self.loginHoldUntil
                case .some(let code) where code == 400 || code == 401 || code == 403:
                    self._loginProblem = "Frigate didn't accept the saved login. Check it in Settings."
                    self.loginHoldUntil = Date().addingTimeInterval(300)
                    self.skipUntil = self.loginHoldUntil
                default:
                    self._loginProblem = "Can't reach the camera server. Is this device on the home Wi-Fi?"
                    self.skipUntil = Date().addingTimeInterval(10)
                }
            } else {
                self.skipUntil = .distantPast
                self.loginHoldUntil = .distantPast
                self._loginProblem = nil
                self.busyLogins = 0
            }
            let waiting = self.waiters
            self.waiters = []
            self.lock.unlock()
            waiting.forEach { $0(found) }
        }.resume()
    }
}

/// Carries bridge requests through `BridgeGate`'s door, falling back to the bridge directly.
final class BridgeGateProtocol: URLProtocol, @unchecked Sendable {
    private static let handledKey = "cribsight.bridgegate.handled"
    private var running: URLSessionDataTask?
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url, URLProtocol.property(forKey: handledKey, in: request) == nil else { return false }
        return BridgeGate.shared.handles(url)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let original = request.url, let secured = BridgeGate.shared.securedURL(for: original) else {
            direct()
            return
        }
        let body = Self.body(of: request)
        attempt(secured: secured, body: body, retried: false)
    }

    override func stopLoading() {
        stopped = true
        running?.cancel()
    }

    private func attempt(secured: URL, body: Data?, retried: Bool) {
        BridgeGate.shared.withToken { [weak self] token in
            guard let self, !self.stopped else { return }
            guard let token else { self.direct(body: body); return }
            var through = self.request
            through.url = secured
            // Stream first: the two replace each other, so clearing the stream last erases the body
            // (every video offer, sound machine command and talk clip used to arrive empty).
            through.httpBodyStream = nil
            through.httpBody = body
            through.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            through.setValue("frigate_token=\(token)", forHTTPHeaderField: "Cookie")
            self.running = BridgeGate.shared.session.dataTask(with: through) { [weak self] data, response, error in
                guard let self, !self.stopped else { return }
                guard let http = response as? HTTPURLResponse, error == nil else {
                    // The door didn't answer: the bridge directly, and no more tries for a minute.
                    BridgeGate.shared.skip(for: 60)
                    self.direct(body: body)
                    return
                }
                switch http.statusCode {
                case 401, 403:
                    // The token ran out (they last a day): one fresh login, then give the door up.
                    BridgeGate.shared.forgetToken(token)
                    if retried {
                        BridgeGate.shared.skip(for: 300)
                        self.direct(body: body)
                    } else {
                        self.attempt(secured: secured, body: body, retried: true)
                    }
                case 404 where String(data: data ?? Data(), encoding: .utf8)?.contains("\"detail\"") == true:
                    // Frigate's own "Not Found": a server without the door.
                    BridgeGate.shared.skip(for: 600)
                    self.direct(body: body)
                default:
                    self.deliver(data: data, response: self.relabel(http))
                }
            }
            self.running?.resume()
        }
    }

    /// The bridge directly, exactly as the app asked.
    private func direct(body: Data? = nil) {
        guard !stopped else { return }
        let plain = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest ?? NSMutableURLRequest(url: request.url ?? URL(fileURLWithPath: "/"))
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: plain)
        if let body = body ?? Self.body(of: request), !body.isEmpty {
            plain.httpBodyStream = nil      // before the body, as above
            plain.httpBody = body
        }
        running = BridgeGate.shared.session.dataTask(with: plain as URLRequest) { [weak self] data, response, error in
            guard let self, !self.stopped else { return }
            if let response {
                self.deliver(data: data, response: response)
            } else {
                self.client?.urlProtocol(self, didFailWithError: error ?? URLError(.cannotConnectToHost))
            }
        }
        running?.resume()
    }

    /// The response as if it had come from the URL the app asked for.
    private func relabel(_ http: HTTPURLResponse) -> URLResponse {
        guard let url = request.url, let headers = http.allHeaderFields as? [String: String] else { return http }
        return HTTPURLResponse(url: url, statusCode: http.statusCode, httpVersion: "HTTP/1.1", headerFields: headers) ?? http
    }

    private func deliver(data: Data?, response: URLResponse) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let data, !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    static func body(of request: URLRequest) -> Data? {
        request.httpBody ?? read(request.httpBodyStream)
    }

    static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        // Read to the end; `hasBytesAvailable` can say no before the first byte is ready.
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
