import CoreImage
import CoreMedia
import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import Observation
import UIKit

/// Events from the glasses that should trigger Claude.
enum GlassesTrigger: Sendable {
  case gesture(HandGesture)
  case captureButton(CapturePressType)
  case touchpadTap
}

/// Owns the glasses session and camera stream. Watches every frame for hand gestures and
/// keeps recent frames as JPEGs for Claude.
@Observable
@MainActor
final class GlassesController {
  // MARK: Observable state
  private(set) var hasActiveDevice = false
  private(set) var sessionState: DeviceSessionState = .idle
  private(set) var streamState: StreamState = .stopped
  private(set) var previewImage: UIImage?
  private(set) var debug = HandDebugInfo()
  private(set) var lastError: String?
  private(set) var inputsStatus = "off"
  var needsCameraPermission = false

  var isWatching: Bool { streamState == .streaming || streamState == .paused }

  /// Called on the main actor when a gesture or button fires.
  var onTrigger: ((GlassesTrigger) -> Void)?

  // MARK: Private
  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private let deviceSelector: AutoDeviceSelector
  @ObservationIgnored private var session: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var inputs: Inputs?
  @ObservationIgnored private var inputsTask: Task<Void, Never>?
  @ObservationIgnored private var deviceTask: Task<Void, Never>?
  @ObservationIgnored private let sessionTokens = ListenerTokenBag()
  @ObservationIgnored private let streamTokens = ListenerTokenBag()
  @ObservationIgnored private let frameProcessor = FrameProcessor()
  @ObservationIgnored private var pendingPhoto: CheckedContinuation<Data?, Never>?
  @ObservationIgnored private var startStreamWhenReady = false

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)
    deviceTask = Task { [weak self] in
      guard let self else { return }
      for await id in deviceSelector.activeDeviceStream() {
        self.hasActiveDevice = id != nil
      }
    }
    frameProcessor.onResult = { [weak self] gesture, info, preview in
      Task { @MainActor in
        guard let self else { return }
        self.debug = info
        if let preview, UIApplication.shared.applicationState == .active { self.previewImage = preview }
        if let gesture { self.onTrigger?(.gesture(gesture)) }
      }
    }
  }

  // MARK: - Start / stop watching

  /// Connects to the glasses (if needed) and starts the camera stream that gestures are read from.
  func startWatching() async {
    lastError = nil
    frameProcessor.setSensitivity(AppSettings.shared.gestureSensitivity)
    if session == nil || sessionState == .stopped || sessionState == .idle {
      startStreamWhenReady = true
      startSession()
      return  // the stream starts when the session reaches .started
    }
    if sessionState == .started {
      await startStream()
    }
  }

  func stopWatching() {
    startStreamWhenReady = false
    camera?.stop()
    session?.stop()
  }

  private func startSession() {
    do throws(DeviceSessionError) {
      let s = try wearables.createSession(deviceSelector: deviceSelector)
      session = s
      s.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleSessionState(state) }
      }.store(in: sessionTokens)
      s.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.lastError = error.localizedDescription }
      }.store(in: sessionTokens)
      sessionState = .starting
      try s.start()
    } catch {
      lastError = error.localizedDescription
      sessionState = .idle
      session = nil
      sessionTokens.clear()
    }
  }

  private func handleSessionState(_ state: DeviceSessionState) {
    sessionState = state
    switch state {
    case .started:
      if AppSettings.shared.useGlassesButtons { attachInputs() }
      if startStreamWhenReady {
        Task { await startStream() }
      }
    case .stopped:
      detachInputs()
      sessionTokens.clear()
      session = nil
      clearStream()
    default:
      break
    }
  }

  private func startStream() async {
    guard let session, session.state == .started, camera == nil else { return }
    do {
      if try await wearables.checkPermissionStatus(.camera) != .granted {
        needsCameraPermission = true
        return
      }
    } catch {
      lastError = error.localizedDescription
      return
    }
    beginStream(on: session)
  }

  /// Called after the user agrees to jump to the Meta AI app to grant camera access.
  func requestCameraPermission() async {
    needsCameraPermission = false
    do {
      guard try await wearables.requestPermission(.camera) == .granted else {
        lastError = "Camera permission was denied in the Meta AI app."
        return
      }
    } catch {
      lastError = error.localizedDescription
      return
    }
    if let session, session.state == .started { beginStream(on: session) }
  }

  private func beginStream(on session: DeviceSession) {
    // Raw frames at low resolution and 15 fps: enough to see a quick hand motion while
    // keeping Bluetooth bandwidth and battery use down.
    let config = StreamConfiguration(videoCodec: .raw, resolution: .low, frameRate: 15)
    do {
      guard let cam = try session.addCamera(config: config) else {
        lastError = "Couldn't open the glasses camera."
        return
      }
      camera = cam
      let stream = cam.stream
      stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleStreamState(state) }
      }.store(in: streamTokens)
      let processor = frameProcessor
      stream.videoFramePublisher.listen { frame in
        processor.submit(frame)
      }.store(in: streamTokens)
      stream.photoDataPublisher.listen { [weak self] photo in
        let data = photo.data
        Task { @MainActor in self?.deliverPhoto(data) }
      }.store(in: streamTokens)
      stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          self?.lastError = error.localizedDescription
          self?.deliverPhoto(nil)
        }
      }.store(in: streamTokens)
      streamState = .starting
      stream.start()
    } catch {
      camera = nil
      lastError = error.localizedDescription
    }
  }

  private func handleStreamState(_ state: StreamState) {
    streamState = state
    if state == .stopped { clearStream() }
  }

  private func clearStream() {
    streamTokens.clear()
    camera?.stop()
    camera = nil
    streamState = .stopped
    previewImage = nil
    frameProcessor.reset()
    deliverPhoto(nil)
  }

  // MARK: - Frames for Claude

  /// Takes a full photo with the glasses camera (better than a stream frame).
  /// Falls back to the latest stream frame if the photo fails.
  func capturePhoto(maxSide: CGFloat = 1280) async -> Data? {
    if let stream = camera?.stream, streamState == .streaming, pendingPhoto == nil {
      let photo: Data? = await withCheckedContinuation { c in
        pendingPhoto = c
        if !stream.capturePhoto(format: .jpeg) {
          deliverPhoto(nil)
        }
        // Don't wait forever.
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(6))
          self?.deliverPhoto(nil)
        }
      }
      if let photo { return Self.downscale(photo, maxSide: maxSide) }
    }
    return frameProcessor.latestJPEG()
  }

  /// Recent frames (oldest first), one per `interval` seconds, for the live session.
  func recentFrames(count: Int) -> [Data] {
    frameProcessor.recentJPEGs(count: count)
  }

  func latestFrame() -> Data? { frameProcessor.latestJPEG() }

  func setLiveFrameInterval(_ seconds: Double) {
    frameProcessor.setKeepInterval(seconds)
  }

  private func deliverPhoto(_ data: Data?) {
    guard let c = pendingPhoto else { return }
    pendingPhoto = nil
    c.resume(returning: data)
  }

  private static func downscale(_ jpeg: Data, maxSide: CGFloat) -> Data {
    guard let image = UIImage(data: jpeg) else { return jpeg }
    let size = image.size
    let scale = min(1, maxSide / max(size.width, size.height))
    if scale >= 1 { return jpeg }
    let target = CGSize(width: size.width * scale, height: size.height * scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    return resized.jpegData(compressionQuality: 0.8) ?? jpeg
  }

  // MARK: - Glasses buttons (experimental Inputs capability)

  func setUseGlassesButtons(_ on: Bool) {
    if on, sessionState == .started { attachInputs() } else if !on { detachInputs() }
  }

  private func attachInputs() {
    guard inputs == nil, let session, session.state == .started else { return }
    do {
      guard let added = try session.addInputs(configuration: InputsConfiguration(consumeBack: false)) else {
        inputsStatus = "unavailable"
        return
      }
      inputs = added
      inputsStatus = "on"
      added.errorPublisher.listen { [weak self] error in
        let text = error == .permissionDenied
          ? "not approved for this app in Wearables Developer Center"
          : error.description
        Task { @MainActor in self?.inputsStatus = text }
      }.store(in: sessionTokens)
      let events = added.events
      inputsTask = Task { [weak self] in
        for await event in events {
          guard let self else { return }
          switch event {
          case .capture(let press, _, _):
            self.onTrigger?(.captureButton(press))
          case .select(let source, _) where source == .captouch:
            self.onTrigger?(.touchpadTap)
          default:
            break
          }
        }
      }
    } catch {
      inputsStatus = error.localizedDescription
    }
  }

  private func detachInputs() {
    inputsTask?.cancel()
    inputsTask = nil
    if inputs != nil { try? session?.removeInputs() }
    inputs = nil
    inputsStatus = "off"
  }
}

