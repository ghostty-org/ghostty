import AppKit
import QuartzCore

extension Ghostty {
    /// Direct-touch support for a terminal surface (a Mac with a touch display, or Sidecar).
    ///
    /// The surface keeps its mouse responder methods for the mouse and trackpad. Every
    /// recognizer here accepts direct touch only (`buttonMask = 0`). Because the surface now has
    /// touch recognizers of its own, AppKit no longer emulates mouse clicks and drags for touches
    /// on it, so each touch interaction is mapped to terminal input explicitly:
    ///
    /// - Tap: a left click at the touch point. A tap on an unfocused split only focuses it,
    ///   matching a mouse click.
    /// - Swipe with one or two fingers: scrolls through the same path as the trackpad, so scrollback, alternate-screen
    ///   programs and mouse reporting behave as they do with a trackpad. Momentum continues
    ///   after the finger lifts; a touch on coasting content stops it.
    /// - Press and hold, then drag: a left-button drag (text selection).
    /// - Press and hold without moving: the context menu.
    @available(macOS 27.0, *)
    @MainActor
    final class SurfaceTouchHandler: NSObject, NSGestureRecognizerDelegate {
        // Where each number comes from. AppKit doesn't publish NSScrollView's touch momentum
        // or press timings, so these use the public defaults of Apple's touch frameworks,
        // read from the system at runtime, plus Apple's touch guidance for direct touch on
        // the Mac. NSPressGestureRecognizer's own defaults (0.25 s, 5 pt) are tuned for a
        // mouse pointer, which is far more precise than a fingertip, so they aren't used.

        /// How long a finger must rest before a drag selects instead of scrolling.
        /// 0.325 s is Apple's touch guidance for "hold, then drag" on a surface that also
        /// scrolls: shorter than a long press (UILongPressGestureRecognizer defaults to
        /// 0.5 s) so selecting doesn't feel sluggish, long enough that a quick swipe still
        /// scrolls instead of selecting.
        private static let holdDuration: TimeInterval = 0.325
        /// Movement allowed during the hold. Past this the hold fails and the swipe scrolls.
        /// 10 pt matches UILongPressGestureRecognizer's default `allowableMovement`, the
        /// tolerance touch users are used to for a finger resting in place.
        private static let holdTolerance: CGFloat = 10
        /// Movement after the hold before the selection starts. Same 10 pt as the hold
        /// tolerance, so a still finger doesn't start a selection through jitter.
        private static let dragThreshold: CGFloat = 10
        /// Total time from touch-down until the context menu opens if the finger stays still.
        /// 0.725 s is Apple's touch guidance for a menu long press: clearly longer than the
        /// 0.325 s hold, so a hold-then-drag selects before the menu would appear.
        private static let menuDelay: TimeInterval = 0.725
        /// Fraction of momentum velocity kept per millisecond. 0.998 is
        /// UIScrollView.DecelerationRate.normal, the default for every UIScrollView (read at
        /// runtime: normal = 0.998, fast = 0.99). NSScrollView has no public equivalent, and
        /// AppKit's touch scrolling shares the platform's gesture model, so this is the closest
        /// public match for how native scroll views coast after a flick.
        ///
        /// Measured on an iPad simulator (iOS 27.2) by sampling a UIScrollView's contentOffset
        /// every frame after real flicks of 1565-5095 pt/s: fitting ln(velocity) over time gives
        /// 0.99798-0.99800 per ms, so a native coast is a pure exponential decay at this rate,
        /// the same curve `stepMomentum` follows.
        private static let decelerationRate: Double = 0.998
        /// Momentum doesn't start below this release speed, in points per second. Not a
        /// public system value: below about 20 pt/s a lift is a deliberate stop rather than a
        /// flick, and the coast would only add about 10 pt of drift.
        private static let momentumMinimumVelocity: CGFloat = 20
        /// Momentum ends once its speed drops below this, in points per second. Not public API,
        /// so it was measured: in the same iPad simulator runs, UIScrollView stopped when the
        /// decay curve reached 10.5-10.8 pt/s, i.e. a threshold of 0.01 pt/ms. Its reported
        /// target distance matches too: (v0 - 10 pt/s) / (1000 * ln(1 / 0.998)) = 2540 pt for a
        /// 5095 pt/s flick, exactly what UIKit predicted. At this speed content moves about
        /// 0.17 pt per 60 Hz frame, so the stop is invisible.
        private static let momentumStopVelocity: CGFloat = 10
        /// Release velocity is ignored if the finger stopped moving longer ago than this.
        /// 0.1 s is Apple's touch guidance for stale velocity: a finger that pauses before
        /// lifting means "stop here", not "flick".
        private static let staleVelocityInterval: TimeInterval = 0.1

