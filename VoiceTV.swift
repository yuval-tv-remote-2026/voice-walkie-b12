import SwiftUI
import AVFoundation
import WebKit
import Speech
import AppIntents
import MediaPlayer
import CallKit

// No workspace identifiers live in the source. After the in-app login the
// workspace domain, own user id and target channel are discovered and stored
// on the device only.
let CHANNEL_NAME = "iphone-voice"

@main
struct VoiceTVApp: App {
    private let core = Core.shared
    var body: some Scene {
        WindowGroup {
            ContentView(core: core)
        }
    }
}

extension Notification.Name {
    static let startListeningShortcut = Notification.Name("startListeningShortcut")
    static let ringCallShortcut = Notification.Name("ringCallShortcut")
}

// Siri / App Shortcuts: opens the app straight into listening, hands-free.
struct StartListeningIntent: AppIntent {
    static var title: LocalizedStringResource = "התחל להקשיב"
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .startListeningShortcut, object: nil)
        }
        return .result()
    }
}

// Rings the in-app call (car answer button then starts a voice turn). Runs in the background app, no unlock needed.
struct RingCallIntent: AppIntent {
    static var title: LocalizedStringResource = "התחל שיחה"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        await Core.shared.ringFromIntent()
        return .result()
    }
}

// Same, but brings the app to the front first. Use it in a Shortcut if the background version does not ring.
struct RingCallOpenIntent: AppIntent {
    static var title: LocalizedStringResource = "התחל שיחה (פותח את האפליקציה)"
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult {
        await Core.shared.ringFromIntent()
        return .result()
    }
}

struct VoiceTVShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartListeningIntent(),
            phrases: [
                "Start listening in \(.applicationName)",
                "Talk to \(.applicationName)"
            ],
            shortTitle: "התחל להקשיב",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: RingCallIntent(),
            phrases: [
                "Start a call in \(.applicationName)",
                "Ring \(.applicationName)"
            ],
            shortTitle: "התחל שיחה",
            systemImageName: "phone.fill"
        )
        AppShortcut(
            intent: RingCallOpenIntent(),
            phrases: [
                "Open and ring \(.applicationName)"
            ],
            shortTitle: "התחל שיחה (פותח)",
            systemImageName: "phone.arrow.up.right.fill"
        )
    }
}

// MARK: - Slack web session client

final class Slack {
    var lastHeard: String = ""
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
        let r1 = try await call("files.getUploadURLExternal", ["filename": "iphone-voice-" + turn + "." + fileURL.pathExtension, "length": String(data.count)])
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
        guard (r["ok"] as? Bool) == true, let top = r["messages"] as? [[String: Any]] else { return nil }
        // Replies posted inside a thread under one of our messages do not show in channel history: read them too.
        var msgs = top
        var threads = 0
        for m in top where ((m["reply_count"] as? Int) ?? 0) > 0 && threads < 3 {
            guard let pts = m["ts"] as? String else { continue }
            threads += 1
            let rr = try? await call("conversations.replies", [
                "channel": channelId,
                "ts": pts,
                "oldest": String(format: "%.6f", since),
                "limit": "15"
            ])
            if let rm = rr?["messages"] as? [[String: Any]] {
                for x in rm where (x["ts"] as? String) != pts { msgs.append(x) }
            }
        }
        msgs.sort { (Double($0["ts"] as? String ?? "0") ?? 0) > (Double($1["ts"] as? String ?? "0") ?? 0) }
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
            if text.hasPrefix("HEARD:") {
                lastHeard = String(text.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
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
    var engine = AVAudioEngine()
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
    private var forceEnd = false
    private var manual = false
    private var heard = false
    var noSpeechLimit = 8.0
    static var callActive = false
    // True while a call is ringing or answered but CallKit has not yet activated the audio session: do not touch the mic.
    static var holdOff = false
    private var dbWin: [Float] = []
    private var dtWin: [Double] = []

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.wanted, !Listener.holdOff else { return }
            if !Listener.callActive { try? AVAudioSession.sharedInstance().setActive(true) }
            try? self.start()
        }
    }

    var wanted = false

    static var lastInfo = ""

