import SwiftUI
import AVFoundation
import WebKit

// No workspace identifiers live in the source. After the in-app login the
// workspace domain, own user id and target channel are discovered and stored
// on the device only.
let CHANNEL_NAME = "iphone-voice"

@main
struct VoiceTVApp: App {
    @StateObject private var core = Core()
    var body: some Scene {
        WindowGroup {
            ContentView(core: core)
        }
    }
}

// MARK: - Slack web session client

final class Slack {
    var token: String {
        get { UserDefaults.standard.string(forKey: "slack_tok") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_tok") }
    }
    var domain: String {
        get { UserDefaults.standard.string(forKey: "slack_domain") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_domain") }
    }
    var channelId: String {
        get { UserDefaults.standard.string(forKey: "slack_chan") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_chan") }
    }
    var selfId: String {
        get { UserDefaults.standard.string(forKey: "slack_self") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_self") }
    }
    var dcookie: String {
        get { UserDefaults.standard.string(forKey: "slack_d") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_d") }
    }

    lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieStorage = nil
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }()

    private func esc(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func call(_ method: String, _ params: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://" + domain + ".slack.com/api/" + method)!)
        req.httpMethod = "POST"
        var p = params
        p["token"] = token
        let body = p.map { esc($0.key) + "=" + esc($0.value) }.joined(separator: "&")
        req.httpBody = body.data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("d=" + dcookie, forHTTPHeaderField: "Cookie")
        let (data, _) = try await session.data(for: req)
        let obj = try JSONSerialization.jsonObject(with: data)
        guard let dict = obj as? [String: Any] else { throw NSError(domain: "slack", code: 1) }
        return dict
    }

    var lastError: String = ""

    func valid() async -> Bool {
        lastError = ""
        if token.isEmpty || dcookie.isEmpty || domain.isEmpty { lastError = "חסרים נתוני התחברות"; return false }
        do {
            let r = try await call("auth.test", [:])
            guard (r["ok"] as? Bool) == true else { lastError = "auth: " + ((r["error"] as? String) ?? "?"); return false }
            if let u = r["user_id"] as? String { selfId = u }
            if channelId.isEmpty {
                var cursor = ""
                for _ in 0..<10 {
                    var p: [String: String] = ["types": "private_channel", "limit": "200", "exclude_archived": "true"]
                    if !cursor.isEmpty { p["cursor"] = cursor }
                    let c = try await call("conversations.list", p)
                    if (c["ok"] as? Bool) != true { lastError = "list: " + ((c["error"] as? String) ?? "?"); return false }
                    if let chans = c["channels"] as? [[String: Any]] {
                        for ch in chans where (ch["name"] as? String) == CHANNEL_NAME && (ch["is_private"] as? Bool) == true {
                            channelId = (ch["id"] as? String) ?? ""
                        }
                    }
                    if !channelId.isEmpty { break }
                    cursor = ((c["response_metadata"] as? [String: Any])?["next_cursor"] as? String) ?? ""
                    if cursor.isEmpty { break }
                }
            }
            if channelId.isEmpty { lastError = "הערוץ iphone-voice לא נמצא (אין גישה)" }
            return !channelId.isEmpty
        } catch {
            lastError = "רשת: " + error.localizedDescription
            return false
        }
    }

    // Uploads the voice clip into the channel. Returns the Slack file id.
    func upload(_ fileURL: URL, turn: String) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let r1 = try await call("files.getUploadURLExternal", ["filename": "iphone-voice-" + turn + ".wav", "length": String(data.count)])
        guard (r1["ok"] as? Bool) == true,
              let uploadURL = r1["upload_url"] as? String,
              let fileId = r1["file_id"] as? String else {
            throw NSError(domain: "slack", code: 2, userInfo: [NSLocalizedDescriptionKey: "getUploadURL " + String(describing: r1["error"])])
        }
        var up = URLRequest(url: URL(string: uploadURL)!)
        up.httpMethod = "POST"
        up.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await session.upload(for: up, from: data)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 300 {
            throw NSError(domain: "slack", code: 3, userInfo: [NSLocalizedDescriptionKey: "upload http " + String(h.statusCode)])
        }
        let filesArr: [[String: String]] = [["id": fileId, "title": "IPHONE-VOICE voice turn=" + turn]]
        let filesJSON = String(data: try JSONSerialization.data(withJSONObject: filesArr), encoding: .utf8) ?? "[]"
        let r3 = try await call("files.completeUploadExternal", [
            "files": filesJSON,
            "channel_id": channelId,
            "initial_comment": "IPHONE-VOICE voice turn=" + turn
        ])
        if (r3["ok"] as? Bool) != true {
            throw NSError(domain: "slack", code: 4, userInfo: [NSLocalizedDescriptionKey: "complete " + String(describing: r3["error"])])
        }
        return fileId
    }

    struct Reply {
        let ts: String
        let text: String
        let fileURL: String?
        var ext: String = "m4a"
    }

    // Looks for a reply from Instinct posted after `since` (unix seconds).
    func findReply(since: Double, ignoring seen: Set<String>) async throws -> Reply? {
        let r = try await call("conversations.history", [
            "channel": channelId,
            "oldest": String(format: "%.6f", since),
            "limit": "15"
        ])
        guard (r["ok"] as? Bool) == true, let msgs = r["messages"] as? [[String: Any]] else { return nil }
        for m in msgs.reversed() {
            let user = (m["user"] as? String) ?? ""
            let isBot = m["bot_id"] != nil
            // Only app/bot senders are accepted, never human users.
            if !isBot {
                if user.isEmpty || user == selfId { continue }
                let info = try? await call("users.info", ["user": user])
                let u = info?["user"] as? [String: Any]
                if (u?["is_bot"] as? Bool) != true { continue }
            }
            guard let ts = m["ts"] as? String, !seen.contains(ts) else { continue }
            let text = (m["text"] as? String) ?? ""
            var fileURL: String? = nil
            var ext = "m4a"
            if let files = m["files"] as? [[String: Any]], let f = files.first {
                fileURL = (f["url_private_download"] as? String) ?? (f["url_private"] as? String)
                if let ft = f["filetype"] as? String, !ft.isEmpty { ext = ft }
                else if let nm = f["name"] as? String, let e = nm.split(separator: ".").last { ext = String(e) }
            }
            if fileURL == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            var rep = Reply(ts: ts, text: text, fileURL: fileURL)
            rep.ext = ext
            return rep
        }
        return nil
    }

    func download(_ urlString: String, ext: String = "m4a") async throws -> URL {
        var req = URLRequest(url: URL(string: urlString)!)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("d=" + dcookie, forHTTPHeaderField: "Cookie")
        let (data, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 300 {
            throw NSError(domain: "slack", code: 4, userInfo: [NSLocalizedDescriptionKey: "download http " + String(h.statusCode)])
        }
        if data.count < 200 || data.prefix(15).elementsEqual(Array("<!DOCTYPE html>".utf8)) || data.prefix(5).elementsEqual(Array("<html".utf8)) {
            throw NSError(domain: "slack", code: 5, userInfo: [NSLocalizedDescriptionKey: "download not audio"])
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("reply-" + UUID().uuidString + "." + ext)
        try data.write(to: out)
        return out
    }
}

// MARK: - Playback and speech helpers

final class DoneDelegate: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    var cont: CheckedContinuation<Void, Never>?
    func finish() {
        let c = cont
        cont = nil
        c?.resume()
    }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finish() }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { finish() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finish() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finish() }
}


// MARK: - Continuous microphone listener

final class Listener: @unchecked Sendable {
    let engine = AVAudioEngine()
    private let lock = NSLock()
    private var tapInstalled = false
    private var enabled = false
    private var enabledSince = Date.distantFuture
    private(set) var lastBufferTime = Date()
    private var converter: AVAudioConverter?
    private var outFile: AVAudioFile?
    private var outURL: URL?
    private var preroll: [AVAudioPCMBuffer] = []
    private var floorDb: Float = -55
    private var speaking = false
    private var aboveT = 0.0
    private var silentT = 0.0
    private var speechT = 0.0
    private var done: URL?
    private(set) var lastDb: Float = -140
    private(set) var peakDb: Float = -140
    private(set) var bufCount = 0
    private var segPeak: Float = -140
    private var tapFormat: AVAudioFormat?
    private(set) var lastChangeTime = Date()
    private var prevDb: Float = -999
    private var peakEma: Float = -35
    private var gain: Float { min(4, max(1, powf(10, (-26 - peakEma) / 20))) }

    func debugString() -> String {
        lock.lock(); defer { lock.unlock() }
        let thr = max(floorDb + 9, -50)
        return "peak=" + String(Int(peakDb)) + " floor=" + String(Int(floorDb)) + " thr=" + String(Int(thr)) + " enabled=" + String(enabled) + " running=" + String(engine.isRunning) + " bufs=" + String(bufCount)
    }

    var diag: ((String) -> Void)?

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self = self, self.wanted else { return }
            self.diag?("engine config change, running=" + String(self.engine.isRunning))
            try? AVAudioSession.sharedInstance().setActive(true)
            if self.engine.isRunning { return }
            do { try self.engine.start(); self.diag?("light restart ok") } catch {
                do { try self.start(); self.diag?("full restart ok") } catch { self.diag?("restart failed: " + error.localizedDescription) }
            }
        }
    }

    var wanted = false
    let player = AVAudioPlayerNode()
    let muteMixer = AVAudioMixerNode()
    let playFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private var graphBuilt = false

    final class Once: @unchecked Sendable {
        private let l = NSLock()
        private var c: CheckedContinuation<Void, Never>?
        init(_ c: CheckedContinuation<Void, Never>) { self.c = c }
        func fire() { l.lock(); let x = c; c = nil; l.unlock(); x?.resume() }
    }

    func toPlayFormat(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if b.format == playFormat { return b }
        guard let conv = AVAudioConverter(from: b.format, to: playFormat) else { return nil }
        let cap = AVAudioFrameCount(Double(b.frameLength) * playFormat.sampleRate / b.format.sampleRate) + 256
        guard let out = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: cap) else { return nil }
        var err: NSError?
        var consumed = false
        conv.convert(to: out, error: &err) { _, st in
            if consumed { st.pointee = .noDataNow; return nil }
            consumed = true
            st.pointee = .haveData
            return b
        }
        return (err == nil && out.frameLength > 0) ? out : nil
    }

    func decodeFile(_ url: URL) -> AVAudioPCMBuffer? {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0,
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        do { try f.read(into: b) } catch { return nil }
        return toPlayFormat(b)
    }

    // Plays through the same engine so the audio session and mic never change.
    func play(_ buffers: [AVAudioPCMBuffer]) async -> Bool {
        guard engine.isRunning, !buffers.isEmpty else { return false }
        if !player.isPlaying { player.play() }
        let total = buffers.reduce(0.0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let once = Once(c)
            for (i, b) in buffers.enumerated() {
                if i == buffers.count - 1 {
                    player.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { _ in once.fire() }
                } else {
                    player.scheduleBuffer(b, completionHandler: nil)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + total + 3) { once.fire() }
        }
        player.stop()
        return true
    }

    func start() throws {
        wanted = true
        let input = engine.inputNode
        if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
        if engine.isRunning { engine.stop() }
        let f = input.outputFormat(forBus: 0)
        guard f.sampleRate > 0, f.channelCount > 0 else {
            throw NSError(domain: "mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "המיקרופון לא זמין"])
        }
        // Graph: input -> muted mixer -> main mixer -> output; reply player node -> main mixer.
        let mixer = engine.mainMixerNode
        mixer.outputVolume = 1
        if !graphBuilt {
            engine.attach(muteMixer)
            engine.attach(player)
            muteMixer.outputVolume = 0
            engine.connect(muteMixer, to: mixer, format: playFormat)
            engine.connect(player, to: mixer, format: playFormat)
            graphBuilt = true
        }
        engine.connect(input, to: muteMixer, format: f)
        input.installTap(onBus: 0, bufferSize: 4096, format: f) { [weak self] buf, _ in self?.process(buf) }
        tapInstalled = true
        tapFormat = f
        lock.lock(); lastBufferTime = Date(); lastChangeTime = Date(); lock.unlock()
        engine.prepare()
        do { try engine.start() } catch {
            let ns = error as NSError
            engine.stop()
            engine.reset()
            throw NSError(domain: "mic", code: 2, userInfo: [NSLocalizedDescriptionKey: "המיקרופון לא התחיל: " + String(ns.code)])
        }
    }

    func checkFormat() {
        guard wanted else { return }
        let f = engine.inputNode.outputFormat(forBus: 0)
        if !engine.isRunning || tapFormat == nil || f != tapFormat! {
            diag?("rebuild: running=" + String(engine.isRunning) + " rate=" + String(Int(f.sampleRate)) + " ch=" + String(f.channelCount))
            do { try start() } catch { diag?("rebuild failed: " + error.localizedDescription) }
        }
    }

    func restart() throws {
        if engine.isRunning { return }
        do { try engine.start() } catch { try start() }
    }

    func shutdown() {
        wanted = false
        lock.lock(); resetLocked(deleteFile: true); enabled = false; lock.unlock()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
    }

    func enable() {
        lock.lock()
        if !enabled { resetLocked(deleteFile: true); enabled = true; enabledSince = Date(); peakDb = -140 }
        lock.unlock()
    }

    func disable() {
        lock.lock(); resetLocked(deleteFile: true); enabled = false; lock.unlock()
    }

    func takeSegment() -> URL? {
        lock.lock(); defer { lock.unlock() }
        let d = done
        done = nil
        return d
    }

    private func resetLocked(deleteFile: Bool) {
        outFile = nil
        if deleteFile, let u = outURL { try? FileManager.default.removeItem(at: u) }
        outURL = nil
        converter = nil
        preroll.removeAll()
        speaking = false
        aboveT = 0; silentT = 0; speechT = 0
    }

    private func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength),
              let src = b.floatChannelData, let dst = c.floatChannelData else { return nil }
        c.frameLength = b.frameLength
        for ch in 0..<Int(b.format.channelCount) {
            memcpy(dst[ch], src[ch], Int(b.frameLength) * MemoryLayout<Float>.size)
        }
        return c
    }

    private func write(_ buf: AVAudioPCMBuffer) {
        guard let file = outFile, let src = buf.floatChannelData, buf.frameLength > 0,
              let out = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: buf.frameLength),
              let dst = out.floatChannelData else { return }
        out.frameLength = buf.frameLength
        let g = gain
        let n = Int(buf.frameLength)
        for i in 0..<n { dst[0][i] = max(-0.98, min(0.98, src[0][i] * g)) }
        try? file.write(from: out)
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        lastBufferTime = Date()
        bufCount += 1
        if let c0 = buf.floatChannelData, buf.frameLength > 0 {
            var sq: Float = 0
            let nn = Int(buf.frameLength)
            for i in 0..<nn { let v = c0[0][i]; sq += v * v }
            lastDb = 20 * log10(max((sq / Float(nn)).squareRoot(), 1e-7))
            if abs(lastDb - prevDb) > 0.01 { lastChangeTime = Date(); prevDb = lastDb }
            if enabled && lastDb > peakDb { peakDb = lastDb }
        }
        guard enabled, Date().timeIntervalSince(enabledSince) > 0.6,
              let ch = buf.floatChannelData, buf.frameLength > 0 else { return }
        let n = Int(buf.frameLength)
        var sum: Float = 0
        for i in 0..<n { let v = ch[0][i]; sum += v * v }
        let rms = (sum / Float(n)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        let dt = Double(n) / buf.format.sampleRate
        let threshold = max(floorDb + 9, -50)
        if db > threshold {
            aboveT += dt
            silentT = 0
            if aboveT >= 0.3 && !speaking {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("turn-" + UUID().uuidString + ".wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: buf.format.sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
                if let f = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) {
                    outFile = f; outURL = url
                    speaking = true
                    speechT = 0
                    segPeak = -140
                    for p in preroll { write(p) }
                    preroll.removeAll()
                }
            }
        } else {
            aboveT = 0
            if speaking { silentT += dt } else { floorDb = floorDb * 0.97 + db * 0.03 }
        }
        if speaking {
            speechT += dt
            if db > segPeak { segPeak = db }
            write(buf)
            if silentT >= 1.4 || speechT > 60 {
                let url = outURL
                let long = speechT >= 0.8
                outFile = nil
                converter = nil
                speaking = false
                if long, let u = url {
                    outURL = nil
                    done = u
                    enabled = false
                    peakEma = peakEma * 0.5 + segPeak * 0.5
                    let g = gain
                    diag?("segment peak=" + String(Int(segPeak)) + " floor=" + String(Int(floorDb)) + " gain=" + String(format: "%.1f", g) + " dur=" + String(format: "%.1f", speechT))
                } else {
                    if let u = url { try? FileManager.default.removeItem(at: u) }
                    outURL = nil
                }
                aboveT = 0; silentT = 0; speechT = 0
            }
        } else {
            if let c = copy(buf) { preroll.append(c) }
            if preroll.count > 8 { preroll.removeFirst() }
        }
    }
}

// MARK: - Core loop

@MainActor
final class Core: ObservableObject {
    @Published var status: String = "מוכן"
    @Published var needLogin: Bool = false
    @Published var running: Bool = false
    @Published var showLogin: Bool = false

