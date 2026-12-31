import AppKit
import AVFoundation
import Speech
import WebKit

/// The microphone button on a review card: you speak, and the words go into the card's feedback
/// box as you say them. A second click stops; Enter (send) stops too.
///
/// Speech recognition in Switchboard itself (SFSpeechRecognizer on the microphone, on this Mac
/// when it can), not macOS dictation. The button used to send `startDictation:` to the review
/// page: AppKit then started dictation (HIToolbox TSMProcessIronwoodSessionAction) with no text
/// input document active, because the page got the keyboard in the same moment and outside an
/// event, and HIToolbox read through that missing document and took the app down (Calvin,
/// 2026-12-30: "I hit the microphone button on one of the tasks or items inside the session
/// cards, and it just died."). Nothing here goes through the text input system.
///
/// macOS asks once for Speech Recognition and once for the Microphone, at the first use. A test
/// copy (SWITCHBOARD_QUIET) never asks: without the permission it says so above the list.
@MainActor
final class SBReviewDictation: NSObject {
    static let shared = SBReviewDictation()

    /// The item you dictate into now.
    private(set) var id: String?
    /// Starting (asking for permission, opening the microphone): the button waits.
    private(set) var busy = false
    /// Why the last start did not work (shown above the list until the next try).
    private(set) var problem: String?

    private weak var web: WKWebView?
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private let tap = TapTarget()
    private var observer: NSObjectProtocol?
    /// Silence: dictation stops by itself after this long with no new words, and after `longest`
    /// in all, so a forgotten microphone does not stay on.
    private var quiet: Timer?
    private var cap: Timer?
    static let quietAfter: TimeInterval = 45
    static let longest: TimeInterval = 10 * 60
    /// Counts starts and segments, so a late result of an old one is dropped.
    private var serial = 0

    /// What the microphone buttons show ("dict" in SBReviewList.pageJSON).
    var pageState: [String: Any] {
        var o: [String: Any] = ["busy": busy]
        if let id { o["id"] = id }
        if let problem { o["problem"] = problem }
        return o
    }

    // MARK: Start and stop

    /// The microphone button: start dictating into this item's box, or stop. Dictation into
    /// another item stops first (its words stay in its box).
    func toggle(_ itemID: String, web: WKWebView) {
        guard !busy else { return }
        if let cur = id {
            stop(keep: true)
            if cur == itemID { return }
        }
        start(itemID, web: web)
    }

    /// The box sends (Enter): stop at once, and drop words that come after.
    func stopForSend(_ itemID: String) {
        guard id == itemID else { return }
        stop(keep: false)
    }

    private func changed() { SBReviewList.shared.pushAll() }

    private func fail(_ why: String) {
        problem = why
        busy = false
        teardown()
        if id != nil { call("stop", "") }
        serial += 1
        id = nil
        changed()
    }

    private func start(_ itemID: String, web: WKWebView) {
        problem = nil
        busy = true
        id = itemID
        self.web = web
        serial += 1
        let mine = serial
        changed()
        Task { await self.begin(itemID, mine) }
    }

