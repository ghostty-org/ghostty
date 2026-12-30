import AppKit
import AVFoundation
import ScreenCaptureKit
import WebKit

/// A screen recording of the browser only, with your voice, for feedback on a review item: the
/// record button on an item starts it, a second click stops it and sends it to the item's session
/// (SBReviewList.sendFeedback). ScreenCaptureKit records Switchboard's window cut to the browser's
/// page, with the microphone first in your list that is connected (Studio Display when docked, the
/// MacBook's own when not). Needs macOS 15 (a recording file with the microphone in it).
///
/// macOS asks once for Screen Recording and once for the Microphone, at the first recording. A
/// test copy (SWITCHBOARD_QUIET) never asks: without the permission it says so on the button.
@MainActor
final class SBReviewRecorder: NSObject {
    static let shared = SBReviewRecorder()

    /// The item being recorded, and since when (seconds since 1970).
    private(set) var id: String?
    private(set) var since: Double?
    /// Starting or finishing the file: the buttons wait.
    private(set) var busy = false
    /// Why the last start did not work (shown on the record buttons until the next try).
    private(set) var problem: String?
    /// The microphone this recording uses (its name), or nil without sound.
    private(set) var micName: String?

    private var stream: AnyObject?      // SCStream (macOS 15)
    private var output: AnyObject?      // SCRecordingOutput
    private var file: URL?
    private var finished: CheckedContinuation<Void, Never>?
    private var cap: Timer?
    /// A recording stops by itself after this long, so a forgotten one does not fill the disk.
    static let longest: TimeInterval = 20 * 60

    // MARK: The microphone list

    static let micsKey = "sessions.review.mics"
    /// Your order: the first name in it that a connected microphone's name contains is used.
    static let defaultMics = ["Studio Display", "MacBook Pro Microphone"]

