import Flutter
import Foundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATInputs
import QuartzCore
import UIKit

// CONCETTO FORK (capture session).
//
// One glasses session for taking photos, after Meta's BirdSpotter sample
// (facebook/meta-wearables-dat-ios 1.0.1,
// samples/BirdSpotter/BirdSpotter/Data/Dat/DatGlassesSessionRepository.swift):
//
// - The camera is attached once, with a small HEVC stream whose only job is to
//   wake the sensor: `Photo.start()` on a cold camera sits at `starting`
//   forever. When the stream reports `.streaming` the standalone `Photo` is
//   started, and when that reports `.started` the stream is put down, because
//   frames and stills compete for the sensor. HEVC, not raw: the SDK pauses a
//   raw stream when the app leaves the foreground.
// - Each still is `camera.photo.capturePhoto(resolution:quality:)`. Its bytes
//   arrive on `photoDataPublisher` after the Bluetooth crossing (about a second
//   at medium). A crossing puts the session's other capabilities down (the
//   display and the inputs), so both are brought back after it.
// - On Meta Ray-Ban Display the phone draws its own card (`addDisplay`) and
//   holds the display for the whole session. Taps on the card's buttons come
//   back as events. Glasses without a display skip it.
// - Inputs (the capture button, the temple, the action button) come back as
//   events. The Neural Band is left to the wearer, because it moves focus on
//   the card.
//
// - A video (2026-11-21, the site walk): the photo camera gives the sensor up
//   and a second camera is attached with the video's own stream (HEVC, and
//   the glasses' microphone as 16 kHz PCM), whose frames and audio go to
//   `GlassesVideoRecorder`, an MP4 on the phone. When the video stops, or the
//   session ends under it, the file is finished and named in a `video` event;
//   then the photo camera comes back the way a start brings it up. The
//   display and the inputs come back by themselves if the change puts them
//   down.
// - A video is live on its first frame, not on `.streaming` (2026-12-03: two
//   of Zach's walks reached `.streaming`, sent no frame and were answered as
//   started). The start answers then, after a `video` event `first_frame`;
//   a stream that comes up and sends nothing for `firstFrameTimeoutSeconds`
//   fails the start with NO_FRAMES.
// - On Meta Ray-Ban Display a video's newest frame sits beside the card,
//   every `previewEverySeconds` (GlassesDisplayPreview.swift), summed up in
//   one `preview` event when the video ends.
// - The viewfinder (2026-12-06; Zach, on the board: "photo/video screen
//   opens with a live preview of the view finder select photo or video bam
//   it works"). A start with `viewfinder` attaches one camera with the
//   video's own stream and keeps it for the whole session: no standalone
//   Photo, no waking stream, no second camera for a video. Its frames are
//   the Display's view (the newest beside the card, as fast as the last one
//   crosses, at most every `viewfinderEverySeconds`), a video's file while
//   one records (`RecorderSlot`), and a still is `stream.capturePhoto`. So a
//   photo or a video starts at once, and the glasses' Wi-Fi is joined once a
//   session. The session is ready on its first frame. A stream that stops
//   before then is started again, `revivalAttempts` times.
//
// Dart reaches it through these methods: `captureStart`, `captureStill`,
// `captureShow`, `captureStop`, `captureVideoStart`, `captureVideoStop` and
// `captureClick`. Events arrive on one channel,
// `flutter_meta_wearables_dat/capture_events`. Every event is a map with a
// `type`: `state`, `stream`, `photo_state`, `progress`, `tap`, `input`,
// `display`, `inputs`, `video`, `preview` or `error`.

/// A failure Dart sees as a `PlatformException` with this code.
struct CaptureFailure: Error {
  let code: String
  let detail: String
}

/// Resolves one waiting call exactly once, from the main actor.
@MainActor
private final class OneShot<T> {
  private var continuation: CheckedContinuation<T, Never>?

  init(_ continuation: CheckedContinuation<T, Never>) {
    self.continuation = continuation
  }

  func resolve(_ value: T) {
    continuation?.resume(returning: value)
    continuation = nil
  }
}

/// Opens once: true for the first caller only, from whatever thread the kit
/// calls back on.
private final class FirstFrameLatch: @unchecked Sendable {
  private let lock = NSLock()
  private var opened = false

  func open() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if opened { return false }
    opened = true
    return true
  }
}

/// The viewfinder's video: the recorder its frames go to while one records,
/// set on the main actor and read on the kit's callback thread.
private final class RecorderSlot: @unchecked Sendable {
  private let lock = NSLock()
  private var recorder: GlassesVideoRecorder?
  private var run = 0
  private var latch = FirstFrameLatch()

  func set(_ recorder: GlassesVideoRecorder?, run: Int) {
    lock.lock()
    defer { lock.unlock() }
    self.recorder = recorder
    self.run = run
    latch = FirstFrameLatch()
  }

  /// Hands the frame to the recorder, if one records. Answers the video's
  /// run for the first frame it got, nil otherwise.
  func video(_ frame: VideoFrame) -> Int? {
    lock.lock()
    let (recorder, run, latch) = (self.recorder, self.run, self.latch)
    lock.unlock()
    guard let recorder else { return nil }
    recorder.append(video: frame)
    return latch.open() ? run : nil
  }

  func audio(_ frame: AudioFrame) {
    lock.lock()
    let recorder = self.recorder
    lock.unlock()
    recorder?.append(audio: frame)
  }
}

/// What the phone asks the display to show: a heading, body lines, a quiet
/// footer line and up to three buttons.
struct CaptureCard {
  struct Action {
    let id: String
    let label: String
    let icon: String?
    let primary: Bool
  }

  let title: String
  let lines: [String]
  let meta: String?
  let actions: [Action]

  init?(_ map: [String: Any]) {
    guard let title = map["title"] as? String else { return nil }
    self.title = title
    lines = (map["lines"] as? [String]) ?? []
    meta = map["meta"] as? String
    let raw = (map["buttons"] as? [[String: Any]]) ?? []
    actions = raw.prefix(3).compactMap { item in
      guard let id = item["id"] as? String, let label = item["label"] as? String else {
        return nil
      }
      return Action(
        id: id,
        label: label,
        icon: item["icon"] as? String,
        primary: (item["primary"] as? Bool) ?? false
      )
    }
  }
}

/// The capture session's event channel. Flutter calls it on the main thread,
/// and the controller sends from the main actor.
final class CaptureEventStreamHandler: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func send(_ event: [String: Any]) {
    sink?(event)
  }
}

@MainActor
final class CaptureSessionController {
  typealias SessionProvider = @MainActor () async throws -> DeviceSession
  typealias Release = @MainActor () async -> Void
  typealias PreviewStart = @MainActor (Int) -> Int64?
  typealias PreviewStop = @MainActor (Int64) -> Void
  /// Called on the SDK's publisher callback, never the main actor.
  typealias PreviewFrame = (VideoFrame) -> Void

  private let sessionProvider: SessionProvider
  private let releasePreview: Release
  private let endSession: Release
  private let events: CaptureEventStreamHandler
  private let startPreview: PreviewStart
  private let stopPreview: PreviewStop
  private let previewFrame: PreviewFrame

  // The glasses' view (395, Zach's Q4 of 11-21): the session's own camera,
  // at `previewFps`, on a texture of the plugin's. 0 is no view.
  private var previewFps = 0
  private var previewTexture: Int64?
  /// The frame rates a view may ask for (the kit's own).
  nonisolated static let previewFrameRates: [Int] = [2, 7, 15, 24, 30]

  private var session: DeviceSession?
  private var camera: Camera?
  private var display: Display?
  private var inputs: Inputs?
  private var inputsDrain: Task<Void, Never>?
  private var cameraTokens: [any AnyListenerToken] = []
  private var displayTokens: [any AnyListenerToken] = []
  private var inputsTokens: [any AnyListenerToken] = []

