import CoreGraphics
import CoreMedia
import Foundation
import Vision

/// Gestures the app reacts to.
enum HandGesture: String, Sendable {
  /// All five fingertips start bunched together, then spread wide open.
  case spread
  /// Thumb taps the index finger twice in quick succession (other fingers apart).
  case doubleTap
}

/// What the detector saw on the latest frame, for the on-screen debug readout.
struct HandDebugInfo: Sendable {
  var handFound = false
  var tipSpread: Double = 0
  var pinchDistance: Double = 0
  var phase = "no hand"
}

/// Pure state machine over per-frame hand measurements. Separated from Vision so it can be
/// unit-tested and tuned without the glasses.
struct GestureStateMachine {
  struct Thresholds {
    /// Fingertip spread (mean tip distance from the tips' centroid, divided by palm length)
    /// below which the hand counts as "bunched".
    var closedSpread: Double = 0.38
    /// Spread above which the hand counts as "open".
    var openSpread: Double = 0.85
    /// Max time from bunched to open for a spread gesture.
    var spreadWindow: TimeInterval = 0.9
    /// Thumb-index distance (in palm lengths) that counts as touching.
    var pinchClose: Double = 0.22
    /// Thumb-index distance that counts as released.
    var pinchOpen: Double = 0.40
    /// Middle fingertip must be at least this far from the thumb during a tap,
    /// so a bunched hand (the start of a spread) isn't read as a tap.
    var othersApart: Double = 0.45
    /// Max gap between the first tap's release and the second tap's touch.
    var doubleTapGap: TimeInterval = 0.8
    /// Max length of a single tap (touch to release).
    var maxTapDuration: TimeInterval = 0.6
    /// Quiet time after any gesture fires.
    var cooldown: TimeInterval = 1.5

    /// sensitivity 0 = strict, 1 = loose.
    static func forSensitivity(_ s: Double) -> Thresholds {
      var t = Thresholds()
      let k = (s - 0.5)  // -0.5 ... 0.5
      t.closedSpread += 0.12 * k
      t.openSpread -= 0.25 * k
      t.pinchClose += 0.08 * k
      t.spreadWindow += 0.4 * k
      t.doubleTapGap += 0.3 * k
      return t
    }
  }

  struct Measurement {
    var time: TimeInterval
    /// nil when no hand is visible.
    var tipSpread: Double?
    var pinch: Double?
    var middleToThumb: Double?
  }

  var thresholds = Thresholds()

  private var lastClosedTime: TimeInterval?
  private var pinchStart: TimeInterval?
  private var lastTapEnd: TimeInterval?
  private var cooldownUntil: TimeInterval = 0
  private(set) var phase = "no hand"

  mutating func reset() {
    lastClosedTime = nil
    pinchStart = nil
    lastTapEnd = nil
    phase = "no hand"
  }

  mutating func process(_ m: Measurement) -> HandGesture? {
    guard let spread = m.tipSpread else {
      phase = "no hand"
      // Losing the hand for a moment is common mid-gesture (motion blur), so keep timers.
      if let closed = lastClosedTime, m.time - closed > thresholds.spreadWindow { lastClosedTime = nil }
      return nil
    }
    if m.time < cooldownUntil {
      phase = "cooldown"
      return nil
    }

    // --- Five-finger spread ---
    if spread < thresholds.closedSpread {
      lastClosedTime = m.time
      pinchStart = nil  // a bunched hand is never a tap
      phase = "bunched"
      return nil
    }
    if spread > thresholds.openSpread, let closed = lastClosedTime {
      if m.time - closed <= thresholds.spreadWindow {
        fire(at: m.time)
        return .spread
      }
      lastClosedTime = nil
    }

    // --- Thumb-index double tap ---
    if let pinch = m.pinch {
      let othersApart = (m.middleToThumb ?? 0) > thresholds.othersApart
      if pinch < thresholds.pinchClose && othersApart {
        if pinchStart == nil {
          pinchStart = m.time
        }
        phase = "pinch"
      } else if pinch > thresholds.pinchOpen, let start = pinchStart {
        pinchStart = nil
        let duration = m.time - start
        if duration <= thresholds.maxTapDuration {
          if let prev = lastTapEnd, start - prev <= thresholds.doubleTapGap {
            fire(at: m.time)
            return .doubleTap
          }
          lastTapEnd = m.time
          phase = "tap 1"
        }
      } else if pinchStart == nil {
        phase = spread > thresholds.openSpread ? "open" : "hand"
      }
    }
    if let prev = lastTapEnd, m.time - prev > thresholds.doubleTapGap + thresholds.maxTapDuration {
      lastTapEnd = nil
    }
    return nil
  }