    private func begin(_ itemID: String, _ mine: Int) async {
        // Without the reasons in Info.plist, asking would end the app: say so instead.
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSSpeechRecognitionUsageDescription"] != nil, info["NSMicrophoneUsageDescription"] != nil else {
            fail("This Switchboard build cannot use speech recognition.")
            return
        }
        var speech = SFSpeechRecognizer.authorizationStatus()
        if speech == .notDetermined, !SBPaths.quiet { speech = await Self.askSpeech() }
        guard mine == serial else { return }
        guard speech == .authorized else {
            fail("Switchboard may not use speech recognition. Allow it in System Settings → Privacy & Security → Speech Recognition, then try again.")
            return
        }
        var mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic == .notDetermined, !SBPaths.quiet {
            mic = await AVCaptureDevice.requestAccess(for: .audio) ? .authorized : .denied
        }
        guard mine == serial else { return }
        guard mic == .authorized else {
            fail("Switchboard may not use the microphone. Allow it in System Settings → Privacy & Security → Microphone, then try again.")
            return
        }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            fail("No microphone is connected.")
            return
        }
        guard let rec = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable else {
            fail("Speech recognition is not available now.")
            return
        }
        rec.queue = .main
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let format = input.outputFormat(forBus: 0)
        // A microphone with no channels (it went away) would make the tap throw.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            fail("The microphone gives no sound.")
            return
        }
        recognizer = rec
        engine = eng
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: Self.tapBlock(tap))
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main) { [weak self] _ in
            // The microphone changed (unplugged, another one chosen): keep what was said.
            MainActor.assumeIsolated { self?.stop(keep: true) }
        }
        eng.prepare()
        do {
            try eng.start()
        } catch {
            fail("The microphone did not start: \(error.localizedDescription)")
            return
        }
        guard mine == serial else { teardown(); return }
        busy = false
        call("start", "")
        segment()
        cap = Timer.scheduledTimer(withTimeInterval: Self.longest, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(keep: true) }
        }
        heard()
        changed()
    }

    /// One stretch of speech: a new request on the open microphone. After a pause the recognizer
    /// ends a stretch (its words are final); the next one starts at once.
    private func segment() {
        guard let rec = recognizer, id != nil else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        if #available(macOS 13.0, *) { req.addsPunctuation = true }
        tap.set(req)
        serial += 1
        let mine = serial
        segmentSince = Date()
        task = rec.recognitionTask(with: req, resultHandler: Self.resultHandler { [weak self] text, final, failed in
            MainActor.assumeIsolated { self?.result(mine, text, final, failed) }
        })
    }

    private var segmentSince = Date()
    /// A stopped stretch whose last words may still come: its serial, item and recognizer.
    private var finishing: (serial: Int, item: String, recognizer: SFSpeechRecognizer?)?

    private func result(_ mine: Int, _ text: String?, _ final: Bool, _ failed: Bool) {
        if let f = finishing, f.serial == mine {
            if let text, !text.isEmpty { call(final ? "final" : "partial", text, id: f.item) }
            if final || failed { finishing = nil; call("stop", "", id: f.item) }
            return
        }
        guard mine == serial, id != nil else { return }
        if let text, !text.isEmpty {
            call(final ? "final" : "partial", text)
            heard()
        }
        guard final || failed else { return }
        task = nil
        // A recognizer that fails at once, again and again: stop, and say so.
        if failed, (text ?? "").isEmpty, Date().timeIntervalSince(segmentSince) < 1 {
            fail("Speech recognition stopped. Try again.")
            return
        }
        // The stretch ended: listen on with a new one.
        segment()
    }

    /// New words: the silence clock starts again.
    private func heard() {
        quiet?.invalidate()
        quiet = Timer.scheduledTimer(withTimeInterval: Self.quietAfter, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(keep: true) }
        }
    }

    /// Stop. `keep`: the last words still come into the box; else they are dropped (the box sent).
    private func stop(keep: Bool) {
        guard let itemID = id else { return }
        let last = task, lastSerial = serial
        task = nil
        serial += 1   // results of the running stretch now go only through `finishing`
        if keep, let last {
            // The recognizer's last result comes within a moment; wait at most 1.5 s for it.
            finishing = (lastSerial, itemID, recognizer)
            tap.finish()
            last.finish()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let f = self.finishing, f.serial == lastSerial else { return }
                self.finishing = nil
                self.call("stop", "", id: f.item)
            }
        } else {
            last?.cancel()
            call("stop", "", id: itemID)
        }
        teardown()
        id = nil
        busy = false
        changed()
    }

    /// The microphone and the recognizer close.
    private func teardown() {
        quiet?.invalidate(); quiet = nil
        cap?.invalidate(); cap = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        tap.set(nil)
        if let eng = engine {
            eng.stop()
            eng.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        task?.cancel()
        task = nil
        recognizer = nil
    }

    /// Tell the page: SBR.dictate(id, phase, text). Phases: start (the box's text so far stays),
    /// partial (the words of this stretch so far), final (this stretch is done), stop.
    private func call(_ phase: String, _ text: String, id itemID: String? = nil) {
        guard let web, let itemID = itemID ?? id,
              let d = try? JSONSerialization.data(withJSONObject: [itemID, phase, text]) else { return }
        web.evaluateJavaScript("(a => window.SBR && SBR.dictate && SBR.dictate(a[0], a[1], a[2]))(\(String(decoding: d, as: UTF8.self)))")
    }

    // MARK: Off the main thread

    /// The request the microphone's sound goes to now. The tap runs on the audio thread.
    private final class TapTarget: @unchecked Sendable {
        private let lock = NSLock()
        private var req: SFSpeechAudioBufferRecognitionRequest?
        func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); req = r; lock.unlock() }
        func finish() { lock.lock(); let r = req; req = nil; lock.unlock(); r?.endAudio() }
        func append(_ b: AVAudioPCMBuffer) { lock.lock(); let r = req; lock.unlock(); r?.append(b) }
    }

    private nonisolated static func tapBlock(_ target: TapTarget) -> AVAudioNodeTapBlock {
        { buffer, _ in target.append(buffer) }
    }

    private nonisolated static func resultHandler(_ to: @escaping (String?, Bool, Bool) -> Void) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            DispatchQueue.main.async { to(text, final, error != nil) }
        }
    }

    private nonisolated static func askSpeech() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
    }
}