    // Voice processing is only tried on car / Bluetooth routes. On the phone mic it can hang the start.
    static func carRoute() -> Bool {
        let r = AVAudioSession.sharedInstance().currentRoute
        let types: [AVAudioSession.Port] = [.carAudio, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
        return (r.inputs + r.outputs).contains { types.contains($0.portType) }
    }

    // Starts the mic off the main thread and gives up waiting after the timeout, so a hang cannot freeze the app.
    func startGuarded(timeout: Double) async -> Bool {
        final class Gate: @unchecked Sendable {
            let lock = NSLock(); var done = false
            func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let gate = Gate()
            DispatchQueue.global().async {
                var ok = false
                do { try self.start(); ok = true } catch {}
                if gate.first() { cont.resume(returning: ok) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if gate.first() { cont.resume(returning: false) }
            }
        }
    }

    func start() throws {
        if Listener.holdOff { throw NSError(domain: "mic", code: 5, userInfo: [NSLocalizedDescriptionKey: "ממתין לשיחה"]) }
        var last: Error?
        // Inside a call CallKit owns the session: never activate it ourselves, just wait and retry.
        // In a call every retry tries the next way of opening the mic (voice processing is the call path for CarPlay/car audio).
        let tries = Listener.callActive ? 9 : 3
        for i in 0..<tries {
            let rung = (Listener.callActive && Listener.carRoute()) ? (i % 3) : 2
            do { try startOnce(rung: rung); return } catch {
                last = error
                if !Listener.callActive { try? AVAudioSession.sharedInstance().setActive(true) }
                Thread.sleep(forTimeInterval: Listener.callActive ? 0.5 : 0.4)
            }
        }
        throw last ?? NSError(domain: "mic", code: 3)
    }

    // rung 0: voice processing on, full graph. rung 1: voice processing on, input only. rung 2: plain engine (phone mic).
    private func startOnce(rung: Int) throws {
        wanted = true
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        if engine.isRunning { engine.stop() }
        // A fresh engine each time: voice processing can only be toggled on a clean one.
        engine = AVAudioEngine()
        let input = engine.inputNode
        var vp = "off"
        if rung < 2 {
            do { try input.setVoiceProcessingEnabled(true); vp = "on" } catch { vp = "err" + String((error as NSError).code) }
        }
        let f = input.outputFormat(forBus: 0)
        let of = engine.outputNode.outputFormat(forBus: 0)
        Listener.lastInfo = "rung=" + String(rung) + " vp=" + vp + " inFmt=" + String(Int(f.sampleRate)) + "/" + String(f.channelCount) + " outFmt=" + String(Int(of.sampleRate)) + "/" + String(of.channelCount)
        guard f.sampleRate > 0, f.channelCount > 0 else {
            throw NSError(domain: "mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "המיקרופון לא זמין"])
        }
        if rung != 1 {
            // A complete graph (input -> muted mixer -> output) avoids engine start failures.
            let mixer = engine.mainMixerNode
            mixer.outputVolume = 0
            engine.disconnectNodeOutput(input)
            engine.connect(input, to: mixer, format: f)
            input.installTap(onBus: 0, bufferSize: 4096, format: f) { [weak self] buf, _ in self?.process(buf) }
        } else {
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buf, _ in self?.process(buf) }
        }
        tapInstalled = true
        lock.lock(); lastBufferTime = Date(); lock.unlock()
        engine.prepare()
        do { try engine.start() } catch {
            let ns = error as NSError
            if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
            engine.stop()
            engine.reset()
            throw NSError(domain: "mic", code: 2, userInfo: [NSLocalizedDescriptionKey: "המיקרופון לא התחיל: " + String(ns.code)])
        }
    }

    func shutdown() {
        wanted = false
        lock.lock(); resetLocked(deleteFile: true); enabled = false; lock.unlock()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
    }

    func enable() {
        lock.lock()
        if !enabled { resetLocked(deleteFile: true); enabled = true; enabledSince = Date() }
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

    func hasHeard() -> Bool { lock.lock(); defer { lock.unlock() }; return heard }
    func capturing() -> Bool { lock.lock(); defer { lock.unlock() }; return speaking }

    // Push-to-talk (steering wheel): begin a segment immediately; normal silence rules end it.
    func forceStart() {
        lock.lock(); defer { lock.unlock() }
        if !enabled { resetLocked(deleteFile: true); enabled = true; enabledSince = Date().addingTimeInterval(-1) }
        if speaking { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("turn-" + UUID().uuidString + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32000
        ]
        let srcFormat = preroll.last?.format ?? engine.inputNode.outputFormat(forBus: 0)
        guard let f = try? AVAudioFile(forWriting: url, settings: settings),
              let c = AVAudioConverter(from: srcFormat, to: f.processingFormat) else { return }
        outFile = f; outURL = url; converter = c
        speaking = true
        speechT = 0; aboveT = 0; silentT = 0
        manual = true; heard = false
        for p in preroll { write(p) }
        preroll.removeAll()
    }

    // Second press: end the segment now.
    func forceStop() { lock.lock(); if speaking { forceEnd = true }; lock.unlock() }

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
        guard let file = outFile, let conv = converter else { return }
        let ratio = file.processingFormat.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: cap) else { return }
        var err: NSError?
        var consumed = false
        conv.convert(to: out, error: &err) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return buf
        }
        if err == nil && out.frameLength > 0 { try? file.write(from: out) }
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        lastBufferTime = Date()
        guard enabled, Date().timeIntervalSince(enabledSince) > 0.6,
              let ch = buf.floatChannelData, buf.frameLength > 0 else { return }
        let n = Int(buf.frameLength)
        var sum: Float = 0
        for i in 0..<n { let v = ch[0][i]; sum += v * v }
        let rms = (sum / Float(n)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        let dt = Double(n) / buf.format.sampleRate
        // Rolling 1.5 s minimum = ambient noise estimate (adapts to car noise and HFP hiss).
        dbWin.append(db); dtWin.append(dt)
        var tot = dtWin.reduce(0, +)
        while tot > 1.5 && dbWin.count > 1 { tot -= dtWin.removeFirst(); dbWin.removeFirst() }
        let noise = dbWin.min() ?? floorDb
        let threshold: Float = speaking ? max(noise + 9, -50) : max(floorDb + 12, -42)
        if db > threshold {
            aboveT += dt
            silentT = 0
            if speaking && manual && aboveT >= 0.15 { heard = true }
            if aboveT >= 0.3 && !speaking {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("turn-" + UUID().uuidString + ".m4a")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 32000
                ]
                if let f = try? AVAudioFile(forWriting: url, settings: settings),
                   let c = AVAudioConverter(from: buf.format, to: f.processingFormat) {
                    outFile = f; outURL = url; converter = c
                    speaking = true
                    speechT = 0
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
            write(buf)
            let noSpeech = manual && !heard
            if (silentT >= 1.3 && !noSpeech) || speechT > 60 || forceEnd || (noSpeech && speechT >= noSpeechLimit) {
                let url = outURL
                let long = speechT >= 0.8 && (heard || forceEnd || !manual)
                outFile = nil
                converter = nil
                speaking = false
                if long, let u = url {
                    outURL = nil
                    done = u
                    enabled = false
                } else {
                    if let u = url { try? FileManager.default.removeItem(at: u) }
                    outURL = nil
                }
                aboveT = 0; silentT = 0; speechT = 0; forceEnd = false; manual = false; heard = false
            }
        } else {
            if let c = copy(buf) { preroll.append(c) }
            if preroll.count > 8 { preroll.removeFirst() }
        }
    }
}

// MARK: - Core loop

@MainActor
final class CallDelegate: NSObject, CXProviderDelegate {
    weak var core: Core?
    init(core: Core) { self.core = core }
    nonisolated func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in self.core?.callEnded() }
    }
    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        Task { @MainActor in self.core?.callAnswerAction() }
        action.fulfill()
    }
    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        Task { @MainActor in self.core?.callEnded() }
        action.fulfill()
    }
    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in self.core?.callAudioActivated() }
    }
    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {}
}