/// Processes frames off the main thread: gesture detection on every frame (dropping frames
/// while busy) and a small ring of JPEG snapshots for Claude.
final class FrameProcessor: @unchecked Sendable {
  var onResult: (@Sendable (HandGesture?, HandDebugInfo, UIImage?) -> Void)?

  private let queue = DispatchQueue(label: "claudelens.frames", qos: .userInitiated)
  private let lock = NSLock()
  private var busy = false
  private var detector = HandGestureDetector()
  private let ciContext = CIContext()
  private var snapshots: [Data] = []
  private var latest: Data?
  private var lastSnapshotTime: TimeInterval = 0
  private var keepInterval: TimeInterval = 1.0
  private var lastPreviewTime: TimeInterval = 0
  private let maxSnapshots = 6

  private var sensitivity: Double = 0.5

  func setSensitivity(_ s: Double) {
    queue.async {
      self.sensitivity = s
      self.detector.setSensitivity(s)
    }
  }

  func setKeepInterval(_ s: Double) {
    lock.withLock { keepInterval = max(0.25, s) }
  }

  func reset() {
    queue.async {
      self.detector = HandGestureDetector()
      self.detector.setSensitivity(self.sensitivity)
    }
    lock.withLock {
      snapshots.removeAll()
      latest = nil
    }
  }