  /// Bumped by every start and stop, so a callback from an earlier session
  /// drops itself.
  private var generation = 0
  private var wantsDisplay = false
  private var wantsInputs = false
  private var cameraHasStarted = false
  private var photoStartRequested = false
  private var photoStarted = false
  private var streamPutDown = false
  private var inputsHasActivated = false
  private var displayHasStarted = false
  private var displayRestarts = 0
  private var lastCard: CaptureCard?
  private var readyWaiters: [OneShot<Bool>] = []
  private var pendingPhoto: OneShot<Result<Data, CaptureFailure>>?
  /// The photo camera is coming back after a video: a still waits for it.
  private var photoRestoring = false

  // The video (the site walk).
  private var videoCamera: Camera?
  private var recorder: GlassesVideoRecorder?
  private var videoTokens: [any AnyListenerToken] = []
  private var videoWaiters: [OneShot<Bool>] = []
  /// True from the video's first frame (`videoFirstFrame`).
  private var videoLive = false
  private var videoLostSent = false
  private var videoConfig: [String: Any] = [:]
  /// Bumped by every video start, so a callback or a deadline from an
  /// earlier video drops itself (`generation` is the session's).
  private var videoRun = 0
  /// When this video was asked for, and when its stream first reported
  /// `.streaming` (CACurrentMediaTime).
  private var videoAskedAt: CFTimeInterval = 0
  private var videoStreamingAt: CFTimeInterval?
  /// Why the start's wait ended without a frame, when a deadline says so.
  private var videoStartFailure: CaptureFailure?

  // The video's view on Meta Ray-Ban Display (GlassesDisplayPreview.swift).
  private var displayPreview: GlassesDisplayPreview?
  private var previewTask: Task<Void, Never>?
  /// The newest preview, drawn beside every card while the video records.
  private var previewImage: Data?
  private var previewTally = PreviewTally()
  /// Cards crossing to the display now; a preview waits its turn.
  private var cardSends = 0

  // The viewfinder: one stream for the whole session (the header's last
  // point). `camera` is its camera.
  private var viewfinderMode = false
  /// True from the viewfinder's first frame.
  private var viewfinderLive = false
  private let recorderSlot = RecorderSlot()
  private var viewfinderResolution: StreamingResolution = .high
  private var viewfinderFrameRate: UInt = 24
  private var viewfinderAudio = true
  /// The shortest gap between two views on the Display; Dart may ask for
  /// another (`viewfinderMs`).
  private var viewfinderEverySeconds: Double = 0.5
  /// How often a stream that stopped before its first frame was started again.
  private var viewfinderRestarts = 0
  /// How long a still from the stream may take to arrive.
  private let viewfinderPhotoTimeoutSeconds: Double = 12
  /// A video holds the camera: its own (`videoCamera`), or the viewfinder's
  /// while one records.
  private var videoHeld: Bool { videoCamera != nil || (viewfinderMode && recorder != nil) }

  /// What the video's preview did, sent as one `preview` event at its end.
  private struct PreviewTally {
    var ran = false
    var sent = 0
    var bytes = 0
    var maxBytes = 0
    var maxSendMs = 0
    var failed = 0
    /// No new frame since the last preview.
    var stale = 0
    /// Another card was crossing.
    var busy = 0
    /// The display not up, or no card drawn yet.
    var down = 0
    var lastError: String?
  }

  /// The small stream that only wakes the sensor for stills.
  private let photoConfig = StreamConfiguration(videoCodec: .hvc1, resolution: .low, frameRate: 2)

  /// The photo camera's stream: `photoConfig`, or the same small stream at
  /// the view's rate while the glasses' view is shown.
  private var stillConfig: StreamConfiguration {
    previewFps > 0
      ? StreamConfiguration(videoCodec: .hvc1, resolution: .low, frameRate: UInt(previewFps))
      : photoConfig
  }
  /// How long a video's stream may take to reach `.streaming`.
  private let videoTimeoutSeconds: Double = 15
  /// How long a streaming video may go without its first frame.
  private let firstFrameTimeoutSeconds: Double = 8
  /// How often the Display shows the video's newest frame.
  private let previewEverySeconds: Double = 2

  /// How long a start may take: the session, the camera, the stream's first
  /// frames and the photo capability. BirdSpotter's own start is a few
  /// seconds; the session alone is allowed 20 by the plugin.
  private let readyTimeoutSeconds: Double = 25
  /// The backstop for a crossing that dies with the link still up
  /// (BirdSpotter's `photoTransferTimeout`).
  private let photoTimeoutSeconds: Double = 15
  /// BirdSpotter's `sensorRevivalDelay` and `sensorRevivalAttempts`.
  private let revivalDelaySeconds: Double = 0.75
  private let revivalAttempts = 3

  init(
    sessionProvider: @escaping SessionProvider,
    releasePreview: @escaping Release,
    endSession: @escaping Release,
    events: CaptureEventStreamHandler,
    startPreview: @escaping PreviewStart,
    stopPreview: @escaping PreviewStop,
    previewFrame: @escaping PreviewFrame
  ) {
    self.sessionProvider = sessionProvider
    self.releasePreview = releasePreview
    self.endSession = endSession
    self.events = events
    self.startPreview = startPreview
    self.stopPreview = stopPreview
    self.previewFrame = previewFrame
  }

  // MARK: - Start and stop

  /// Starts the session, or refreshes what it carries when it is already up.
  /// Answers once a still can be taken.
  func start(
    display: Bool, inputs: Bool, previewFps: Int = 0, viewfinder: Bool = false,
    resolution: StreamingResolution = .high, frameRate: UInt = 24, audio: Bool = true,
    viewfinderMs: Int = 500
  ) async throws -> [String: Any] {
    if viewfinder {
      return try await startViewfinder(
        display: display, inputs: inputs, resolution: resolution, frameRate: frameRate,
        audio: audio, everyMs: viewfinderMs)
    }
    let fps = previewFps > 0
      ? (Self.previewFrameRates.first { $0 >= previewFps } ?? Self.previewFrameRates.last!)
      : 0
    // A video holds the camera: a start refreshes the rest and leaves it be.
    // The view's rate is the photo camera's, so a new rate restarts it, but
    // never under a video: the view follows the video's frames, and the rate
    // waits for the photo camera's return.
    let running = camera != nil && photoStarted || videoCamera != nil
    if running && (fps == self.previewFps || videoCamera != nil) {
      wantsDisplay = display
      wantsInputs = inputs
      attachExtrasIfNeeded()
      if fps != self.previewFps { setPreview(fps) }
      return status()
    }
    await stop(endingSession: false)
    generation += 1
    let gen = generation
    wantsDisplay = display
    wantsInputs = inputs
    self.previewFps = fps

    // The plugin's own preview stream holds the camera; it gives it up first.
    await releasePreview()
    let session: DeviceSession
    do {
      session = try await sessionProvider()
    } catch {
      throw CaptureFailure(code: "SESSION_FAILED", detail: String(describing: error))
    }
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting")
    }
    self.session = session

    let attached: Camera?
    do {
      attached = try session.addCamera(config: stillConfig)
    } catch {
      throw CaptureFailure(code: "CAMERA_FAILED", detail: String(describing: error))
    }
    guard let camera = attached else {
      throw CaptureFailure(code: "CAMERA_FAILED", detail: "the camera would not attach")
    }
    self.camera = camera
    // After `releasePreview`, which unregistered the preview stream's texture.
    if fps > 0 { previewTexture = startPreview(fps) }
    observeCamera(camera, gen: gen)
    emit(["type": "state", "state": "starting"])
    camera.stream.start()