    let slack = Slack()
    private var loopTask: Task<Void, Never>?
    private let doneDelegate = DoneDelegate()
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private let listener = Listener()
    private var keepAlive: AVAudioPlayer?

    // Silent looping audio keeps the audio session active so iOS does not suspend the app in the background.
    private func ensureKeepAlive() {
        if let k = keepAlive, k.isPlaying { return }
        let n = 8000 * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n)); d.append(Data(count: n))
        if let p = try? AVAudioPlayer(data: d, fileTypeHint: "wav") {
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            p.play()
            keepAlive = p
        }
    }
    private var seenReplies = Set<String>()

    private var diagCount = 0
    private var lastDiag = Date.distantPast

    func postDiag(_ m: String) {
        guard diagCount < 40, Date().timeIntervalSince(lastDiag) > 2, !slack.channelId.isEmpty else { return }
        diagCount += 1
        lastDiag = Date()
        let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
        let msg = "IPHONE-VOICE log: " + bg + " " + m
        let sl = slack
        Task { _ = try? await sl.call("chat.postMessage", ["channel": sl.channelId, "text": msg]) }
    }

    init() {
        listener.diag = { [weak self] m in Task { @MainActor in self?.postDiag(m) } }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let r = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 99
            let ss = AVAudioSession.sharedInstance()
            let ins = ss.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            let outs = ss.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            let info = "route change reason=" + String(r) + " cat=" + ss.category.rawValue + " mode=" + ss.mode.rawValue + " in=" + ins + " out=" + outs
            Task { @MainActor in
                self?.postDiag(info)
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.listener.checkFormat()
            }
        }
        synth.delegate = doneDelegate
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            Task { @MainActor in self.postDiag("interruption type=" + String(raw)) }
            if AVAudioSession.InterruptionType(rawValue: raw) == .ended {
                try? AVAudioSession.sharedInstance().setActive(true)
                Task { @MainActor in
                    self.ensureKeepAlive()
                    if self.running { try? self.listener.start() }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.running && !self.needLogin && self.slack.token.count > 0 { self.start() }
            }
        }
    }

    func start() {
        if running { return }
        running = true
        loopTask = Task { await self.mainLoop() }
    }

    func stop() {
        running = false
        loopTask?.cancel()
        loopTask = nil
        listener.shutdown()
        player?.stop()
        keepAlive?.stop()
        keepAlive = nil
        synth.stopSpeaking(at: .immediate)
        status = "נעצר"
    }

    func credentialsFound(token: String, d: String, domain: String) {
        slack.token = token
        slack.dcookie = d
        slack.domain = domain
        slack.channelId = ""
        needLogin = false
        showLogin = false
        status = "התחברות נקלטה, בודק"
        start()
    }

    private func setupSession() {
        let s = AVAudioSession.sharedInstance()
        let opts: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        if s.category != .playAndRecord || s.categoryOptions != opts {
            try? s.setCategory(.playAndRecord, mode: .default, options: opts)
        }
        try? s.setActive(true)
        ensureKeepAlive()
    }

    final class Collector: @unchecked Sendable {
        private let l = NSLock()
        private var bufs: [AVAudioPCMBuffer] = []
        private var c: CheckedContinuation<[AVAudioPCMBuffer]?, Never>?
        private let listener: Listener
        init(_ c: CheckedContinuation<[AVAudioPCMBuffer]?, Never>, _ listener: Listener) { self.c = c; self.listener = listener }
        func add(_ b: AVAudioBuffer) {
            guard let p = b as? AVAudioPCMBuffer else { return }
            if p.frameLength == 0 { finish(); return }
            if let cv = listener.toPlayFormat(p) { l.lock(); bufs.append(cv); l.unlock() }
        }
        func finish() {
            l.lock(); let x = c; c = nil; let r = bufs; l.unlock()
            x?.resume(returning: r.isEmpty ? nil : r)
        }
    }

    private func synthBuffers(_ text: String) async -> [AVAudioPCMBuffer]? {
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "he-IL")
        u.rate = 0.5
        let lst = listener
        return await withCheckedContinuation { (c: CheckedContinuation<[AVAudioPCMBuffer]?, Never>) in
            let col = Collector(c, lst)
            synth.write(u) { b in col.add(b) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { col.finish() }
        }
    }

    private func say(_ text: String) async {
        if listener.engine.isRunning, let bufs = await synthBuffers(text), await listener.play(bufs) { return }
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "he-IL")
        u.rate = 0.5
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            doneDelegate.cont = c
            synth.speak(u)
        }
    }

    private func playFile(_ url: URL) async {
        if listener.engine.isRunning, let buf = listener.decodeFile(url), await listener.play([buf]) { return }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = doneDelegate
            player = p
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                doneDelegate.cont = c
                if !p.play() { doneDelegate.finish() }
            }
        } catch {
            status = "שגיאת השמעה: " + error.localizedDescription
            await say("לא הצלחתי להשמיע את התשובה")
        }
    }

    private func requestMic() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { ok in c.resume(returning: ok) }
        }
    }

    private func mainLoop() async {
        var okLogin = await slack.valid()
        var tries = 0
        while !okLogin && !slack.lastError.hasPrefix("auth:") && !slack.lastError.hasPrefix("חסרים") && tries < 4 {
            tries += 1
            status = "שגיאה זמנית: " + slack.lastError
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            okLogin = await slack.valid()
        }
        if !okLogin {
            needLogin = true
            running = false
            status = "שגיאה: " + slack.lastError
            await say("צריך להתחבר לסלאק")
            return
        }
        if !(await requestMic()) {
            running = false
            status = "אין הרשאת מיקרופון"
            return
        }
        setupSession()
        try? listener.start()
        status = "מקשיב"
        await say("מקשיב")
        var failures = 0
        var stage = "record"
        var lastLog = Date.distantPast
        while running && !Task.isCancelled {
            do {
                stage = "record"
                guard let clip = try await recordTurn() else { continue }
                stage = "upload"
                status = "שולח"
                let turn = String(Int(Date().timeIntervalSince1970), radix: 36)
                let since = Date().timeIntervalSince1970 - 2
                let fileId = try await slack.upload(clip, turn: turn)
                try? FileManager.default.removeItem(at: clip)
                status = "מחכה לתשובה"
                stage = "reply"
                await waitForReply(since: since)
                stage = "cleanup"
                _ = try? await slack.call("files.delete", ["file": fileId])
                failures = 0
                setupSession()
                status = "מקשיב"
            } catch {
                failures += 1
                let ns = error as NSError
                status = "שגיאה: " + error.localizedDescription
                if ns.domain == "mic" { status = "המיקרופון תפוס (אפליקציה אחרת?), מנסה שוב" }
                if (failures == 1 || failures % 20 == 0) && Date().timeIntervalSince(lastLog) > 20 {
                    lastLog = Date()
                    let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
                    let msg = "IPHONE-VOICE log: stage=" + stage + " " + bg + " err=" + ns.domain + "/" + String(ns.code) + " " + error.localizedDescription
                    _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": msg])
                }
                if failures == 1 || failures % 5 == 0 { await say(stage == "record" ? "לא הבנתי" : "שגיאה") }
                if !(await slack.valid()) {
                    let le = slack.lastError
                    let authBad = le.hasPrefix("auth:") && !le.contains("ratelimited")
                    if authBad {
                        needLogin = true
                        running = false
                        status = "צריך להתחבר מחדש (" + le + ")"
                        await say("צריך להתחבר מחדש לסלאק")
                        return
                    }
                    status = "שגיאה זמנית: " + le
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                setupSession()
            }
        }
    }

    // Mic stays open continuously (one engine); turns are cut from it by level.
    private func recordTurn() async throws -> URL? {
        if !listener.engine.isRunning {
            setupSession()
            do { try listener.start() } catch {
                try? await Task.sleep(nanoseconds: 700_000_000)
                setupSession()
                try await Task.sleep(nanoseconds: 300_000_000)
                try listener.start()
            }
        }
        listener.enable()
        status = "מקשיב"
        let began = Date()
        var tick = 0
        var logged = false
        while running && !Task.isCancelled {
            try await Task.sleep(nanoseconds: 150_000_000)
            tick += 1
            if let u = listener.takeSegment() { return u }
            if !listener.engine.isRunning {
                setupSession()
                try listener.restart()
                listener.enable()
            } else if Date().timeIntervalSince(listener.lastBufferTime) > 5 || Date().timeIntervalSince(listener.lastChangeTime) > 6 {
                postDiag("stale mic, restarting engine " + listener.debugString())
                setupSession()
                try listener.start()
                listener.enable()
            }
            if tick % 4 == 0 { status = "מקשיב " + String(Int(listener.lastDb)) + "dB" }
            if !logged && Date().timeIntervalSince(began) > 20 && listener.peakDb > -58 {
                logged = true
                _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": "IPHONE-VOICE log: no segment after 20s " + listener.debugString()])
            }
        }
        listener.disable()
        return nil
    }

    private func waitForReply(since: Double) async {
        let start = Date()
        while running && !Task.isCancelled && Date().timeIntervalSince(start) < 75 {
            do {
                if let r = try await slack.findReply(since: since, ignoring: seenReplies) {
                    seenReplies.insert(r.ts)
                    if let f = r.fileURL {
                        status = "משמיע תשובה"
                        do {
                            let local = try await slack.download(f, ext: r.ext)
                            setupSession()
                            await playFile(local)
                            try? FileManager.default.removeItem(at: local)
                        } catch {
                            status = "שגיאת הורדה: " + error.localizedDescription
                            await say("לא הצלחתי להשמיע את התשובה")
                        }
                    } else {
                        var text = r.text
                        if let range = text.range(of: ":"), text.hasPrefix("REPLY") {
                            text = String(text[range.upperBound...])
                        }
                        status = "משמיע תשובה"
                        await say(text)
                    }
                    return
                }
            } catch {
                // keep polling
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if running { await say("אין תשובה") }
    }
}

// MARK: - Slack login web view

struct SlackLoginView: UIViewRepresentable {
    let onCreds: (String, String, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCreds: onCreds) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore.default()
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        context.coordinator.web = w
        w.load(URLRequest(url: URL(string: "https://slack.com/signin")!))
        context.coordinator.startPolling()
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject {
        var web: WKWebView?
        var timer: Timer?
        let onCreds: (String, String, String) -> Void
        var done = false

        init(onCreds: @escaping (String, String, String) -> Void) { self.onCreds = onCreds }

        func startPolling() {
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.check() }
        }

        func check() {
            guard let w = web, !done else { return }
            let js = "(function(){try{var c=JSON.parse(localStorage.getItem('localConfig_v2'));var k=Object.keys(c.teams)[0];var t=c.teams[k];return t?JSON.stringify({t:t.token,d:t.domain}):'';}catch(e){return '';}})()"
            w.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self, !self.done, let raw = result as? String, let jd = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: jd) as? [String: String],
                      let tok = obj["t"], tok.hasPrefix("xoxc-"), let dom = obj["d"], !dom.isEmpty else { return }
                w.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    for c in cookies where c.name == "d" && c.domain.contains("slack.com") {
                        if self.done { return }
                        self.done = true
                        self.timer?.invalidate()
                        DispatchQueue.main.async { self.onCreds(tok, c.value, dom) }
                        return
                    }
                }
            }
        }
    }
}

// MARK: - UI

struct ContentView: View {
    @ObservedObject var core: Core

    var body: some View {
        VStack(spacing: 24) {
            Text(core.status)
                .font(.system(size: 34, weight: .bold))
                .multilineTextAlignment(.center)
                .padding()
            if core.needLogin {
                Button("התחברות לסלאק") { core.showLogin = true }
                    .font(.title2)
                    .buttonStyle(.borderedProminent)
            } else if core.running {
                Button("עצור") { core.stop() }
                    .font(.title2)
                    .buttonStyle(.bordered)
            } else {
                Button("התחל") { core.start() }
                    .font(.title2)
                    .buttonStyle(.borderedProminent)
            }
            Button("התחברות מחדש") { core.showLogin = true }
                .font(.footnote)
        }
        .padding()
        .sheet(isPresented: $core.showLogin) {
            SlackLoginView { tok, d, dom in core.credentialsFound(token: tok, d: d, domain: dom) }
        }
        .onAppear {
            if !core.running {
                if core.slack.token.isEmpty { core.needLogin = true; core.status = "צריך להתחבר לסלאק" } else { core.start() }
            }
        }
    }
}