  func latestJPEG() -> Data? { lock.withLock { latest } }

  func recentJPEGs(count: Int) -> [Data] {
    lock.withLock { Array(snapshots.suffix(count)) }
  }

  /// Called from the SDK's frame callback thread.
  func submit(_ frame: VideoFrame) {
    let shouldProcess: Bool = lock.withLock {
      if busy { return false }
      busy = true
      return true
    }
    guard shouldProcess else { return }
    nonisolated(unsafe) let frame = frame
    queue.async { [self] in
      defer { lock.withLock { busy = false } }
      let now = ProcessInfo.processInfo.systemUptime
      var gesture: HandGesture?
      var info = HandDebugInfo()
      var cgImage: CGImage?

      if let pixelBuffer = CMSampleBufferGetImageBuffer(frame.sampleBuffer) {
        (gesture, info) = detector.process(pixelBuffer: pixelBuffer, time: now)
        cgImage = ciContext.createCGImage(CIImage(cvPixelBuffer: pixelBuffer), from: CIImage(cvPixelBuffer: pixelBuffer).extent)
      } else if let image = frame.makeUIImage(), let cg = image.cgImage {
        (gesture, info) = detector.process(cgImage: cg, time: now)
        cgImage = cg
      }

      var preview: UIImage?
      if let cgImage {
        let ui = UIImage(cgImage: cgImage)
        let interval = lock.withLock { keepInterval }
        if now - lastSnapshotTime >= interval, let jpeg = ui.jpegData(compressionQuality: 0.7) {
          lastSnapshotTime = now
          lock.withLock {
            latest = jpeg
            snapshots.append(jpeg)
            if snapshots.count > maxSnapshots { snapshots.removeFirst(snapshots.count - maxSnapshots) }
          }
        }
        // Preview at ~5 fps is plenty for the phone screen.
        if now - lastPreviewTime >= 0.2 {
          lastPreviewTime = now
          preview = ui
        }
      }
      onResult?(gesture, info, preview)
    }
  }
}