    let ready = await waitUntilReady()
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting")
    }
    guard ready else {
      await stop(endingSession: false)
      throw CaptureFailure(code: "START_TIMEOUT", detail: "the camera did not come up")
    }
    return status()
  }

  /// The viewfinder's start: one camera with the video's stream, kept for
  /// the session. Answers on the stream's first frame. A running viewfinder
  /// refreshes what the session carries and is left be.
  private func startViewfinder(
    display: Bool, inputs: Bool, resolution: StreamingResolution, frameRate: UInt, audio: Bool,
    everyMs: Int
  ) async throws -> [String: Any] {
    viewfinderEverySeconds = min(5, max(0.1, Double(everyMs) / 1000))
    if viewfinderMode, camera != nil, viewfinderLive {
      wantsDisplay = display
      wantsInputs = inputs
      attachExtrasIfNeeded()
      return status()
    }
    await stop(endingSession: false)
    generation += 1
    let gen = generation
    wantsDisplay = display
    wantsInputs = inputs
    previewFps = 0
    viewfinderMode = true
    viewfinderResolution = resolution
    viewfinderFrameRate = frameRate
    viewfinderAudio = audio

    await releasePreview()
    let session: DeviceSession
    do {
      session = try await sessionProvider()
    } catch {
      throw CaptureFailure(code: "SESSION_FAILED", detail: String(describing: error))
    }
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting")
    }
    self.session = session

    let config = StreamConfiguration(
      videoCodec: .hvc1,
      audioCodec: audio ? .pcm(sampleRate: .rate16000, numberOfChannels: 1) : nil,
      resolution: resolution,
      frameRate: frameRate)
    let attached: Camera?
    do {
      attached = try session.addCamera(config: config)
    } catch {
      throw CaptureFailure(code: "CAMERA_FAILED", detail: String(describing: error))
    }
    guard let camera = attached else {
      throw CaptureFailure(code: "CAMERA_FAILED", detail: "the camera would not attach")
    }
    self.camera = camera
    // The view on Meta Ray-Ban Display; glasses without a display skip it.
    let hasDisplay = session.device?.supportsDisplay() ?? true
    let preview: GlassesDisplayPreview? = display && hasDisplay ? GlassesDisplayPreview() : nil
    displayPreview = preview
    previewTally = PreviewTally()
    observeViewfinder(camera, preview: preview, gen: gen)
    emit(["type": "state", "state": "starting"])
    camera.stream.start()

    let ready = await waitUntilReady()
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting")
    }
    guard ready else {
      await stop(endingSession: false)
      throw CaptureFailure(code: "START_TIMEOUT", detail: "the camera did not come up")
    }
    if let preview { runViewfinderPreview(preview, gen: gen) }
    return status()
  }

  /// Puts everything down. The device session is the plugin's and stays up
  /// unless `endingSession`, which hands the glasses back to the wearer.
  func stop(endingSession: Bool) async {
    let wasRunning = camera != nil || display != nil || inputs != nil || videoCamera != nil
    generation += 1
    let (display, inputs, camera, session) = (self.display, self.inputs, self.camera, self.session)
    let (videoCamera, recorder) = (self.videoCamera, self.recorder)
    // No frame reaches a viewfinder's video from here; its file is finished
    // below.
    let wasViewfinder = viewfinderMode
    recorderSlot.set(nil, run: 0)
    viewfinderMode = false
    viewfinderLive = false
    viewfinderRestarts = 0
    self.display = nil
    self.inputs = nil
    self.camera = nil
    self.session = nil
    self.videoCamera = nil
    self.recorder = nil
    let videoWaiting = videoWaiters
    videoWaiters = []
    for waiter in videoWaiting { waiter.resolve(false) }
    videoLive = false
    videoLostSent = false
    videoStreamingAt = nil
    videoStartFailure = nil
    photoRestoring = false
    inputsDrain?.cancel()
    inputsDrain = nil
    pendingPhoto?.resolve(.failure(CaptureFailure(code: "STOPPED", detail: "the session stopped")))
    pendingPhoto = nil
    let waiters = readyWaiters
    readyWaiters = []
    for waiter in waiters { waiter.resolve(false) }
    cameraHasStarted = false
    photoStartRequested = false
    photoStarted = false
    streamPutDown = false
    inputsHasActivated = false
    displayHasStarted = false
    displayRestarts = 0
    lastCard = nil

    let tokens = cameraTokens + displayTokens + inputsTokens + videoTokens
    cameraTokens = []
    displayTokens = []
    inputsTokens = []
    videoTokens = []
    for token in tokens { await token.cancel() }
    // No frame reaches the Display's preview now either.
    await endPreview()
    // No frame can reach the view now: its texture goes.
    if let texId = previewTexture {
      previewTexture = nil
      stopPreview(texId)
    }

    display?.stop()
    if inputs != nil, let session {
      try? session.removeInputs()
    }
    // The viewfinder's stream is the session's whole camera; a photo
    // camera's waking stream is already down.
    if wasViewfinder { camera?.stream.stop() }
    camera?.stop()
    videoCamera?.stream.stop()
    videoCamera?.stop()
    // A video the session ended under is kept: the file is finished and
    // named in a `video` event, for Dart to file.
    if let recorder { _ = await finishVideo(recorder) }
    if endingSession { await endSession() }
    if wasRunning { emit(["type": "state", "state": "stopped"]) }
  }

  /// A new view rate while the camera is held (a video, or a start that
  /// keeps the session): off at once; on, or a new rate, once the photo
  /// camera next comes up, since its stream carries the rate.
  private func setPreview(_ fps: Int) {
    previewFps = fps
    if fps == 0, let texId = previewTexture {
      previewTexture = nil
      stopPreview(texId)
    }
  }

  private func waitUntilReady() async -> Bool {
    if photoStarted || viewfinderLive { return true }
    let seconds = readyTimeoutSeconds
    return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      let shot = OneShot(continuation)
      readyWaiters.append(shot)
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        shot.resolve(false)
      }
    }
  }

  private func status() -> [String: Any] {
    [
      "ready": photoStarted || viewfinderLive,
      "viewfinder": viewfinderMode,
      "display": display != nil,
      "inputs": inputs != nil,
      "video": recorder != nil,
      "supportsDisplay": session?.device?.supportsDisplay() ?? false,
      "preview": previewTexture.map { NSNumber(value: $0) } ?? NSNull(),
      "previewFps": previewFps,
    ]
  }

  // MARK: - The camera

  private func observeCamera(_ camera: Camera, gen: Int) {
    if previewTexture != nil {
      // Handed on before the callback returns: the frame is the SDK's.
      let feed = previewFrame
      cameraTokens.append(
        camera.stream.videoFramePublisher.listen { frame in feed(frame) })
    }
    cameraTokens.append(
      camera.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.cameraChanged(state, gen: gen) }
      })
    cameraTokens.append(
      camera.stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.streamChanged(state, gen: gen) }
      })
    cameraTokens.append(
      camera.photo.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.photoChanged(state, gen: gen) }
      })
    cameraTokens.append(
      camera.photo.photoDataPublisher.listen { [weak self] capture in
        let bytes = capture.imageData
        Task { @MainActor in self?.photoArrived(bytes, gen: gen) }
      })
    cameraTokens.append(
      camera.photo.errorPublisher.listen { [weak self] error in
        let code = CaptureSessionController.code(for: error)
        let detail = error.description
        Task { @MainActor in self?.photoFailed(code: code, detail: detail, gen: gen) }
      })
    cameraTokens.append(
      camera.photo.transferProgressPublisher.listen { [weak self] progress in
        let fraction = progress.fraction
        Task { @MainActor in
          guard let self, gen == self.generation else { return }
          self.emit(["type": "progress", "fraction": fraction])
        }
      })
  }

  private func cameraChanged(_ state: CameraState, gen: Int) {
    guard gen == generation else { return }
    if state == .started {
      cameraHasStarted = true
    } else if state == .stopped {
      // A camera is born stopped; only one that was up and went down means
      // the glasses are gone.
      guard cameraHasStarted else { return }
      emit(["type": "state", "state": "camera_lost"])
      Task { @MainActor [weak self] in
        guard let self, gen == self.generation else { return }
        await self.stop(endingSession: false)
      }
    }
  }

  private func streamChanged(_ state: StreamState, gen: Int) {
    guard gen == generation, let camera else { return }
    emit(["type": "stream", "state": String(describing: state)])
    guard state == .streaming else { return }
    // The sensor is awake: start the still, and attach what waits on the
    // device being there.
    if !photoStartRequested {
      photoStartRequested = true
      camera.photo.start()
    }
    attachExtrasIfNeeded()
  }

  private func photoChanged(_ state: PhotoState, gen: Int) {
    guard gen == generation, let camera else { return }
    emit(["type": "photo_state", "state": String(describing: state)])
    if state == .started {
      // Published more than once; everything below is idempotent.
      photoStarted = true
      photoRestoring = false
      // BirdSpotter puts the waking stream down here. With the glasses' view
      // on it stays up and is the view (Meta's CameraAccess sample takes
      // stills during a stream); photo_trace's `st=` says which ran.
      if !streamPutDown, previewTexture == nil {
        streamPutDown = true
        camera.stream.stop()
      }
      let waiters = readyWaiters
      readyWaiters = []
      for waiter in waiters { waiter.resolve(true) }
      emit(["type": "state", "state": "ready"])
    } else if state == .stopped, photoStarted {
      photoStarted = false
      pendingPhoto?.resolve(
        .failure(CaptureFailure(code: "PHOTO_STOPPED", detail: "the photo capability stopped")))
      pendingPhoto = nil
      emit(["type": "state", "state": "photo_stopped"])
    }
  }

  // MARK: - The viewfinder

  private func observeViewfinder(_ camera: Camera, preview: GlassesDisplayPreview?, gen: Int) {
    // Each frame goes to a video's file first, when one records, then to the
    // Display's view. Handed on before the callback returns: the frame is the
    // SDK's.
    let slot = recorderSlot
    let firstFrame = FirstFrameLatch()
    cameraTokens.append(
      camera.stream.videoFramePublisher.listen { [weak self] frame in
        let firstInVideo = slot.video(frame)
        preview?.offer(frame)
        if firstFrame.open() {
          Task { @MainActor in self?.viewfinderFirstFrame(gen: gen) }
        }
        if let run = firstInVideo {
          Task { @MainActor in self?.videoFirstFrame(gen: gen, run: run) }
        }
      })
    cameraTokens.append(
      camera.stream.audioFramePublisher.listen { frame in
        slot.audio(frame)
      })
    cameraTokens.append(
      camera.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.cameraChanged(state, gen: gen) }
      })
    cameraTokens.append(
      camera.stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.viewfinderStreamChanged(state, gen: gen) }
      })
    cameraTokens.append(
      camera.stream.photoDataPublisher.listen { [weak self] photo in
        let bytes = photo.data
        Task { @MainActor in self?.photoArrived(bytes, gen: gen) }
      })
    cameraTokens.append(
      camera.stream.errorPublisher.listen { [weak self] error in
        let detail = error.description
        Task { @MainActor in
          guard let self, gen == self.generation else { return }
          self.emit(["type": "error", "where": "stream", "code": "STREAM_ERROR", "detail": detail])
        }
      })
  }

  /// The viewfinder's first frame: the session is ready, and what waits on
  /// the device being there is attached.
  private func viewfinderFirstFrame(gen: Int) {
    guard gen == generation, viewfinderMode, !viewfinderLive else { return }
    viewfinderLive = true
    let waiters = readyWaiters
    readyWaiters = []
    for waiter in waiters { waiter.resolve(true) }
    emit(["type": "state", "state": "ready"])
    attachExtrasIfNeeded()
  }

  private func viewfinderStreamChanged(_ state: StreamState, gen: Int) {
    guard gen == generation, viewfinderMode, let camera else { return }
    emit(["type": "stream", "state": String(describing: state)])
    switch state {
    case .streaming:
      attachExtrasIfNeeded()
    case .stopped where !viewfinderLive:
      // Stopped before its first frame (12-06 07:21:27, mid-start): started
      // again while the start still waits, rather than at its 25 s timeout.
      guard viewfinderRestarts < revivalAttempts else { return }
      viewfinderRestarts += 1
      emit(["type": "stream", "state": "restart", "n": viewfinderRestarts])
      let delay = revivalDelaySeconds
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        guard let self, gen == self.generation, !self.viewfinderLive, self.camera === camera
        else { return }
        camera.stream.start()
      }
    case .stopped:
      // Up, then down: the glasses ended it (folded, taken off, out of
      // reach). A video under way is finished and named by the stop.
      emit(["type": "state", "state": "camera_lost"])
      Task { @MainActor [weak self] in
        guard let self, gen == self.generation else { return }
        await self.stop(endingSession: false)
      }
    default:
      break
    }
  }

  /// The viewfinder on Meta Ray-Ban Display: the newest frame beside the
  /// card from the first frame to the end, sent again once the last one has
  /// crossed, at most every `viewfinderEverySeconds`. Summed up in one
  /// `preview` event when the session ends.
  private func runViewfinderPreview(_ preview: GlassesDisplayPreview, gen: Int) {
    previewTask?.cancel()
    previewTally.ran = true
    let every = viewfinderEverySeconds
    previewTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        let began = CACurrentMediaTime()
        guard let self, gen == self.generation, self.displayPreview === preview else { return }
        await self.sendPreview(preview, gen: gen, run: self.videoRun)
        let rest = max(0.05, every - (CACurrentMediaTime() - began))
        try? await Task.sleep(nanoseconds: UInt64(rest * 1_000_000_000))
      }
    }
  }

  /// A still from the viewfinder's stream. The kit pauses the stream while
  /// it crosses, so a video recording then holds its last frame meanwhile.
  private func viewfinderStill() async throws -> Data {
    guard let camera, viewfinderLive else {
      throw CaptureFailure(code: "PHOTO_NOT_READY", detail: "the camera is not up")
    }
    guard pendingPhoto == nil else {
      throw CaptureFailure(code: "PHOTO_BUSY", detail: "a photo is already crossing")
    }
    let gen = generation
    let seconds = viewfinderPhotoTimeoutSeconds
    let result: Result<Data, CaptureFailure> = await withCheckedContinuation {
      (continuation: CheckedContinuation<Result<Data, CaptureFailure>, Never>) in
      let shot = OneShot(continuation)
      pendingPhoto = shot
      guard camera.stream.capturePhoto(format: .jpeg) else {
        shot.resolve(
          .failure(CaptureFailure(code: "PHOTO_REFUSED", detail: "the stream would not take a photo")))
        return
      }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        shot.resolve(
          .failure(CaptureFailure(code: "PHOTO_TIMEOUT", detail: "nothing arrived in \(Int(seconds)) s")))
      }
    }
    if gen == generation {
      pendingPhoto = nil
      reviveExtras(gen: gen)
    }
    return try result.get()
  }

  /// A video from the viewfinder's frames: no camera changes hands, so it is
  /// live on the next frame (`videoFirstFrame`); the file itself starts at
  /// the next sync frame (GlassesVideoRecorder).
  private func startViewfinderVideo(path: String) async throws -> [String: Any] {
    guard camera != nil, viewfinderLive else {
      throw CaptureFailure(code: "NOT_STARTED", detail: "the viewfinder is not up")
    }
    guard recorder == nil else {
      throw CaptureFailure(code: "VIDEO_BUSY", detail: "a video is already recording")
    }
    let gen = generation
    videoRun += 1
    let run = videoRun
    videoAskedAt = CACurrentMediaTime()
    // Already streaming: the wait is the first frame's alone.
    videoStreamingAt = videoAskedAt
    videoStartFailure = nil
    videoLive = false
    videoLostSent = false
    let audio = viewfinderAudio
    let recorder = GlassesVideoRecorder(url: URL(fileURLWithPath: path), withAudio: audio)
    self.recorder = recorder
    let size = viewfinderResolution.videoFrameSize
    videoConfig = [
      "resolution": String(describing: viewfinderResolution),
      "frameRate": Int(viewfinderFrameRate),
      "audio": audio,
      "asked": "\(size.width)x\(size.height)",
      "viewfinder": true,
    ]
    emit(["type": "video", "state": "starting"])
    recorderSlot.set(recorder, run: run)
    armFirstFrameDeadline(gen: gen, run: run)
    let live = await waitForVideo(run: run)
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting the video")
    }
    guard live else {
      let failure =
        videoStartFailure
        ?? CaptureFailure(code: "NO_FRAMES", detail: "no frame came for the video")
      videoStartFailure = nil
      recorderSlot.set(nil, run: 0)
      self.recorder = nil
      recorder.discard()
      throw failure
    }
    var answer = videoConfig
    answer["recording"] = true
    return answer
  }

  // MARK: - Stills

  func still(resolution: PhotoResolution, quality: PhotoQuality) async throws -> Data {
    // The viewfinder's still is the stream's own, at the size the glasses
    // give it; a video recording does not stop it.
    if viewfinderMode { return try await viewfinderStill() }
    if recorder != nil {
      throw CaptureFailure(code: "VIDEO_RECORDING", detail: "a video holds the camera")
    }
    // Just after a video the photo camera is on its way back: wait for it,
    // as a start would.
    if photoRestoring, !photoStarted, camera != nil {
      _ = await waitUntilReady()
    }
    guard let camera, photoStarted else {
      throw CaptureFailure(code: "PHOTO_NOT_READY", detail: "the camera is not up")
    }
    guard pendingPhoto == nil else {
      throw CaptureFailure(code: "PHOTO_BUSY", detail: "a photo is already crossing")
    }
    let gen = generation
    let seconds = photoTimeoutSeconds
    let result: Result<Data, CaptureFailure> = await withCheckedContinuation {
      (continuation: CheckedContinuation<Result<Data, CaptureFailure>, Never>) in
      let shot = OneShot(continuation)
      pendingPhoto = shot
      camera.photo.capturePhoto(resolution: resolution, quality: quality)
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        shot.resolve(
          .failure(CaptureFailure(code: "PHOTO_TIMEOUT", detail: "nothing arrived in \(Int(seconds)) s")))
      }
    }
    if gen == generation {
      pendingPhoto = nil
      // A crossing puts the display and the inputs down; bring them back.
      reviveExtras(gen: gen)
    }
    return try result.get()
  }

  private func photoArrived(_ bytes: Data, gen: Int) {
    guard gen == generation else { return }
    pendingPhoto?.resolve(.success(bytes))
    pendingPhoto = nil
  }

  private func photoFailed(code: String, detail: String, gen: Int) {
    guard gen == generation else { return }
    emit(["type": "error", "where": "photo", "code": code, "detail": detail])
    pendingPhoto?.resolve(.failure(CaptureFailure(code: code, detail: detail)))
    pendingPhoto = nil
  }

  nonisolated static func code(for error: PhotoError) -> String {
    switch error {
    case .notReady: return "PHOTO_NOT_READY"
    case .busy: return "PHOTO_BUSY"
    case .deviceHealthCritical: return "DEVICE_HEALTH"
    case .permissionDenied: return "PERMISSION_DENIED"
    case .deviceDisconnected: return "DEVICE_DISCONNECTED"
    case .serviceUnavailable: return "SERVICE_UNAVAILABLE"
    case .captureFailure: return "CAPTURE_FAILED"
    case .sessionSetupFailed: return "SETUP_FAILED"
    @unknown default: return "PHOTO_ERROR"
    }
  }

  // MARK: - The video (the site walk)

  /// The frame rates the kit streams at.
  nonisolated static let videoFrameRates: [UInt] = [2, 7, 15, 24, 30]

  /// Starts a video into `path`. Answers once the glasses' first frame
  /// arrives (`videoFirstFrame`): VIDEO_TIMEOUT when the stream never
  /// reaches `.streaming`, NO_FRAMES when it does and sends nothing.
  func startVideo(path: String, resolution: StreamingResolution, frameRate: UInt, audio: Bool)
    async throws -> [String: Any]
  {
    // The viewfinder records the stream it already has, as it is set up.
    if viewfinderMode { return try await startViewfinderVideo(path: path) }
    guard let session else {
      throw CaptureFailure(code: "NOT_STARTED", detail: "the capture session is not up")
    }
    guard recorder == nil, videoCamera == nil else {
      throw CaptureFailure(code: "VIDEO_BUSY", detail: "a video is already recording")
    }
    guard pendingPhoto == nil else {
      throw CaptureFailure(code: "PHOTO_BUSY", detail: "a photo is crossing")
    }
    let gen = generation
    videoRun += 1
    let run = videoRun
    videoAskedAt = CACurrentMediaTime()
    videoStreamingAt = nil
    videoStartFailure = nil
    await putPhotoCameraDown()
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting the video")
    }
    let config = StreamConfiguration(
      videoCodec: .hvc1,
      audioCodec: audio ? .pcm(sampleRate: .rate16000, numberOfChannels: 1) : nil,
      resolution: resolution,
      frameRate: frameRate)
    let attached: Camera?
    do {
      attached = try session.addCamera(config: config)
    } catch {
      restorePhotoCamera(gen: gen)
      throw CaptureFailure(code: "CAMERA_FAILED", detail: String(describing: error))
    }
    guard let camera = attached else {
      restorePhotoCamera(gen: gen)
      throw CaptureFailure(code: "CAMERA_FAILED", detail: "the video camera would not attach")
    }
    let recorder = GlassesVideoRecorder(url: URL(fileURLWithPath: path), withAudio: audio)
    self.recorder = recorder
    videoCamera = camera
    videoLive = false
    videoLostSent = false
    let size = resolution.videoFrameSize
    videoConfig = [
      "resolution": String(describing: resolution),
      "frameRate": Int(frameRate),
      "audio": audio,
      "asked": "\(size.width)x\(size.height)",
    ]
    // The view on Meta Ray-Ban Display; glasses without a display skip it.
    let hasDisplay = session.device?.supportsDisplay() ?? (display != nil)
    let preview: GlassesDisplayPreview? =
      wantsDisplay && hasDisplay ? GlassesDisplayPreview() : nil
    displayPreview = preview
    previewTally = PreviewTally()
    observeVideo(camera, recorder: recorder, preview: preview, gen: gen, run: run)
    emit(["type": "video", "state": "starting"])
    camera.stream.start()

    let live = await waitForVideo(run: run)
    guard gen == generation else {
      throw CaptureFailure(code: "STOPPED", detail: "stopped while starting the video")
    }
    guard live else {
      let failure =
        videoStartFailure
        ?? CaptureFailure(
          code: "VIDEO_TIMEOUT",
          detail: "the stream did not come up in \(Int(videoTimeoutSeconds)) s")
      videoStartFailure = nil
      self.recorder = nil
      await putVideoCameraDown()
      recorder.discard()
      restorePhotoCamera(gen: gen)
      throw failure
    }
    if let preview { runPreview(preview, gen: gen, run: run) }
    var answer = videoConfig
    answer["recording"] = true
    return answer
  }

  /// Stops the video. With `keep` the file is finished and its facts are
  /// answered (and sent as a `video` event); without, it is dropped. Then the
  /// photo camera comes back.
  func stopVideo(keep: Bool) async throws -> [String: Any] {
    guard let recorder else {
      throw CaptureFailure(code: "NOT_RECORDING", detail: "no video is recording")
    }
    let gen = generation
    self.recorder = nil
    // The viewfinder's stream goes on; only the file ends.
    if viewfinderMode {
      recorderSlot.set(nil, run: 0)
      videoLive = false
      guard keep else {
        recorder.discard()
        emit(["type": "video", "state": "dropped"])
        return ["kept": false]
      }
      return try await finishVideo(recorder).get()
    }
    await putVideoCameraDown()
    defer { restorePhotoCamera(gen: gen) }
    guard keep else {
      recorder.discard()
      emit(["type": "video", "state": "dropped"])
      return ["kept": false]
    }
    return try await finishVideo(recorder).get()
  }

  /// Finishes the file and names it in a `video` event: `saved` with its
  /// facts, or `failed` with the reason.
  @discardableResult
  private func finishVideo(_ recorder: GlassesVideoRecorder) async
    -> Result<[String: Any], CaptureFailure>
  {
    let config = videoConfig
    switch await recorder.finish() {
    case .success(let summary):
      var event = config
      event["type"] = "video"
      event["state"] = "saved"
      event["kept"] = true
      event["path"] = summary.url.path
      event["frames"] = summary.videoFrames
      event["audioBuffers"] = summary.audioBuffers
      event["dropped"] = summary.droppedFrames
      event["durationMs"] = summary.durationMs
      event["bytes"] = summary.bytes
      event["kind"] = summary.kind
      event["width"] = summary.width
      event["height"] = summary.height
      emit(event)
      return .success(event)
    case .failure(let failure):
      emit(["type": "video", "state": "failed", "code": failure.code, "detail": failure.detail])
      return .failure(CaptureFailure(code: failure.code, detail: failure.detail))
    }
  }

  /// The photo camera gives the sensor up for the video's stream.
  private func putPhotoCameraDown() async {
    let tokens = cameraTokens
    cameraTokens = []
    for token in tokens { await token.cancel() }
    let waiters = readyWaiters
    readyWaiters = []
    for waiter in waiters { waiter.resolve(false) }
    let camera = self.camera
    self.camera = nil
    cameraHasStarted = false
    photoStartRequested = false
    photoStarted = false
    streamPutDown = false
    photoRestoring = false
    camera?.stop()
  }

  private func putVideoCameraDown() async {
    let tokens = videoTokens
    videoTokens = []
    for token in tokens { await token.cancel() }
    let waiters = videoWaiters
    videoWaiters = []
    for waiter in waiters { waiter.resolve(false) }
    let camera = videoCamera
    videoCamera = nil
    videoLive = false
    videoStreamingAt = nil
    camera?.stream.stop()
    camera?.stop()
    await endPreview()
  }

  /// The photo camera back after a video, brought up the way a start brings
  /// it up (the small stream, then the still). A still waits for it.
  private func restorePhotoCamera(gen: Int) {
    guard gen == generation, let session, camera == nil, videoCamera == nil else { return }
    let attached: Camera?
    do {
      attached = try session.addCamera(config: stillConfig)
    } catch {
      emit(["type": "error", "where": "camera", "code": "CAMERA_FAILED", "detail": String(describing: error)])
      return
    }
    guard let camera = attached else {
      emit([
        "type": "error", "where": "camera", "code": "CAMERA_FAILED",
        "detail": "the photo camera would not come back",
      ])
      return
    }
    photoRestoring = true
    self.camera = camera
    // A view asked for during the video starts with the photo camera.
    if previewFps > 0 && previewTexture == nil { previewTexture = startPreview(previewFps) }
    observeCamera(camera, gen: gen)
    emit(["type": "state", "state": "starting"])
    camera.stream.start()
  }

  private func observeVideo(
    _ camera: Camera, recorder: GlassesVideoRecorder, preview: GlassesDisplayPreview?, gen: Int,
    run: Int
  ) {
    // The view, when on, follows the video's frames (the file first), and so
    // does the Display's preview. The first frame makes the video live.
    let feed: PreviewFrame? = previewTexture != nil ? previewFrame : nil
    let firstFrame = FirstFrameLatch()
    videoTokens.append(
      camera.stream.videoFramePublisher.listen { [weak self] frame in
        recorder.append(video: frame)
        feed?(frame)
        preview?.offer(frame)
        if firstFrame.open() {
          Task { @MainActor in self?.videoFirstFrame(gen: gen, run: run) }
        }
      })
    videoTokens.append(
      camera.stream.audioFramePublisher.listen { frame in
        recorder.append(audio: frame)
      })
    videoTokens.append(
      camera.stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.videoStreamChanged(state, gen: gen, run: run) }
      })
    videoTokens.append(
      camera.stream.errorPublisher.listen { [weak self] error in
        let detail = error.description
        Task { @MainActor in
          guard let self, gen == self.generation else { return }
          self.emit(["type": "error", "where": "video", "code": "VIDEO_ERROR", "detail": detail])
        }
      })
    videoTokens.append(
      camera.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          guard let self, gen == self.generation, state == .stopped else { return }
          self.videoLost()
        }
      })
  }

  private func videoStreamChanged(_ state: StreamState, gen: Int, run: Int) {
    guard gen == generation, run == videoRun, videoCamera != nil else { return }
    emit(["type": "video", "state": String(describing: state)])
    switch state {
    case .streaming:
      // Not live yet: that is the first frame's (`videoFirstFrame`). On 12-03
      // two walks reached here and never sent a frame; from here a video has
      // `firstFrameTimeoutSeconds` to send one.
      if videoStreamingAt == nil {
        videoStreamingAt = CACurrentMediaTime()
        armFirstFrameDeadline(gen: gen, run: run)
      }
      attachExtrasIfNeeded()
    case .stopped:
      videoLost()
    default:
      break
    }
  }

  /// The video's first frame: it is live, the start answers, and Dart is
  /// told how long it took (`first_frame`, ms since the start was asked for).
  private func videoFirstFrame(gen: Int, run: Int) {
    guard gen == generation, run == videoRun, videoHeld, recorder != nil, !videoLive
    else { return }
    videoLive = true
    let asked = videoAskedAt
    let ms = Int((CACurrentMediaTime() - asked) * 1000)
    let streamingMs = videoStreamingAt.map { Int(($0 - asked) * 1000) } ?? -1
    emit(["type": "video", "state": "first_frame", "ms": ms, "streamingMs": streamingMs])
    let waiters = videoWaiters
    videoWaiters = []
    for waiter in waiters { waiter.resolve(true) }
  }

  /// A stream that reports `.streaming` and sends no frame for
  /// `firstFrameTimeoutSeconds` fails the start as NO_FRAMES: said in a
  /// `video` event `failed`, and in the start's own answer.
  private func armFirstFrameDeadline(gen: Int, run: Int) {
    let seconds = firstFrameTimeoutSeconds
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      guard let self, gen == self.generation, run == self.videoRun, self.videoHeld,
        !self.videoLive
      else { return }
      let failure = CaptureFailure(
        code: "NO_FRAMES", detail: "streaming for \(Int(seconds)) s and no frame came")
      self.videoStartFailure = failure
      self.emit([
        "type": "video", "state": "failed", "code": failure.code, "detail": failure.detail,
      ])
      let waiters = self.videoWaiters
      self.videoWaiters = []
      for waiter in waiters { waiter.resolve(false) }
    }
  }

  /// The glasses stopped streaming under a live video (taken off, too hot,
  /// out of reach). Dart stops it with `keep`, so what was recorded is filed.
  private func videoLost() {
    guard videoLive, !videoLostSent, recorder != nil else { return }
    videoLostSent = true
    emit(["type": "video", "state": "lost"])
  }

  private func waitForVideo(run: Int) async -> Bool {
    if videoLive { return true }
    let seconds = videoTimeoutSeconds
    return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      let shot = OneShot(continuation)
      videoWaiters.append(shot)
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        // A stream that came up is held to the first frame's deadline
        // instead (`armFirstFrameDeadline`), which resolves this wait.
        if let self, run == self.videoRun, self.videoHeld,
          self.videoStreamingAt != nil
        {
          return
        }
        shot.resolve(false)
      }
    }
  }

  // MARK: - The video's view on the Display

  /// Every `previewEverySeconds` while the video records: its newest frame
  /// beside the card. Not during a photo walk: the standalone Photo holds the
  /// camera there, and Stream and Photo cannot share it.
  private func runPreview(_ preview: GlassesDisplayPreview, gen: Int, run: Int) {
    previewTask?.cancel()
    previewTally.ran = true
    let seconds = previewEverySeconds
    previewTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        guard let self, !Task.isCancelled, gen == self.generation, run == self.videoRun,
          self.displayPreview === preview
        else { return }
        await self.sendPreview(preview, gen: gen, run: run)
      }
    }
  }

  /// One preview. Skipped while a card crosses to the display (the phone's
  /// own, or the last preview): each send replaces the whole display.
  private func sendPreview(_ preview: GlassesDisplayPreview, gen: Int, run: Int) async {
    // Nor while a still crosses: a card sent over one fails and can take the
    // display down with it (12-03, capture_card SEND_FAILED).
    guard cardSends == 0, pendingPhoto == nil else {
      previewTally.busy += 1
      return
    }
    guard let display, display.state == .started, lastCard != nil else {
      previewTally.down += 1
      return
    }
    let outcome = await preview.shot()
    guard gen == generation, run == videoRun, displayPreview === preview else { return }
    switch outcome {
    case .stale:
      previewTally.stale += 1
    case .failed(let why):
      previewTally.failed += 1
      previewTally.lastError = why
    case .shot(let shot):
      // A card the phone draws from now on carries it too.
      previewImage = shot.jpeg
      guard cardSends == 0, self.display === display, display.state == .started,
        let card = lastCard
      else {
        previewTally.busy += 1
        return
      }
      let began = CACurrentMediaTime()
      var sendError: String?
      do {
        try await sendCard(card, to: display)
      } catch {
        sendError = String(String(describing: error).prefix(80))
      }
      // The video may have ended under the send: its summary is out already.
      guard displayPreview === preview else { return }
      if let sendError {
        previewTally.failed += 1
        previewTally.lastError = sendError
      } else {
        previewTally.sent += 1
        previewTally.bytes += shot.jpeg.count
        previewTally.maxBytes = max(previewTally.maxBytes, shot.jpeg.count)
        previewTally.maxSendMs = max(
          previewTally.maxSendMs, Int((CACurrentMediaTime() - began) * 1000))
      }
    }
  }

  /// Puts the video's preview down. A preview that ran is summed up in one
  /// `preview` event: what was sent, how big, how long the slowest send
  /// took, and what failed.
  private func endPreview() async {
    previewTask?.cancel()
    previewTask = nil
    previewImage = nil
    guard let preview = displayPreview else { return }
    displayPreview = nil
    let tally = previewTally
    previewTally = PreviewTally()
    let decoding = await preview.finish()
    guard tally.ran else { return }
    var event: [String: Any] = [
      "type": "preview",
      "sent": tally.sent,
      "bytes": tally.bytes,
      "maxBytes": tally.maxBytes,
      "maxSendMs": tally.maxSendMs,
      "failed": tally.failed,
      "stale": tally.stale,
      "busy": tally.busy,
      "down": tally.down,
      "decoded": decoding.decoded,
      "decodeFailed": decoding.failures,
    ]
    if let why = tally.lastError ?? decoding.lastFailure { event["error"] = why }
    emit(event)
  }

  // MARK: - The display and the inputs

  /// Attaches what was asked for once the device has proved it is there (the
  /// stream's first frames). Each is idempotent.
  private func attachExtrasIfNeeded() {
    guard let session else { return }
    if wantsInputs { attachInputsIfNeeded(to: session) }
    if wantsDisplay { attachDisplayIfNeeded(to: session) }
  }

  private func reviveExtras(gen: Int) {
    guard gen == generation else { return }
    if let display, display.state != .started {
      displayRestarts = 0
      restartDisplay(gen: gen)
    }
    if let inputs, inputs.state == .inactive, inputsHasActivated {
      reviveInputs(gen: gen)
    }
  }

  private func attachDisplayIfNeeded(to session: DeviceSession) {
    guard display == nil else { return }
    // A device the session cannot name yet is tried anyway: `addDisplay`
    // throws on glasses without one, and that is reported the same way.
    if let device = session.device, !device.supportsDisplay() {
      emit(["type": "display", "state": "none"])
      return
    }
    let attached: Display
    do {
      attached = try session.addDisplay()
    } catch {
      emit(["type": "error", "where": "display", "code": "DISPLAY_FAILED", "detail": String(describing: error)])
      return
    }
    display = attached
    let gen = generation
    displayTokens.append(
      attached.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.displayChanged(state, gen: gen) }
      })
    attached.start()
  }

  private func displayChanged(_ state: DisplayState, gen: Int) {
    guard gen == generation else { return }
    emit(["type": "display", "state": String(describing: state)])
    if state == .started {
      displayHasStarted = true
      displayRestarts = 0
      if let card = lastCard {
        Task { @MainActor [weak self] in await self?.draw(card, gen: gen) }
      }
    } else if state == .stopped, displayHasStarted {
      restartDisplay(gen: gen)
    }
  }

  private func restartDisplay(gen: Int) {
    guard displayRestarts < revivalAttempts else { return }
    displayRestarts += 1
    let delay = revivalDelaySeconds
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      guard let self, gen == self.generation, let display = self.display,
        display.state == .stopped
      else { return }
      display.start()
    }
  }

  /// Shows the card now if the display is up, and again whenever it comes back.
  func show(_ card: CaptureCard) async throws {
    lastCard = card
    guard let display else { return }
    guard display.state == .started else { return }
    try await sendCard(card, to: display)
  }

  private func draw(_ card: CaptureCard, gen: Int) async {
    guard gen == generation, let display, display.state == .started else { return }
    do {
      try await sendCard(card, to: display)
    } catch {
      emit(["type": "error", "where": "display", "code": "SEND_FAILED", "detail": String(describing: error)])
    }
  }

  private func sendCard(_ card: CaptureCard, to display: Display) async throws {
    let gen = generation
    let column = FlexBox(direction: .column, spacing: 12) {
      Text(card.title, style: .heading)
      for line in card.lines {
        Text(line, style: .body)
      }
      if let meta = card.meta {
        Text(meta, style: .meta, color: .secondary)
      }
      if !card.actions.isEmpty {
        ButtonGroup {
          for action in card.actions {
            makeButton(action, gen: gen)
          }
        }
      }
    }
    // While a video records on Meta Ray-Ban Display, its newest frame sits
    // beside the card (`sendPreview`), on every card sent meanwhile.
    let view: FlexBox
    if let jpeg = previewImage, let frame = UIImage(data: jpeg) {
      view = FlexBox(direction: .row, spacing: 12) {
        Image(image: frame, sizePreset: .fill, cornerRadius: .small).flexGrow(1)
        column.flexGrow(1)
      }
      .padding(24)
    } else {
      view = column.padding(24)
    }
    cardSends += 1
    defer { cardSends -= 1 }
    try await display.send(view)
  }

  private func makeButton(_ action: CaptureCard.Action, gen: Int) -> Button {
    let id = action.id
    let button = Button(
      label: action.label,
      style: action.primary ? .primary : .secondary,
      iconName: action.icon.flatMap { IconName(rawValue: $0) },
      onClick: { [weak self] in
        Task { @MainActor in
          guard let self, gen == self.generation else { return }
          self.emit(["type": "tap", "id": id])
        }
      }
    )
    return action.primary ? button.actionRole(.primary) : button
  }

  private func attachInputsIfNeeded(to session: DeviceSession) {
    guard inputs == nil else { return }
    // The band is left out: it moves focus on the card. Back is consumed, so
    // a back swipe reaches the app as an event instead of ending the session.
    let configuration = InputsConfiguration(
      sources: [.captouch, .captureButton, .actionButton],
      consumeBack: true
    )
    let attached: Inputs?
    do {
      attached = try session.addInputs(configuration: configuration)
    } catch {
      emit(["type": "error", "where": "inputs", "code": "INPUTS_FAILED", "detail": String(describing: error)])
      return
    }
    guard let attached else {
      emit(["type": "inputs", "state": "none"])
      return
    }
    inputs = attached
    inputsHasActivated = false
    let gen = generation
    let stream = attached.events
    inputsDrain = Task { @MainActor [weak self] in
      for await event in stream {
        guard let self, gen == self.generation else { return }
        self.receive(event)
      }
    }
    inputsTokens.append(
      attached.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.inputsChanged(state, gen: gen) }
      })
    inputsTokens.append(
      attached.errorPublisher.listen { [weak self] error in
        let detail = error.description
        Task { @MainActor in
          guard let self, gen == self.generation else { return }
          self.emit(["type": "error", "where": "inputs", "code": "INPUTS_ERROR", "detail": detail])
        }
      })
  }

  private func inputsChanged(_ state: InputsState, gen: Int) {
    guard gen == generation else { return }
    emit(["type": "inputs", "state": state.description])
    if state == .active {
      inputsHasActivated = true
    } else if state == .inactive, inputsHasActivated {
      // A crossing takes the button away, and it does not come back by
      // itself: the dead capability is removed before a live one can attach.
      reviveInputs(gen: gen)
    }
  }

  private func reviveInputs(gen: Int) {
    guard gen == generation, let session else { return }
    inputsDrain?.cancel()
    inputsDrain = nil
    let tokens = inputsTokens
    inputsTokens = []
    inputs = nil
    inputsHasActivated = false
    try? session.removeInputs()
    let delay = revivalDelaySeconds
    Task { @MainActor [weak self] in
      for token in tokens { await token.cancel() }
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      guard let self, gen == self.generation, self.wantsInputs, let session = self.session else {
        return
      }
      self.attachInputsIfNeeded(to: session)
    }
  }

  private func receive(_ event: InputEvent) {
    switch event {
    case .capture(let press, let source, _):
      emit([
        "type": "input", "kind": "capture", "press": String(describing: press),
        "source": String(describing: source),
      ])
    case .button(let button, let source, _):
      emit([
        "type": "input", "kind": "button", "button": String(describing: button),
        "source": String(describing: source),
      ])
    case .select(let source, _):
      emit(["type": "input", "kind": "select", "source": String(describing: source)])
    case .back(let source, _):
      emit(["type": "input", "kind": "back", "source": String(describing: source)])
    case .nav(let direction, let source, _):
      emit([
        "type": "input", "kind": "nav", "direction": String(describing: direction),
        "source": String(describing: source),
      ])
    case .drag:
      break
    @unknown default:
      break
    }
  }

  private func emit(_ event: [String: Any]) {
    events.send(event)
  }
}

