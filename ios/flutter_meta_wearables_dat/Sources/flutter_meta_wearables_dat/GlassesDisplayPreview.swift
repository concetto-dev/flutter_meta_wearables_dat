// CONCETTO FORK (the walk's view on the Display, 2026-12-03): Zach, 12-03,
// "the glasses app needs a video preview in the glasses to prove it is
// working and what is in view".
//
// During a video walk on Meta Ray-Ban Display, the video's own frames are
// decoded here, on a queue of their own, and the newest one is made into a
// small JPEG when the capture session asks (every 2 s), for the card the
// phone draws on the display. Nothing reaches the file from here: the
// recorder writes the frames as they came.
//
// The frames are HEVC, so each one needs the frames before it back to a sync
// frame. The decoder starts at a sync frame, and is rebuilt from a sync
// frame's own parameter sets when they change (the glasses change them with
// the link's bandwidth; the plugin's preview does the same, and its parsing
// is reused). A frame that will not decode puts the decoder down until the
// next sync frame. iOS gives no hardware decoder to an app in the
// background, so there a preview fails and says so in its counts.
//
// Only video walks: during a photo walk the camera is the standalone Photo's,
// and Stream and Photo cannot share it, so there are no frames to show.

import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import MWDATCamera
import UIKit
import VideoToolbox

final class GlassesDisplayPreview: @unchecked Sendable {
  /// One preview: the newest frame, fitted in the box below, as a JPEG.
  struct Shot: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
  }

  enum Outcome: Sendable {
    case shot(Shot)
    /// No frame was decoded since the last shot.
    case stale
    case failed(String)
  }

  /// The decoder's counts, for the video's one `preview` event.
  struct Tally: Sendable {
    let decoded: Int
    let failures: Int
    let lastFailure: String?
  }

  /// The box a preview fits in: portrait, as the kit's frames are (9:16).
  static let maxWidth = 300
  static let maxHeight = 533
  /// JPEG quality, and a lower one for a frame over the budget.
  static let quality: CGFloat = 0.5
  static let smallerQuality: CGFloat = 0.3
  static let budgetBytes = 12 * 1024

  private let queue = DispatchQueue(label: "concetto.glasses.display-preview", qos: .utility)

  private var decoder: VTDecompressionSession?
  /// The format the decoder was built from; a frame carrying another is
  /// rewrapped with it before it is decoded.
  private var decoderFormat: CMFormatDescription?
  /// The in-band parameter sets the decoder was built from (empty when it was
  /// built from the frame's own format).
  private var decoderSets: [Data] = []
  private var latest: CVPixelBuffer?
  private var latestTime: CMTime = .invalid
  private var shotTime: CMTime = .invalid
  private var decoded = 0
  private var failures = 0
  private var lastFailure: String?
  private var finished = false

  // MARK: - Frames

  /// One of the video's frames, from the kit's callback (any thread).
  func offer(_ frame: VideoFrame) {
    queue.async { [self] in
      guard !finished else { return }
      decode(frame.sampleBuffer)
    }
  }

  /// The newest decoded frame as a small JPEG.
  func shot() async -> Outcome {
    await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
      queue.async { [self] in
        continuation.resume(returning: makeShot())
      }
    }
  }

  /// Puts the decoder down and answers its counts. Frames offered later are
  /// dropped.
  func finish() async -> Tally {
    await withCheckedContinuation { (continuation: CheckedContinuation<Tally, Never>) in
      queue.async { [self] in
        finished = true
        resetDecoder()
        latest = nil
        continuation.resume(
          returning: Tally(decoded: decoded, failures: failures, lastFailure: lastFailure))
      }
    }
  }

  // MARK: - Decoding

  private func decode(_ sample: CMSampleBuffer) {
    guard let format = CMSampleBufferGetFormatDescription(sample) else { return }
    if Self.isSync(sample) {
      let sets = MetaWearablesDatPlugin.inBandParameterSets(of: sample)
      if !sets.isEmpty, sets != decoderSets {
        resetDecoder()
        if let inBand = MetaWearablesDatPlugin.makeFormatDescription(parameterSets: sets),
          makeDecoder(inBand)
        {
          decoderSets = sets
        }
      } else if decoder == nil {
        _ = makeDecoder(format)
      }
    }
    // Between a broken chain and the next sync frame there is nothing to
    // decode against.
    guard let decoder, let decoderFormat else { return }
    var target = sample
    if decoderFormat !== format,
      let rewrapped = MetaWearablesDatPlugin.rewrap(sample, with: decoderFormat)
    {
      target = rewrapped
    }
    var output: CVPixelBuffer?
    var failed: OSStatus = noErr
    var flags: VTDecodeInfoFlags = []
    let status = VTDecompressionSessionDecodeFrame(
      decoder,
      sampleBuffer: target,
      flags: [],  // synchronous decode
      infoFlagsOut: &flags,
      outputHandler: { decodeStatus, _, imageBuffer, _, _ in
        if decodeStatus == noErr {
          output = imageBuffer
        } else {
          failed = decodeStatus
        }
      }
    )
    if status != noErr || failed != noErr {
      note("decode \(status != noErr ? status : failed)")
      resetDecoder()
      return
    }
    guard let output else { return }
    latest = output
    latestTime = CMSampleBufferGetPresentationTimeStamp(sample)
    decoded += 1
  }

  private func makeDecoder(_ format: CMFormatDescription) -> Bool {
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]
    var session: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: format,
      decoderSpecification: nil,
      imageBufferAttributes: attributes as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &session
    )
    guard status == noErr, let session else {
      note("decoder \(status)")
      return false
    }
    decoder = session
    decoderFormat = format
    return true
  }

  private func resetDecoder() {
    if let decoder { VTDecompressionSessionInvalidate(decoder) }
    decoder = nil
    decoderFormat = nil
    decoderSets = []
  }

  private func note(_ failure: String) {
    failures += 1
    lastFailure = failure
  }

  private static func isSync(_ sample: CMSampleBuffer) -> Bool {
    guard
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[CFString: Any]],
      let first = attachments.first
    else { return true }
    return (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
  }

  // MARK: - The JPEG

  private func makeShot() -> Outcome {
    guard let pixels = latest, CMTimeCompare(latestTime, shotTime) != 0 else { return .stale }
    shotTime = latestTime
    var image: CGImage?
    let status = VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
    guard status == noErr, let image, image.width > 0, image.height > 0 else {
      return .failed("image \(status)")
    }
    let scale = min(
      Double(Self.maxWidth) / Double(image.width),
      Double(Self.maxHeight) / Double(image.height),
      1)
    let width = max(1, Int(Double(image.width) * scale))
    let height = max(1, Int(Double(image.height) * scale))
    guard
      let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return .failed("context") }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let small = context.makeImage() else { return .failed("scale") }
    let picture = UIImage(cgImage: small)
    guard var jpeg = picture.jpegData(compressionQuality: Self.quality) else {
      return .failed("jpeg")
    }
    if jpeg.count > Self.budgetBytes,
      let smaller = picture.jpegData(compressionQuality: Self.smallerQuality)
    {
      jpeg = smaller
    }
    return .shot(Shot(jpeg: jpeg, width: width, height: height))
  }
}