  private mutating func fire(at time: TimeInterval) {
    cooldownUntil = time + thresholds.cooldown
    reset()
    phase = "fired"
  }
}

/// Runs Apple Vision hand-pose detection on glasses frames and feeds the state machine.
/// Call `process` from one serial queue only.
final class HandGestureDetector: @unchecked Sendable {
  private let request: VNDetectHumanHandPoseRequest
  private var machine = GestureStateMachine()
  private let minConfidence: Float = 0.25

  init() {
    request = VNDetectHumanHandPoseRequest()
    request.maximumHandCount = 2
  }

  func setSensitivity(_ s: Double) {
    machine.thresholds = .forSensitivity(s)
  }

  /// Returns a gesture if one completed on this frame, plus debug info.
  func process(pixelBuffer: CVPixelBuffer, time: TimeInterval) -> (HandGesture?, HandDebugInfo) {
    // Glasses frames arrive upright (portrait), so no orientation correction.
    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
    let width = Double(CVPixelBufferGetWidth(pixelBuffer))
    let height = Double(CVPixelBufferGetHeight(pixelBuffer))
    return run(handler: handler, width: width, height: height, time: time)
  }

  func process(cgImage: CGImage, time: TimeInterval) -> (HandGesture?, HandDebugInfo) {
    let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
    return run(handler: handler, width: Double(cgImage.width), height: Double(cgImage.height), time: time)
  }

  private func run(handler: VNImageRequestHandler, width: Double, height: Double, time: TimeInterval)
    -> (HandGesture?, HandDebugInfo)
  {
    var info = HandDebugInfo()
    var measurement = GestureStateMachine.Measurement(time: time)
    do {
      try handler.perform([request])
      if let hand = bestHand(request.results ?? []),
        let m = measure(hand, width: width, height: height)
      {
        measurement.tipSpread = m.spread
        measurement.pinch = m.pinch
        measurement.middleToThumb = m.middleToThumb
        info.handFound = true
        info.tipSpread = m.spread
        info.pinchDistance = m.pinch ?? 0
      }
    } catch {
      // Treat a failed frame as "no hand".
    }
    let gesture = machine.process(measurement)
    info.phase = machine.phase
    return (gesture, info)
  }

  /// The largest confidently detected hand (the wearer's own hand is closest, so biggest).
  private func bestHand(_ hands: [VNHumanHandPoseObservation]) -> VNHumanHandPoseObservation? {
    hands.max { a, b in palmSize(a) < palmSize(b) }
  }

  private func palmSize(_ h: VNHumanHandPoseObservation) -> Double {
    guard let w = try? h.recognizedPoint(.wrist), let m = try? h.recognizedPoint(.middleMCP) else { return 0 }
    return hypot(w.location.x - m.location.x, w.location.y - m.location.y)
  }

  private struct HandMetrics {
    let spread: Double
    let pinch: Double?
    let middleToThumb: Double?
  }

  private func measure(_ hand: VNHumanHandPoseObservation, width: Double, height: Double) -> HandMetrics? {
    guard let points = try? hand.recognizedPoints(.all) else { return nil }
    func pt(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
      guard let p = points[name], p.confidence >= minConfidence else { return nil }
      // Vision uses normalized coordinates; scale to pixels so distances are isotropic.
      return CGPoint(x: Double(p.location.x) * width, y: Double(p.location.y) * height)
    }
    func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    // Palm length: wrist to middle knuckle, falling back to index knuckle to little knuckle.
    var palm: Double?
    if let w = pt(.wrist), let m = pt(.middleMCP) { palm = dist(w, m) }
    if palm == nil, let i = pt(.indexMCP), let l = pt(.littleMCP) { palm = dist(i, l) * 1.4 }
    guard let palmLength = palm, palmLength > 4 else { return nil }

    let tips = [pt(.thumbTip), pt(.indexTip), pt(.middleTip), pt(.ringTip), pt(.littleTip)].compactMap { $0 }
    // Bunched fingertips hide each other from behind, so accept 3+ visible tips.
    guard tips.count >= 3 else { return nil }
    let cx = tips.map(\.x).reduce(0, +) / Double(tips.count)
    let cy = tips.map(\.y).reduce(0, +) / Double(tips.count)
    let centroid = CGPoint(x: cx, y: cy)
    let spread = tips.map { dist($0, centroid) }.reduce(0, +) / Double(tips.count) / palmLength

    var pinch: Double?
    var middleToThumb: Double?
    if let t = pt(.thumbTip), let i = pt(.indexTip) {
      pinch = dist(t, i) / palmLength
      if let m = pt(.middleTip) { middleToThumb = dist(t, m) / palmLength }
    }
    return HandMetrics(spread: spread, pinch: pinch, middleToThumb: middleToThumb)
  }
}