// MARK: - The method channel

extension MetaWearablesDatPlugin {
  /// `captureStart({display, inputs, previewFps, viewfinder, resolution,
  /// frameRate, audio, viewfinderMs})`: answers the session's status once a
  /// still can be taken. With `viewfinder`, one stream at `resolution` and
  /// `frameRate` (with the microphone when `audio`) carries the whole session,
  /// shown on the Display at most every `viewfinderMs`.
  func captureStart(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let display = (args?["display"] as? Bool) ?? true
    let inputs = (args?["inputs"] as? Bool) ?? true
    let previewFps = (args?["previewFps"] as? Int) ?? 0
    let viewfinder = (args?["viewfinder"] as? Bool) ?? false
    let resolution: StreamingResolution
    switch args?["resolution"] as? String {
    case "low": resolution = .low
    case "medium": resolution = .medium
    default: resolution = .high
    }
    let asked = UInt(max(0, (args?["frameRate"] as? Int) ?? 24))
    let frameRate = CaptureSessionController.videoFrameRates.contains(asked) ? asked : 24
    let audio = (args?["audio"] as? Bool) ?? true
    let viewfinderMs = (args?["viewfinderMs"] as? Int) ?? 500
    Task { @MainActor in
      do {
        let status = try await self.captureController().start(
          display: display, inputs: inputs, previewFps: previewFps, viewfinder: viewfinder,
          resolution: resolution, frameRate: frameRate, audio: audio, viewfinderMs: viewfinderMs)
        result(status)
      } catch let failure as CaptureFailure {
        result(FlutterError(code: failure.code, message: failure.detail, details: nil))
      } catch {
        result(FlutterError(code: "CAPTURE_ERROR", message: String(describing: error), details: nil))
      }
    }
  }