    var micOrder: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.micsKey) ?? Self.defaultMics }
        set {
            let clean = newValue.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var seen = Set<String>()
            UserDefaults.standard.set(clean.filter { seen.insert($0.lowercased()).inserted }, forKey: Self.micsKey)
        }
    }

    /// The microphones connected now. Listing them needs no permission and asks for none.
    static func connectedMics() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) { types = [.microphone, .external] } else { types = [.builtInMicrophone, .externalUnknown] }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices
    }

    /// The microphone to use: the first in your list that is connected, else the system's default.
    func chosenMic() -> AVCaptureDevice? {
        let mics = Self.connectedMics()
        for want in micOrder {
            if let d = mics.first(where: { $0.localizedName.localizedCaseInsensitiveContains(want) }) { return d }
        }
        return AVCaptureDevice.default(for: .audio) ?? mics.first
    }

    // MARK: For the pages

    /// What the record buttons show ("rec" in SBReviewList.pageJSON).
    var pageState: [String: Any] {
        var o: [String: Any] = ["busy": busy]
        if let id { o["id"] = id }
        if let since { o["since"] = since }
        if let problem { o["problem"] = problem }
        if let micName { o["mic"] = micName }
        return o
    }

    /// The microphone list for its settings ("mics" in SBReviewList.pageJSON).
    var micState: [String: Any] {
        ["order": micOrder, "connected": Self.connectedMics().map(\.localizedName),
         "using": chosenMic()?.localizedName ?? ""]
    }

    // MARK: Start and stop

    /// The record button: start recording for this item, or stop and send (with what is typed in
    /// its box). A recording of another item stops first (and goes to that item).
    func toggle(_ itemID: String, text: String, web: WKWebView) {
        guard !busy else { return }
        if let cur = id {
            stop(sendText: cur == itemID ? text : "", web: web)
        } else {
            start(itemID)
        }
    }

    private func changed() { SBReviewList.shared.pushAll() }

    private func fail(_ why: String) {
        problem = why
        busy = false
        changed()
    }

    private func start(_ itemID: String) {
        guard #available(macOS 15.0, *) else { fail("Recording needs macOS 15 or later."); return }
        problem = nil
        busy = true
        changed()
        Task { await self.begin(itemID) }
    }

    /// The browser's page that shows now: the session in front's browser (in its own window when
    /// popped out), and its window.
    private func browserView() -> (NSView, NSWindow)? {
        let windows = [NSApp.keyWindow, NSApp.mainWindow, SessionsAPI.mainWindow()].compactMap { $0 }
        for w in windows {
            guard let c = w.windowController as? TerminalController,
                  let b = SessionsDocPanes.shared.browsers[c.sessionsWorkspace], b.isOpen, !b.hidden,
                  let v = b.front?.currentView, let vw = v.window, !v.isHiddenOrHasHiddenAncestor,
                  v.bounds.width > 80, v.bounds.height > 80 else { continue }
            return (v, vw)
        }
        return nil
    }

    @available(macOS 15.0, *)
    private func begin(_ itemID: String) async {
        // Permission, without a prompt on a test copy.
        if !CGPreflightScreenCaptureAccess() {
            if SBPaths.quiet || !CGRequestScreenCaptureAccess() {
                fail("Switchboard may not record the screen. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording, then try again.")
                return
            }
        }
        var micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if !micOK, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, !SBPaths.quiet {
            micOK = await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard let (view, window) = browserView() else {
            fail("Open the page in the browser first: the recording shows only the browser.")
            return
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            fail("The screen could not be recorded: \(error.localizedDescription)")
            return
        }
        guard let scw = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            fail("The browser's window is not on screen.")
            return
        }
        // The browser's page in the window (points, from the window's top left).
        let r = view.convert(view.bounds, to: nil)
        let rect = CGRect(x: r.minX, y: window.frame.height - r.maxY, width: r.width, height: r.height).integral
        let scale = window.backingScaleFactor
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = rect
        cfg.width = Int(rect.width * scale) / 2 * 2
        cfg.height = Int(rect.height * scale) / 2 * 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.showsCursor = true
        cfg.queueDepth = 6
        let mic = micOK ? chosenMic() : nil
        if let mic {
            cfg.captureMicrophone = true
            cfg.microphoneCaptureDeviceID = mic.uniqueID
        }
        let dir = URL(fileURLWithPath: SBPaths.data).appendingPathComponent("review/videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(itemID)-\(Int(Date().timeIntervalSince1970 * 1000)).mp4")
        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = .mp4
        rc.videoCodecType = .h264
        let out = SCRecordingOutput(configuration: rc, delegate: self)
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: scw), configuration: cfg, delegate: self)
        do {
            try s.addRecordingOutput(out)
            try await s.startCapture()
        } catch {
            fail("The recording did not start: \(error.localizedDescription)")
            return
        }
        stream = s; output = out; file = url
        id = itemID; since = Date().timeIntervalSince1970
        micName = mic?.localizedName
        problem = micOK ? nil : "Recording without sound: Switchboard may not use the microphone (System Settings → Privacy & Security → Microphone)."
        busy = false
        cap = Timer.scheduledTimer(withTimeInterval: Self.longest, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(sendText: "", web: nil) }
        }
        changed()
    }

    /// Stop, finish the file, and send it with the text to the item's session.
    private func stop(sendText: String, web: WKWebView?) {
        guard let itemID = id else { return }
        busy = true
        cap?.invalidate(); cap = nil
        changed()
        Task { @MainActor in
            let url = await self.finish()
            self.id = nil; self.since = nil; self.micName = nil
            guard let url, FileManager.default.fileExists(atPath: url.path) else {
                self.fail("The recording could not be saved.")
                return
            }
            let r = await SBReviewList.shared.sendFeedback(itemID, text: sendText, video: url.path)
            self.busy = false
            if let web { SBReviewPane.sent(web, itemID, r.ok, r.message) }
            self.changed()
        }
    }

    private func finish() async -> URL? {
        guard #available(macOS 15.0, *), let s = stream as? SCStream else { return nil }
        let url = file
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            finished = c
            Task { @MainActor in
                try? await s.stopCapture()
                // The file is done when the output says so; never wait for it longer than 10 s.
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self.resumeFinished()
            }
        }
        stream = nil; output = nil; file = nil
        return url
    }

    fileprivate func resumeFinished() {
        finished?.resume()
        finished = nil
    }

    /// The stream ended by itself (the window closed, permission taken away): keep what is there.
    fileprivate func streamStopped(_ error: Error) {
        guard id != nil, !busy else { return }
        problem = "The recording stopped: \(error.localizedDescription)"
        stop(sendText: "", web: nil)
    }
}

@available(macOS 15.0, *)
extension SBReviewRecorder: SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.resumeFinished() }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.resumeFinished() }
    }
}

extension SBReviewRecorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.streamStopped(error) }
    }
}