@MainActor
final class Core: ObservableObject {
    static let shared = Core()
    @Published var status: String = "מוכן"
    @Published var canCancel: Bool = false
    private var cancelled = false
    private var currentTurn = ""
    @Published var heardText: String = ""
    @Published var replyText: String = ""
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
    private var chimePlayer: AVAudioPlayer?
    @Published var talkOn = false
    let voiceMode = false
    private var acceptingButton = false
    private var lastWheel = Date.distantPast
    private var remoteSetup = false
    private var interrupted = false

    // Silent looping audio keeps the audio session active so iOS does not suspend the app in the background.
    private func ensureKeepAlive() {
        if let k = keepAlive, k.isPlaying { return }
        let n = 44100 * 2 * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(44100); u32(88200); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n))
        var pcm = Data(capacity: n)
        for i in 0..<(n / 2) { var v = Int16(i % 2 == 0 ? 2 : -2).littleEndian; pcm.append(Data(bytes: &v, count: 2)) }
        d.append(pcm)
        if let p = try? AVAudioPlayer(data: d, fileTypeHint: "wav") {
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            p.play()
            keepAlive = p
        }
    }
    private var seenReplies = Set<String>()

    // MARK: CallKit. The on-screen button rings an incoming "call"; the car's answer button starts a turn,
    // hang-up ends it. While the call is active iOS pauses Spotify and resumes it when the call ends.
    private var inCall = false { didSet { Listener.callActive = inCall } }
    private var callUUID: UUID? { didSet { updateHold() } }
    private var callAudioLive = false { didSet { updateHold() } }
    private func updateHold() { Listener.holdOff = (callUUID != nil && !callAudioLive) }
    private var lastRouteWake = Date.distantPast
    private func routeDesc() -> String {
        let s = AVAudioSession.sharedInstance()
        let ins = s.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let outs = s.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return "in=[" + ins + "] out=[" + outs + "] cat=" + s.category.rawValue + " mode=" + s.mode.rawValue + " opts=" + String(s.categoryOptions.rawValue) + " call=" + (callUUID == nil ? "none" : (callAudioLive ? "live" : (callAnswered ? "answered" : "ringing")))
    }
    private var callAnswered = false
    private var callReported = false
    private var autoListen = false
    private let callController = CXCallController()
    private lazy var provider: CXProvider = {
        let c = CXProviderConfiguration(localizedName: "Voice")
        c.supportsVideo = false
        c.maximumCallGroups = 1
        c.maximumCallsPerCallGroup = 1
        c.supportedHandleTypes = [.generic]
        let p = CXProvider(configuration: c)
        p.setDelegate(callDelegate, queue: nil)
        return p
    }()
    private lazy var callDelegate = CallDelegate(core: self)

    func ringCall() {
        guard callUUID == nil else { return }
        let id = UUID()
        callAudioLive = false
        callUUID = id
        callAnswered = false
        callReported = false
        let u = CXCallUpdate()
        u.remoteHandle = CXHandle(type: .generic, value: "Voice")
        u.localizedCallerName = "Voice"
        u.hasVideo = false
        u.supportsHolding = false
        u.supportsGrouping = false
        u.supportsUngrouping = false
        u.supportsDTMF = false
        status = "מצלצל, ענה מההגה"
        provider.reportNewIncomingCall(with: id, update: u) { [weak self] err in
            let ns = err as NSError?
            let msg = ns.map { $0.localizedDescription + " [" + $0.domain + "/" + String($0.code) + "]" }
            Task { @MainActor in
                guard let self = self else { return }
                if let msg = msg {
                    self.callUUID = nil
                    self.status = "שגיאת שיחה: " + msg
                    await self.postLog("reportNewIncomingCall failed: " + msg)
                } else {
                    self.callReported = true
                    await self.postLog("call ringing")
                }
            }
        }
    }

    // Entry point for the Siri / Shortcuts intents. Works from a cold background launch:
    // starts the loop if needed and rings right away (the mic is only needed once the call is answered).
    func ringFromIntent() async {
        if callUUID != nil { return }
        if slack.token.isEmpty {
            needLogin = true
            status = "צריך להתחבר לסלאק"
            return
        }
        if !running { start() }
        ringCall()
        for _ in 0..<40 {
            if callUUID == nil || callReported { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    func answerFromUI() {
        guard let id = callUUID, !callAnswered else { return }
        callController.request(CXTransaction(action: CXAnswerCallAction(call: id)), completion: { _ in })
    }

    func endCall() {
        guard let id = callUUID else { return }
        callController.request(CXTransaction(action: CXEndCallAction(call: id)), completion: { [weak self] err in
            let failed = err != nil
            Task { @MainActor in
                if failed { self?.callUUID = nil; self?.inCall = false; self?.callAnswered = false }
            }
        })
    }

    fileprivate func callAnswerAction() {
        // Car/Bluetooth hands-free needs .allowBluetooth for the mic; a call must not mix. Set before CallKit activates the session.
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker])
        inCall = true
        callAnswered = true
        status = "בשיחה"
    }

    fileprivate func callAudioActivated() {
        callAudioLive = true
        Task { await self.postLog("audio active " + self.routeDesc()) }
        interrupted = false
        if callUUID != nil { inCall = true; callAnswered = true }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard self.callAnswered, self.running else { return }
            if !self.listener.engine.isRunning {
                await self.postLog("mic start begin car=" + String(Listener.carRoute()))
                let ok = await self.listener.startGuarded(timeout: 6)
                await self.postLog("mic start end ok=" + String(ok))
            }
            await self.postLog("mic " + (self.listener.engine.isRunning ? "running " : "NOT running ") + Listener.lastInfo + " " + self.routeDesc())
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard self.callAnswered else { return }
            // Cold start: the loop may not be at the listening step yet. It starts listening itself once there.
            guard self.acceptingButton else { self.autoListen = true; return }
            self.lastWheel = Date()
            self.listener.noSpeechLimit = 60
            self.listener.forceStart()
            self.talkOn = true
            self.status = "מקליט, דבר"
            await self.postLog("call answered, recording")
        }
    }

    fileprivate func callEnded() {
        let wasAnswered = callAnswered
        autoListen = false
        listener.noSpeechLimit = 8
        callUUID = nil
        callAudioLive = false
        callAnswered = false
        inCall = false
        if listener.capturing() {
            if listener.hasHeard() { listener.forceStop() } else { listener.disable(); talkOn = false; status = "מוכן" }
        }
        if wasAnswered && !canCancel && talkOn { talkOn = false }
        if canCancel { cancelTurn() }
        if !acceptingButton && wasAnswered && !canCancel && status == "מקליט, דבר" { status = "מוכן" }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if !self.inCall && self.running { self.interrupted = false; self.setupSession() }
        }
    }

    init() {
        synth.delegate = doneDelegate
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if AVAudioSession.InterruptionType(rawValue: raw) == .began {
                Task { @MainActor in self.interrupted = true }
            }
            if AVAudioSession.InterruptionType(rawValue: raw) == .ended {
                try? AVAudioSession.sharedInstance().setActive(true)
                Task { @MainActor in
                    self.interrupted = false
                    self.ensureKeepAlive()
                    if self.running { try? self.listener.start() }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.running, self.callAnswered, self.callAudioLive, !self.listener.engine.isRunning else { return }
                if Date().timeIntervalSince(self.lastRouteWake) < 1.0 { return }
                self.lastRouteWake = Date()
                try? await Task.sleep(nanoseconds: 300_000_000)
                if !self.listener.engine.isRunning { try? self.listener.start() }
            }
        }
        NotificationCenter.default.addObserver(forName: .ringCallShortcut, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.ringFromIntent() }
        }
        NotificationCenter.default.addObserver(forName: .startListeningShortcut, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.start() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.running && !self.needLogin && self.slack.token.count > 0 { self.start() }
                if self.running && self.interrupted { self.interrupted = false }
            }
        }
    }

    // Steering wheel (CarPlay) prev/next = push-to-talk. Debounced: some cars send two events per press.
    func wheelPressed(_ src: String = "ui") {
        if src == "ui" && running && callUUID != nil && !callAnswered { answerFromUI(); return }
        if src == "ui" && running && callUUID == nil && acceptingButton && !talkOn && !canCancel { ringCall(); return }
        if src == "ui" && interrupted { interrupted = false; status = "מוכן"; return }
        if !(running && acceptingButton) {
            Task { await self.postLog("remote cmd " + src + " ignored running=\(self.running) accepting=\(self.acceptingButton)") }
        }
        if running && !acceptingButton && canCancel { cancelTurn(); return }
        guard running, acceptingButton else { return }
        let now = Date()
        if now.timeIntervalSince(lastWheel) < 1.0 { return }
        lastWheel = now
        if listener.capturing() {
            listener.forceStop()
            talkOn = false
            status = "מעבד"
        } else {
            enterFocus()
            listener.forceStart()
            talkOn = true
            status = "מקליט, דבר"
        }
    }

    private func setupRemoteCommands() {
        if remoteSetup { return }
        remoteSetup = true
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let cc = MPRemoteCommandCenter.shared()
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.wheelPressed("next") }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.wheelPressed("prev") }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.wheelPressed("toggle") }
            return .success
        }
        // Long press on prev/next arrives on many head units as seek begin/end events; debounce collapses bursts, so hold-to-talk emerges naturally.
        cc.seekForwardCommand.isEnabled = true
        cc.seekForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.wheelPressed("seekF") }
            return .success
        }
        cc.seekBackwardCommand.isEnabled = true
        cc.seekBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.wheelPressed("seekB") }
            return .success
        }
    }

    func start() {
        if running { return }
        running = true
        setupRemoteCommands()
        loopTask = Task { await self.mainLoop() }
    }

    func stop() {
        exitFocus()
        running = false
        loopTask?.cancel()
        loopTask = nil
        listener.shutdown()
        player?.stop()
        keepAlive?.stop()
        keepAlive = nil
        synth.stopSpeaking(at: .immediate)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        canCancel = false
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

    // focusAudio: while true our session is non-mixing, so other audio (music) is paused.
    // While false we mix at full volume (no ducking). Enter/exit through the helpers below so
    // other apps get a proper interruption begin/end and can resume afterwards.
    private var focusAudio = false

    private func enterFocus() {
        if inCall { return }
        if focusAudio { return }
        focusAudio = true
        if voiceMode { return }
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(false)
        setupSession()
    }

    private func exitFocus() {
        if inCall { return }
        if !focusAudio { return }
        focusAudio = false
        if voiceMode { return }
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        setupSession()
    }

    private func setupSession() {
        if inCall { ensureKeepAlive(); return }
        let s = AVAudioSession.sharedInstance()
        // Voice mode: non-mixing the whole time (owns Now Playing so the car wheel reaches the app), no HFP, no session churn.
        // Otherwise: the old behaviour (mix with others while idle, so Spotify keeps the wheel).
        var opts: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
        if !voiceMode {
            opts.insert(.allowBluetooth)
            if !focusAudio { opts.insert(.mixWithOthers) }
        }
        if s.category != .playAndRecord || s.categoryOptions != opts {
            try? s.setCategory(.playAndRecord, mode: .default, options: opts)
        }
        try? s.setActive(true)
        ensureKeepAlive()
        if voiceMode {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [
                MPMediaItemPropertyTitle: "Voice",
                MPMediaItemPropertyArtist: "Voice",
                MPMediaItemPropertyPlaybackDuration: 3600.0,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
                MPNowPlayingInfoPropertyPlaybackRate: 1.0
            ]
            MPNowPlayingInfoCenter.default().playbackState = .playing
        } else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    // The system (Siri-like) voice is never used. Only the reply audio file is played.
    private func say(_ text: String) async { _ = text }

    private func postLog(_ m: String) async {
        guard logCount < 30, !slack.channelId.isEmpty else { return }
        logCount += 1
        let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
        _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": "IPHONE-VOICE log: " + bg + " " + m])
    }
    private var logCount = 0

    private func playFile(_ url: URL) async {
        enterFocus()
        defer { exitFocus() }
        do {
            let sess = AVAudioSession.sharedInstance()
            var activated = false
            for _ in 0..<6 {
                setupSession()
                do { try sess.setActive(true); activated = true; break } catch {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
            if !activated { await postLog("playback: setActive failed") }
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = doneDelegate
            player = p
            var played = true
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                doneDelegate.cont = c
                if !p.play() { played = false; doneDelegate.finish() }
            }
            if !played { await postLog("playback: play() returned false") }
        } catch {
            await postLog("playback error: " + error.localizedDescription)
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
        status = "מוכן"
        await say("מוכן")
        var failures = 0
        var stage = "record"
        var lastLog = Date.distantPast
        while running && !Task.isCancelled {
            do {
                stage = "record"
                guard let clip = try await recordTurn() else { continue }
                stage = "transcribe"
                status = "מתמלל"
                let turn = String(Int(Date().timeIntervalSince1970), radix: 36)
                heardText = ""; replyText = ""; slack.lastHeard = ""
                cancelled = false; currentTurn = turn; canCancel = false
                let sttURL = FileManager.default.temporaryDirectory.appendingPathComponent("stt-" + turn + ".m4a")
                try? FileManager.default.removeItem(at: sttURL)
                var heard: String? = nil
                var whyFail = "copy failed"
                if (try? FileManager.default.copyItem(at: clip, to: sttURL)) != nil {
                    let r = await transcribe(sttURL)
                    try? FileManager.default.removeItem(at: sttURL)
                    heard = r.0; whyFail = r.1
                }
                guard currentTurn == turn, !cancelled else { try? FileManager.default.removeItem(at: clip); continue }
                let since = Date().timeIntervalSince1970 - 2
                if let t = heard, !t.isEmpty {
                    _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": "APPLE: " + turn + " " + t])
                    if heardText.isEmpty { heardText = t }
                } else {
                    // No text: the turn is not sent at all, only logged and signalled.
                    _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": "APPLE-FAIL: " + turn + " " + whyFail])
                    try? FileManager.default.removeItem(at: clip)
                    playFail()
                    if callAnswered { autoListen = true }
                    failures = 0
                    setupSession()
                    status = "מוכן"
                    continue
                }
                stage = "upload"
                status = "שולח"
                let sendURL = Core.makeWav(clip) ?? clip
                let fileId = try await slack.upload(sendURL, turn: turn)
                playDing()
                try? FileManager.default.removeItem(at: clip)
                if sendURL != clip { try? FileManager.default.removeItem(at: sendURL) }
                status = "מחכה לתשובה"
                if UIApplication.shared.applicationState != .background { canCancel = true }
                stage = "reply"
                await waitForReply(since: since)
                canCancel = false
                if callAnswered { autoListen = true }
                stage = "cleanup"
                _ = try? await slack.call("files.delete", ["file": fileId])
                failures = 0
                if !running { return }
                setupSession()
                status = "מוכן"
            } catch {
                if !running || Task.isCancelled || error is CancellationError || (error as NSError).code == NSURLErrorCancelled { return }
                failures += 1
                let ns = error as NSError
                status = "שגיאה: " + error.localizedDescription
                if ns.domain == "mic" { status = "המיקרופון תפוס (אפליקציה אחרת?), מנסה שוב" }
                if (failures == 1 || failures % 20 == 0) && Date().timeIntervalSince(lastLog) > 20 {
                    lastLog = Date()
                    let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
                    let msg = "IPHONE-VOICE log: stage=" + stage + " " + bg + " err=" + ns.domain + "/" + String(ns.code) + " " + error.localizedDescription + " " + routeDesc() + " " + Listener.lastInfo
                    _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": msg])
                }
                if failures == 1 || failures % 5 == 0 { await say("שגיאה") }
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
        while interrupted && running && !Task.isCancelled {
            status = "מושהה, לחץ על המיקרופון"
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        while Listener.holdOff && running && !Task.isCancelled {
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        if !listener.engine.isRunning {
            setupSession()
            do { try listener.start() } catch {
                try? await Task.sleep(nanoseconds: 700_000_000)
                setupSession()
                try await Task.sleep(nanoseconds: 300_000_000)
                try listener.start()
            }
        }
        // Push-to-talk only: no listener.enable() here. Segments begin ONLY via a button
        // press (wheel or on-screen -> wheelPressed -> listener.forceStart); silence still ends them.
        status = "מוכן"
        acceptingButton = true
        if autoListen && callAnswered && inCall {
            autoListen = false
            lastWheel = Date()
            listener.noSpeechLimit = 60
            listener.forceStart()
            talkOn = true
            status = "מקליט, דבר"
        }
        while running && !Task.isCancelled {
            try await Task.sleep(nanoseconds: 150_000_000)
            if let u = listener.takeSegment() { acceptingButton = false; talkOn = false; exitFocus(); return u }
            if talkOn && !listener.capturing() {
                talkOn = false; status = "מוכן"; exitFocus()
                if inCall {
                    // Idle timeout during a call: short chime, then hang up.
                    playFail()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 900_000_000)
                        self.endCall()
                    }
                }
            }
            if !listener.engine.isRunning && !interrupted && !Listener.holdOff {
                setupSession()
                try listener.start()
            }
        }
        acceptingButton = false
        listener.disable()
        return nil
    }

    // Short two-tone chime: the turn went out. Only turns with text are sent, so a ding means sent.
    private func playDing() { playChime([(987.77, 0.0), (1318.51, 0.14)]) }

    // Low descending tone: the turn was recorded but has no text, so it was not sent.
    private func playFail() { playChime([(392.0, 0.0), (311.13, 0.22)]) }

    private func playChime(_ tones: [(Double, Double)]) {
        let sr = 44100
        let total = sr * 4 / 5
        var samples = [Int16](repeating: 0, count: total)
        for i in 0..<total {
            let t = Double(i) / Double(sr)
            var v = 0.0
            for (f, at) in tones {
                if t >= at { let t2 = t - at; v += sin(2 * Double.pi * f * t2) * exp(-t2 * 5.5) * (at > 0 ? 0.85 : 1.0) }
            }
            samples[i] = Int16(max(-1.0, min(1.0, v * 0.5)) * 32767)
        }
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + total * 2)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(sr)); u32(UInt32(sr * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(total * 2))
        d.append(samples.withUnsafeBytes { Data($0) })
        if let p = try? AVAudioPlayer(data: d, fileTypeHint: "wav") {
            p.volume = 1
            p.prepareToPlay()
            p.play()
            chimePlayer = p
        }
    }

    func transcribe(_ url: URL) async -> (String?, String) {
        let (t, why) = await transcribeOnce(url, forceServer: false)
        if t != nil { return (t, why) }
        // On-device recognition (used in the background) fails often; retry once via the server.
        let (t2, why2) = await transcribeOnce(url, forceServer: true)
        if t2 != nil { return (t2, why2) }
        return (nil, why + " | retry: " + why2)
    }

    func transcribeOnce(_ url: URL, forceServer: Bool) async -> (String?, String) {
        let st: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { st in c.resume(returning: st) }
        }
        guard st == .authorized else { return (nil, "not-authorized status=" + String(st.rawValue)) }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "he-IL")) else { return (nil, "no he-IL recognizer") }
        guard rec.isAvailable else { return (nil, "recognizer unavailable") }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.shouldReportPartialResults = false
        let bgNow = UIApplication.shared.applicationState == .background
        var mode = "server"
        if !forceServer && bgNow && rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true; mode = "ondevice" }
        let m = mode
        return await withCheckedContinuation { (c: CheckedContinuation<(String?, String), Never>) in
            var done = false
            var task: SFSpeechRecognitionTask?
            task = rec.recognitionTask(with: req) { result, error in
                if done { return }
                if let r = result, r.isFinal {
                    done = true
                    let t = r.bestTranscription.formattedString
                    c.resume(returning: (t.isEmpty ? nil : t, t.isEmpty ? "empty result " + m : "ok"))
                } else if let e = error as NSError? {
                    done = true
                    c.resume(returning: (nil, "error " + e.domain + "/" + String(e.code) + " " + m))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                if !done { done = true; task?.cancel(); c.resume(returning: (nil, "timeout " + m)) }
            }
        }
    }

    // 16 kHz mono PCM WAV with 0.5 s of silence before and 0.3 s after, so short clips are not clipped.
    static func makeWav(_ src: URL) -> URL? {
        guard let f = try? AVAudioFile(forReading: src), f.length > 0 else { return nil }
        let fmt = f.processingFormat
        let sr = fmt.sampleRate
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        do { try f.read(into: buf) } catch { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wav-" + UUID().uuidString + ".wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        guard let out = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) else { return nil }
        func silence(_ secs: Double) -> AVAudioPCMBuffer? {
            let n = AVAudioFrameCount(sr * secs)
            guard let b = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: n), let d = b.floatChannelData else { return nil }
            b.frameLength = n
            for ch in 0..<Int(out.processingFormat.channelCount) { memset(d[ch], 0, Int(n) * MemoryLayout<Float>.size) }
            return b
        }
        do {
            if let s1 = silence(0.5) { try out.write(from: s1) }
            try out.write(from: buf)
            if let s2 = silence(0.3) { try out.write(from: s2) }
        } catch { try? FileManager.default.removeItem(at: url); return nil }
        return url
    }

    func cancelTurn() {
        guard !cancelled, !currentTurn.isEmpty else { return }
        cancelled = true
        canCancel = false
        replyText = ""
        status = "בוטל"
        let t = currentTurn
        let sl = slack
        Task { _ = try? await sl.call("chat.postMessage", ["channel": sl.channelId, "text": "CANCEL: " + t]) }
    }

    private func waitForReply(since: Double) async {
        let start = Date()
        while running && !cancelled && !Task.isCancelled && Date().timeIntervalSince(start) < 75 {
            do {
                let found = try await slack.findReply(since: since, ignoring: seenReplies)
                if !slack.lastHeard.isEmpty { heardText = slack.lastHeard }
                if cancelled { if let r = found { seenReplies.insert(r.ts) }; return }
                if let r = found {
                    seenReplies.insert(r.ts)
                    var shown = r.text
                    if shown.hasPrefix("REPLY"), let rg = shown.range(of: ":") { shown = String(shown[rg.upperBound...]) }
                    replyText = shown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let f = r.fileURL {
                        status = "משמיע תשובה"
                        do {
                            let local = try await slack.download(f, ext: r.ext)
                            setupSession()
                            await playFile(local)
                            try? FileManager.default.removeItem(at: local)
                        } catch {
                            status = "שגיאת הורדה: " + error.localizedDescription
                        }
                        return
                    } else {
                        // Text-only post: caption only, never spoken with the system voice. Keep waiting for the audio.
                        status = "מחכה לתשובה"
                    }
                }
            } catch {
                // keep polling
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if running && !cancelled { await say("אין תשובה") }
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

    private var stateColor: Color {
        if core.needLogin { return .orange }
        if !core.running { return .gray }
        if core.status.hasPrefix("משמיע") { return .blue }
        if core.status.hasPrefix("שגיאה") || core.status.hasPrefix("שגיאת") { return .red }
        return .green
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.06, green: 0.09, blue: 0.18), Color(red: 0.02, green: 0.03, blue: 0.07)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer().frame(height: 8)
                ZStack {
                    Circle().fill(stateColor.opacity(0.18)).frame(width: 150, height: 150)
                    Circle().fill(stateColor.opacity(0.35)).frame(width: 118, height: 118)
                    Image(systemName: core.status.hasPrefix("משמיע") ? "speaker.wave.2.fill" : "mic.fill")
                        .font(.system(size: 46))
                        .foregroundColor(.white)
                }
                Text("Voice")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(.white)
                Text(core.status)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(stateColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal)
                ScrollView {
                    VStack(spacing: 12) {
                        if !core.heardText.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("שמעתי").font(.caption).foregroundColor(.white.opacity(0.6))
                                Text(core.heardText).font(.title3).foregroundColor(.white).multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color.white.opacity(0.12))
                            .cornerRadius(18)
                        }
                        if core.canCancel {
                            Button(action: { core.cancelTurn() }) {
                                Text("ביטול").font(.headline).foregroundColor(.white)
                                    .padding(.horizontal, 28).padding(.vertical, 10)
                                    .background(Color.red.opacity(0.85)).cornerRadius(20)
                            }
                        }
                        if !core.replyText.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("תשובה").font(.caption).foregroundColor(.white.opacity(0.8))
                                Text(core.replyText).font(.title3).foregroundColor(.white).multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color.blue.opacity(0.55))
                            .cornerRadius(18)
                        }
                    }
                    .padding(.horizontal)
                }
                Spacer(minLength: 0)
                if core.needLogin {
                    Button(action: { core.showLogin = true }) {
                        Text("התחברות לסלאק").font(.title2).bold().foregroundColor(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                            .background(Color.orange).cornerRadius(30)
                    }.padding(.horizontal, 30)
                } else if core.running {
                    HStack(spacing: 44) {
                        VStack(spacing: 4) {
                            Button(action: { core.wheelPressed() }) {
                                Image(systemName: core.talkOn ? "stop.fill" : "mic.fill")
                                    .font(.system(size: 34)).foregroundColor(.white)
                                    .frame(width: 92, height: 92)
                                    .background(core.talkOn ? Color.red : Color.blue)
                                    .clipShape(Circle())
                            }
                            Text(core.talkOn ? "סיום" : "לחץ לדבר")
                                .font(.footnote).foregroundColor(.white.opacity(0.7))
                        }
                        Button(action: { core.stop() }) {
                            Image(systemName: "phone.down.fill").font(.system(size: 30)).foregroundColor(.white)
                                .frame(width: 76, height: 76).background(Color.red.opacity(0.85)).clipShape(Circle())
                        }
                    }
                } else {
                    Button(action: { core.start() }) {
                        Image(systemName: "phone.fill").font(.system(size: 30)).foregroundColor(.white)
                            .frame(width: 76, height: 76).background(Color.green).clipShape(Circle())
                    }
                }
                Button("התחברות מחדש") { core.showLogin = true }
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.5))
                    .padding(.bottom, 6)
            }
            .padding()
        }
        .environment(\.layoutDirection, .rightToLeft)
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