        private weak var view: SurfaceView?

        private let tap: NSClickGestureRecognizer
        private let scrollPan: NSPanGestureRecognizer
        private let hold: NSPressGestureRecognizer

        // Scrolling state
        private var lastTranslation: CGPoint = .zero
        private var lastMoveTime: TimeInterval = 0
        private var momentumLink: CADisplayLink?
        /// Release velocity, in points per second, that the momentum curve starts from.
        private var momentumInitialVelocity: CGPoint = .zero
        private var momentumStartTime: CFTimeInterval = 0
        /// Distance already sent along the momentum curve.
        private var momentumSentOffset: CGPoint = .zero
        private var momentumPhase: Input.Momentum = .began

        /// The identity of the touch most recently offered to our recognizers, so
        /// per-touch state is set up once per touch.
        private var currentTouchIdentity: NSObject?
        /// True if the current touch landed on coasting content. That touch only stops the
        /// motion; it does not click.
        private var touchCaughtMomentum = false

        // Hold state
        private enum HoldPhase {
            case idle
            /// The hold completed; waiting to see if the finger moves (select) or stays (menu).
            case armed(start: NSPoint)
            case selecting
            case showingMenu
        }
        private var holdPhase: HoldPhase = .idle
        private var menuTimer: Timer?

        init(view: SurfaceView) {
            self.view = view
            tap = NSClickGestureRecognizer()
            scrollPan = NSPanGestureRecognizer()
            hold = NSPressGestureRecognizer()
            super.init()

            tap.target = self
            tap.action = #selector(handleTap(_:))
            tap.numberOfClicksRequired = 1
            Self.configureTouchOnly(tap)

            scrollPan.target = self
            scrollPan.action = #selector(handleScrollPan(_:))
            scrollPan.minimumNumberOfTouches = 1
            // One- or two-finger swipes scroll, as in Terminal.app. Capped at two so
            // three- and four-finger system gestures aren't claimed.
            scrollPan.maximumNumberOfTouches = 2
            Self.configureTouchOnly(scrollPan)

            hold.target = self
            hold.action = #selector(handleHold(_:))
            hold.minimumPressDuration = Self.holdDuration
            hold.allowableMovement = Self.holdTolerance
            Self.configureTouchOnly(hold)

            for recognizer in [tap, scrollPan, hold] as [NSGestureRecognizer] {
                recognizer.delegate = self
                view.addGestureRecognizer(recognizer)
            }
        }

        isolated deinit {
            momentumLink?.invalidate()
            menuTimer?.invalidate()
        }

        private static func configureTouchOnly(_ recognizer: NSGestureRecognizer) {
            recognizer.allowedTouchTypes = .direct
            // Mouse and trackpad clicks keep going to the responder methods.
            switch recognizer {
            case let click as NSClickGestureRecognizer: click.buttonMask = 0x0
            case let pan as NSPanGestureRecognizer: pan.buttonMask = 0x0
            case let press as NSPressGestureRecognizer: press.buttonMask = 0x0
            default: break
            }
            // Never hold back the mouse events the surface relies on.
            recognizer.delaysPrimaryMouseButtonEvents = false
        }

        // MARK: NSGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
            // All three recognizers are offered the same touch; set up per-touch state once.
            let identity = touch.identity as? NSObject
            if identity == nil || identity != currentTouchIdentity {
                currentTouchIdentity = identity
                // Catch coasting content at touch-down, not when a pan begins, so it does not
                // drift under the finger.
                touchCaughtMomentum = momentumLink != nil
                stopMomentum()
            }
            return true
        }