  /// `captureStill({resolution, quality})`: answers the photo's bytes.
  func captureStill(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let resolution = PhotoResolution(rawValue: (args?["resolution"] as? String) ?? "") ?? .medium
    let quality = PhotoQuality(rawValue: (args?["quality"] as? String) ?? "") ?? .high
    Task { @MainActor in
      do {
        let bytes = try await self.captureController().still(resolution: resolution, quality: quality)
        result(FlutterStandardTypedData(bytes: bytes))
      } catch let failure as CaptureFailure {
        result(FlutterError(code: failure.code, message: failure.detail, details: nil))
      } catch {
        result(FlutterError(code: "CAPTURE_ERROR", message: String(describing: error), details: nil))
      }
    }
  }

  /// `captureShow({title, lines, meta, buttons})`: draws the card on the
  /// display (now, and again whenever the display comes back).
  func captureShow(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any], let card = CaptureCard(args) else {
      result(FlutterError(code: "BAD_CARD", message: "a card needs a title", details: nil))
      return
    }
    Task { @MainActor in
      do {
        try await self.captureController().show(card)
        result(true)
      } catch {
        result(FlutterError(code: "SEND_FAILED", message: String(describing: error), details: nil))
      }
    }
  }

  /// `captureVideoStart({path, resolution, frameRate, audio})`: starts the
  /// glasses' video into the MP4 at `path` and answers once frames arrive.
  /// `resolution` is `low`, `medium` or `high`; `frameRate` one the kit
  /// streams at (2, 7, 15, 24, 30); `audio` takes the glasses' microphone.
  func captureVideoStart(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    guard let path = args?["path"] as? String, !path.isEmpty else {
      result(FlutterError(code: "BAD_PATH", message: "a video needs a path", details: nil))
      return
    }
    let resolution: StreamingResolution
    switch args?["resolution"] as? String {
    case "low": resolution = .low
    case "medium": resolution = .medium
    default: resolution = .high
    }
    let asked = UInt(max(0, (args?["frameRate"] as? Int) ?? 24))
    let frameRate = CaptureSessionController.videoFrameRates.contains(asked) ? asked : 24
    let audio = (args?["audio"] as? Bool) ?? true
    Task { @MainActor in
      do {
        let status = try await self.captureController().startVideo(
          path: path, resolution: resolution, frameRate: frameRate, audio: audio)
        result(status)
      } catch let failure as CaptureFailure {
        result(FlutterError(code: failure.code, message: failure.detail, details: nil))
      } catch {
        result(FlutterError(code: "CAPTURE_ERROR", message: String(describing: error), details: nil))
      }
    }
  }

  /// `captureVideoStop({keep})`: stops the video. With `keep` (the default)
  /// answers the finished file's facts (`path`, `durationMs`, `frames`, …).
  func captureVideoStop(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let keep = (args?["keep"] as? Bool) ?? true
    Task { @MainActor in
      do {
        result(try await self.captureController().stopVideo(keep: keep))
      } catch let failure as CaptureFailure {
        result(FlutterError(code: failure.code, message: failure.detail, details: nil))
      } catch {
        result(FlutterError(code: "CAPTURE_ERROR", message: String(describing: error), details: nil))
      }
    }
  }

  /// `captureClick({kind})`: a short sound in the glasses' speakers. `kind`
  /// is `shutter` (one click), `start` (rising) or `stop` (falling). Answers
  /// whether it played; it never throws.
  func captureClick(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let kind = (args?["kind"] as? String) ?? "shutter"
    Task { @MainActor in
      result(GlassesClick.shared.play(kind))
    }
  }

  /// `captureStop({endSession})`: puts the capture session down.
  func captureStop(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let ending = (args?["endSession"] as? Bool) ?? true
    Task { @MainActor in
      await self.captureController().stop(endingSession: ending)
      result(true)
    }
  }
}
