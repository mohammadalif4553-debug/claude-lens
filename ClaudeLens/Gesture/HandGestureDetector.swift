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
  /// Thumb glides along the side of the index finger twice while staying in contact.
  case doubleGlide
  /// Index finger pointing (other fingers curled) and held still for about a second.
  case pointHold
}

/// What the detector saw on the latest frame, for the on-screen debug readout.
struct HandDebugInfo: Sendable {
  var handFound = false
  var tipSpread: Double = 0
  var pinchDistance: Double = 0
  var thumbToIndex: Double = 0
  var thumbAlongIndex: Double = 0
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
    /// Thumb tip within this distance (palm lengths) of the index finger counts as touching it.
    var glideContact: Double = 0.2
    /// Movement along the index finger (0 = knuckle, 1 = tip) that counts as one glide stroke.
    var glideStroke: Double = 0.28
    /// Both glide strokes must happen within this time.
    var glideWindow: TimeInterval = 1.8
    /// How long the point must be held.
    var pointHold: TimeInterval = 1.0
    /// How far (palm lengths) the fingertip may drift while holding the point.
    var pointDrift: Double = 0.45

    /// sensitivity 0 = strict, 1 = loose.
    static func forSensitivity(_ s: Double) -> Thresholds {
      var t = Thresholds()
      let k = (s - 0.5)  // -0.5 ... 0.5
      t.closedSpread += 0.12 * k
      t.openSpread -= 0.25 * k
      t.pinchClose += 0.08 * k
      t.spreadWindow += 0.4 * k
      t.doubleTapGap += 0.3 * k
      t.glideContact += 0.08 * k
      t.glideStroke -= 0.1 * k
      return t
    }
  }

  struct Measurement {
    var time: TimeInterval
    /// nil when no hand is visible.
    var tipSpread: Double?
    var pinch: Double?
    var middleToThumb: Double?
    /// Thumb tip distance to the index finger (any point along it), palm lengths.
    var thumbToIndex: Double?
    /// Where along the index finger the thumb is, 0 = base knuckle, 1 = fingertip.
    var thumbAlongIndex: Double?
    /// True when only the index finger is extended on this frame.
    var isPoint = false
    /// Index fingertip position in palm-length units (for the hold-still check).
    var indexTip: CGPoint?
  }

  var thresholds = Thresholds()

  private var lastClosedTime: TimeInterval?
  private var pinchStart: TimeInterval?
  private var lastTapEnd: TimeInterval?
  private var cooldownUntil: TimeInterval = 0
  // Glide tracking
  private var glideAnchor: Double?
  private var glideDirection: Double = 0
  private var glideStrokes: [TimeInterval] = []
  private var pointSince: TimeInterval?
  private var pointAnchor: CGPoint?
  private(set) var phase = "no hand"

  mutating func reset() {
    lastClosedTime = nil
    pinchStart = nil
    lastTapEnd = nil
    glideAnchor = nil
    glideDirection = 0
    glideStrokes.removeAll()
    pointSince = nil
    pointAnchor = nil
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

    // --- Index finger pointing, held still ---
    if m.isPoint, let tip = m.indexTip {
      if let anchor = pointAnchor, hypot(tip.x - anchor.x, tip.y - anchor.y) > thresholds.pointDrift {
        // Moved too much: start the hold over from here.
        pointSince = m.time
        pointAnchor = tip
      }
      let since = pointSince ?? m.time
      pointSince = since
      if pointAnchor == nil { pointAnchor = tip }
      if m.time - since >= thresholds.pointHold {
        fire(at: m.time)
        return .pointHold
      }
      phase = String(format: "pointing %.1fs", m.time - since)
      return nil
    } else {
      pointSince = nil
      pointAnchor = nil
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

    // --- Thumb glide along the index finger ---
    let inContact = (m.thumbToIndex ?? 1) < thresholds.glideContact
    if inContact, let along = m.thumbAlongIndex {
      if let anchor = glideAnchor {
        let delta = along - anchor
        if abs(delta) >= thresholds.glideStroke {
          let dir: Double = delta > 0 ? 1 : -1
          glideStrokes.append(m.time)
          glideStrokes.removeAll { m.time - $0 > thresholds.glideWindow }
          glideDirection = dir
          glideAnchor = along
          pinchStart = nil  // a glide is not a tap
          if glideStrokes.count >= 2 {
            fire(at: m.time)
            return .doubleGlide
          }
          phase = "glide 1"
        } else if glideDirection != 0, (along - anchor) * glideDirection < 0 {
          // Moving back the other way: restart the stroke from the turning point.
        } else if glideDirection != 0 {
          // Still moving the same way: keep the anchor at the furthest point.
          glideAnchor = glideDirection > 0 ? max(anchor, along) : min(anchor, along)
        }
      } else {
        glideAnchor = along
      }
    } else if !inContact {
      glideAnchor = nil
      glideDirection = 0
    }
    if let last = glideStrokes.last, m.time - last > thresholds.glideWindow { glideStrokes.removeAll() }

    // --- Thumb-index double tap ---
    if let pinch = m.pinch {
      let othersApart = (m.middleToThumb ?? 0) > thresholds.othersApart
      if pinch < thresholds.pinchClose && othersApart {
        if pinchStart == nil {
          pinchStart = m.time
        }
        phase = "pinch"
      } else if pinch > thresholds.pinchOpen, (m.thumbToIndex ?? pinch) > thresholds.pinchOpen * 0.7,
        let start = pinchStart
      {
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
        measurement.thumbToIndex = m.thumbToIndex
        measurement.thumbAlongIndex = m.thumbAlongIndex
        measurement.isPoint = m.isPoint
        measurement.indexTip = m.indexTip
        info.thumbToIndex = m.thumbToIndex ?? 0
        info.thumbAlongIndex = m.thumbAlongIndex ?? 0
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
    let thumbToIndex: Double?
    let thumbAlongIndex: Double?
    let isPoint: Bool
    let indexTip: CGPoint?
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
    // Thumb position relative to the index finger, as a polyline knuckle -> tip.
    var thumbToIndex: Double?
    var thumbAlong: Double?
    if let t = pt(.thumbTip) {
      let chain = [pt(.indexMCP), pt(.indexPIP), pt(.indexDIP), pt(.indexTip)].compactMap { $0 }
      if chain.count >= 3 {
        let (d, along) = Self.project(t, onto: chain)
        thumbToIndex = d / palmLength
        thumbAlong = along
      }
    }
    // Pointing: index extended; middle, ring and little curled.
    var isPoint = false
    var indexTipScaled: CGPoint?
    if let w = pt(.wrist) {
      func extended(_ tip: VNHumanHandPoseObservation.JointName, _ pip: VNHumanHandPoseObservation.JointName) -> Bool? {
        guard let t = pt(tip), let p = pt(pip) else { return nil }
        return dist(t, w) > dist(p, w) * 1.25
      }
      func curled(_ tip: VNHumanHandPoseObservation.JointName, _ pip: VNHumanHandPoseObservation.JointName) -> Bool? {
        guard let t = pt(tip), let p = pt(pip) else { return nil }
        return dist(t, w) < dist(p, w) * 1.05
      }
      // Middle must be confidently curled (so a peace sign or open hand never counts);
      // ring and little are often hidden behind the fist, so unknown is fine.
      if extended(.indexTip, .indexPIP) == true, curled(.middleTip, .middlePIP) == true,
        curled(.ringTip, .ringPIP) ?? true, curled(.littleTip, .littlePIP) ?? true,
        let i = pt(.indexTip)
      {
        isPoint = true
        indexTipScaled = CGPoint(x: i.x / palmLength, y: i.y / palmLength)
      }
    }
    return HandMetrics(
      spread: spread, pinch: pinch, middleToThumb: middleToThumb,
      thumbToIndex: thumbToIndex, thumbAlongIndex: thumbAlong, isPoint: isPoint, indexTip: indexTipScaled)
  }

  /// Distance from `p` to a polyline and the normalized arc-length position (0...1) of the
  /// closest point.
  static func project(_ p: CGPoint, onto chain: [CGPoint]) -> (Double, Double) {
    var lengths: [Double] = []
    for i in 0..<(chain.count - 1) {
      lengths.append(hypot(chain[i + 1].x - chain[i].x, chain[i + 1].y - chain[i].y))
    }
    let total = max(lengths.reduce(0, +), 0.0001)
    var best = Double.greatestFiniteMagnitude
    var bestAlong = 0.0
    var walked = 0.0
    for i in 0..<(chain.count - 1) {
      let a = chain[i], b = chain[i + 1]
      let abx = b.x - a.x, aby = b.y - a.y
      let len2 = max(abx * abx + aby * aby, 0.0001)
      let u = min(1, max(0, ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2))
      let cx = a.x + u * abx, cy = a.y + u * aby
      let d = hypot(p.x - cx, p.y - cy)
      if d < best {
        best = d
        bestAlong = (walked + u * lengths[i]) / total
      }
      walked += lengths[i]
    }
    return (best, bestAlong)
  }
  }
}