        // MARK: Tap

        @objc private func handleTap(_ sender: NSClickGestureRecognizer) {
            guard sender.state == .ended, let view else { return }

            // A tap that stopped coasting content does nothing else.
            if touchCaughtMomentum {
                touchCaughtMomentum = false
                return
            }

            let point = sender.location(in: view)
            let mods = Input.Mods(nsFlags: sender.modifierFlags)
            let focusOnly = view.transferFocusForTouch()
            sendPos(point, mods: mods)
            guard !focusOnly else { return }
            sendLeftButton(.press, mods: mods)
            sendLeftButton(.release, mods: mods)
        }

        // MARK: Scrolling

        @objc private func handleScrollPan(_ sender: NSPanGestureRecognizer) {
            guard let view else { return }
            switch sender.state {
            case .began:
                lastTranslation = .zero
                fallthrough

            case .changed:
                let translation = sender.translation(in: view)
                let dx = translation.x - lastTranslation.x
                let dy = translation.y - lastTranslation.y
                lastTranslation = translation
                lastMoveTime = ProcessInfo.processInfo.systemUptime
                // Report the finger as the pointer position first. With mouse reporting on,
                // wheel reports are sent at the last reported position, and are dropped when
                // that position is outside the viewport. After a touch, it's usually wherever
                // the real pointer last was, or -1,-1 if the pointer left the surface. This also
                // matches Terminal.app, which reports touch swipes as wheel events at the finger.
                sendPos(sender.location(in: view), mods: Input.Mods(nsFlags: sender.modifierFlags))
                // Content follows the finger. The view is not flipped, so a finger moving down
                // has a negative y translation; the scroll path expects positive y for that,
                // the same as a natural trackpad scroll.
                scroll(dx: dx, dy: -dy, momentum: .none)

            case .ended:
                let stale = ProcessInfo.processInfo.systemUptime - lastMoveTime > Self.staleVelocityInterval
                let velocity = stale ? .zero : sender.velocity(in: view)
                startMomentum(velocity: CGPoint(x: velocity.x, y: -velocity.y))
                touchCaughtMomentum = false

            case .cancelled, .failed:
                touchCaughtMomentum = false

            default:
                break
            }
        }

        private func scroll(dx: CGFloat, dy: CGFloat, momentum: Input.Momentum) {
            guard let surfaceModel = view?.surfaceModel else { return }
            // Pixel deltas, like a trackpad. Unlike the trackpad path there is no speed
            // multiplier, so the content tracks the finger one to one.
            surfaceModel.sendMouseScroll(.init(
                x: dx,
                y: dy,
                mods: .init(precision: true, momentum: momentum)))
        }

        private func startMomentum(velocity: CGPoint) {
            stopMomentum()
            guard let view, hypot(velocity.x, velocity.y) >= Self.momentumMinimumVelocity else { return }
            momentumInitialVelocity = velocity
            momentumStartTime = CACurrentMediaTime()
            momentumSentOffset = .zero
            momentumPhase = .began

            // Driven by the display, not a fixed-interval timer, so each step lands on a frame
            // and uses the real elapsed time.
            let link = view.displayLink(target: self, selector: #selector(stepMomentum(_:)))
            // Common modes, so momentum keeps running while a finger is down or a menu tracks.
            link.add(to: .main, forMode: .common)
            momentumLink = link
        }

        /// Advances the momentum scroll along an exponential decay curve, like native scroll
        /// views: velocity v(t) = v0 * r^(1000t), so distance d(t) = v0 * (r^(1000t) - 1) / k,
        /// with r the deceleration rate per millisecond and k = 1000 * ln(r).
        @objc private func stepMomentum(_ link: CADisplayLink) {
            guard view != nil else {
                stopMomentum()
                return
            }

            let k = 1000 * log(Self.decelerationRate)
            let t = max(0, link.targetTimestamp - momentumStartTime)
            let decay = exp(k * t)
            let v0 = momentumInitialVelocity
            let offset = CGPoint(
                x: v0.x * (decay - 1) / k,
                y: v0.y * (decay - 1) / k)

            scroll(
                dx: offset.x - momentumSentOffset.x,
                dy: offset.y - momentumSentOffset.y,
                momentum: momentumPhase)
            momentumSentOffset = offset
            momentumPhase = .changed

            if hypot(v0.x, v0.y) * decay < Self.momentumStopVelocity {
                stopMomentum()
            }
        }

        private func stopMomentum() {
            guard let link = momentumLink else { return }
            link.invalidate()
            momentumLink = nil
            scroll(dx: 0, dy: 0, momentum: .ended)
        }

        // MARK: Hold: selection or context menu

        @objc private func handleHold(_ sender: NSPressGestureRecognizer) {
            guard let view else { return }
            let point = sender.location(in: view)
            let mods = Input.Mods(nsFlags: sender.modifierFlags)

            switch sender.state {
            case .began:
                // Don't fail the press when the finger moves after the hold; that movement is
                // the selection drag.
                sender.allowableMovement = .greatestFiniteMagnitude
                touchCaughtMomentum = false
                // Selection and menu actions target this split, so focus it. Unlike a tap, a
                // deliberate hold still reaches the terminal on an unfocused split.
                _ = view.transferFocusForTouch()
                holdPhase = .armed(start: point)
                scheduleMenu(for: sender, at: point)

            case .changed:
                switch holdPhase {
                case .armed(let start):
                    guard hypot(point.x - start.x, point.y - start.y) > Self.dragThreshold else { return }
                    cancelMenuTimer()
                    holdPhase = .selecting
                    sendPos(start, mods: mods)
                    sendLeftButton(.press, mods: mods)
                    sendPos(point, mods: mods)
                case .selecting:
                    sendPos(point, mods: mods)
                case .idle, .showingMenu:
                    break
                }

            case .ended:
                switch holdPhase {
                case .armed(let start):
                    // Lifted after the hold without moving and before the menu: a click.
                    sendPos(start, mods: mods)
                    sendLeftButton(.press, mods: mods)
                    sendLeftButton(.release, mods: mods)
                case .selecting:
                    sendPos(point, mods: mods)
                    sendLeftButton(.release, mods: mods)
                case .idle, .showingMenu:
                    break
                }
                resetHold(sender)

            case .cancelled, .failed:
                // Never leave the terminal with the left button held down.
                if case .selecting = holdPhase {
                    sendLeftButton(.release, mods: mods)
                }
                resetHold(sender)

            default:
                break
            }
        }

        private func scheduleMenu(for recognizer: NSPressGestureRecognizer, at point: NSPoint) {
            cancelMenuTimer()
            let delay = max(0, Self.menuDelay - Self.holdDuration)
            // Added to the main run loop below, so the block runs on the main thread.
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self, weak recognizer] _ in
                MainActor.assumeIsolated {
                    guard let self, let recognizer, case .armed = self.holdPhase else { return }
                    self.holdPhase = .showingMenu
                    // A menu takes over the touch: end the gesture before showing it so no
                    // recognizer stays active underneath the menu.
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                    DispatchQueue.main.async { [weak self] in
                        self?.view?.showContextMenuForTouch(at: point)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            menuTimer = timer
        }

        private func cancelMenuTimer() {
            menuTimer?.invalidate()
            menuTimer = nil
        }

        private func resetHold(_ recognizer: NSPressGestureRecognizer) {
            cancelMenuTimer()
            holdPhase = .idle
            recognizer.allowableMovement = Self.holdTolerance
        }

        // MARK: Terminal input

        private func sendPos(_ point: NSPoint, mods: Input.Mods) {
            guard let view, let surfaceModel = view.surfaceModel else { return }
            // Ghostty's origin is the top left; the view's is the bottom left.
            surfaceModel.sendMousePos(.init(x: point.x, y: view.frame.height - point.y, mods: mods))
        }

        private func sendLeftButton(_ action: Input.MouseState, mods: Input.Mods) {
            view?.surfaceModel?.sendMouseButton(.init(action: action, button: .left, mods: mods))
        }
    }
}
