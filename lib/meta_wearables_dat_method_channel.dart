import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_meta_wearables_dat/flutter_meta_wearables_dat.dart';
import 'package:flutter_meta_wearables_dat/meta_wearables_dat_platform_interface.dart';

/// An implementation of [MetaWearablesDatPlatform] that uses method channels.
class MethodChannelMetaWearablesDat extends MetaWearablesDatPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('flutter_meta_wearables_dat');

  /// The event channel used to receive registration state updates.
  @visibleForTesting
  final eventChannel = const EventChannel(
    'flutter_meta_wearables_dat/registration_state',
  );

  /// The event channel used to receive active device availability updates.
  @visibleForTesting
  final activeDeviceEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/active_device',
  );

  /// The event channel used to receive stream session state updates.
  @visibleForTesting
  final streamSessionStateEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/stream_session_state',
  );

  /// The event channel used to receive stream session errors.
  @visibleForTesting
  final streamSessionErrorEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/stream_session_errors',
  );

  /// The event channel used to receive video frame dimensions for the
  /// active stream session.
  @visibleForTesting
  final videoStreamSizeEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/video_stream_size',
  );

  /// The event channel used to receive per-frame video samples when
  /// background streaming is enabled.
  @visibleForTesting
  final videoFramesEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/video_frames',
  );

  /// The event channel used to receive the glasses' microphone audio while a
  /// stream started with `audio: true` is running (iOS and Android).
  @visibleForTesting
  final audioFramesEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/audio_frames',
  );

  /// The event channel used to receive per-device state updates
  /// (thermal level). Tracks the active device on the native side.
  @visibleForTesting
  final deviceStateEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/device_state',
  );

  @override
  Future<bool> requestAndroidPermissions() async {
    final ok = await methodChannel.invokeMethod<bool>(
      'requestAndroidPermissions',
    );
    return ok ?? false;
  }

  @override
  Future<bool> requestCameraPermission() async {
    try {
      final ok = await methodChannel.invokeMethod<bool>(
        'requestCameraPermission',
      );
      return ok ?? false;
    } on PlatformException catch (e) {
      throw CameraPermissionException(
        code: e.code,
        message: e.message ?? 'Unknown permission error',
        details: e.details is Map<Object?, Object?>
            ? Map<String, dynamic>.from(e.details as Map<Object?, Object?>)
            : null,
      );
    }
  }

  @override
  Future<bool> getCameraPermissionStatus() async {
    try {
      final ok = await methodChannel.invokeMethod<bool>(
        'getCameraPermissionStatus',
      );
      return ok ?? false;
    } on PlatformException catch (e) {
      throw CameraPermissionException(
        code: e.code,
        message: e.message ?? 'Unknown permission status error',
        details: e.details is Map<Object?, Object?>
            ? Map<String, dynamic>.from(e.details as Map<Object?, Object?>)
            : null,
      );
    }
  }

  @override
  Future<bool> requestMicrophonePermission() async {
    final ok = await methodChannel.invokeMethod<bool>(
      'requestMicrophonePermission',
    );
    return ok ?? false;
  }

  @override
  Future<bool> getMicrophonePermissionStatus() async {
    final ok = await methodChannel.invokeMethod<bool>(
      'getMicrophonePermissionStatus',
    );
    return ok ?? false;
  }

  @override
  Stream<Uint8List> audioFramesStream() => audioFramesEventChannel
      .receiveBroadcastStream()
      .map((dynamic event) => event as Uint8List);

  /// CONCETTO FORK: iOS starts Meta's kit on this call and no longer at
  /// plugin registration. Android initializes its kit lazily already and has
  /// no such method, so it answers true without a platform call.
  @override
  Future<bool> configure() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return true;
    final ok = await methodChannel.invokeMethod<bool>('configure');
    return ok ?? false;
  }

  @override
  Future<bool> startRegistration() async {
    final ok = await methodChannel.invokeMethod<bool>('startRegistration');
    return ok ?? false;
  }

  @override
  Future<bool> handleUrl(String url) async {
    final ok = await methodChannel.invokeMethod<bool>('handleUrl', {
      'url': url,
    });
    return ok ?? false;
  }

  @override
  Future<bool> disconnect() async {
    final ok = await methodChannel.invokeMethod<bool>('disconnect');
    return ok ?? false;
  }

  @override
  Future<int> startStreamSession(
    String? deviceId, {
    StreamFrameRate frameRate = StreamFrameRate.fps30,
    StreamQuality streamQuality = StreamQuality.high,
    VideoCodec videoCodec = VideoCodec.raw,
    bool audio = false,
  }) async {
    final args = <String, dynamic>{
      'fps': frameRate.value,
      'streamQuality': streamQuality.value,
      'videoCodec': videoCodec.value,
      'audio': audio,
    };
    if (deviceId != null) {
      args['deviceId'] = deviceId;
    }
    final textureId = await methodChannel.invokeMethod<int>(
      'startStreamSession',
      args,
    );
    if (textureId == null) {
      throw PlatformException(
        code: 'TEXTURE_REGISTRATION_FAILED',
        message: 'Failed to register a Flutter texture for video streaming.',
      );
    }
    return textureId;
  }

  @override
  Future<bool> stopStreamSession(String? deviceId) async {
    final args = <String, dynamic>{};
    if (deviceId != null) {
      args['deviceId'] = deviceId;
    }
    final ok = await methodChannel.invokeMethod<bool>(
      'stopStreamSession',
      args,
    );
    return ok ?? false;
  }

  @override
  Future<CapturedPhoto> capturePhoto(
    String? deviceId, {
    PhotoCaptureFormat format = PhotoCaptureFormat.jpeg,
  }) async {
    final args = <String, dynamic>{'format': format.value};
    if (deviceId != null) {
      args['deviceId'] = deviceId;
    }
    final result = await methodChannel.invokeMapMethod<String, dynamic>(
      'capturePhoto',
      args,
    );
    if (result == null) {
      throw PlatformException(
        code: 'CAPTURE_PHOTO_FAILED',
        message: 'No photo data returned from platform.',
      );
    }
    final bytes = result['bytes'] as Uint8List?;
    final resultFormat = result['format'] as String?;
    if (bytes == null || resultFormat == null) {
      throw PlatformException(
        code: 'CAPTURE_PHOTO_FAILED',
        message: 'Invalid photo data returned from platform.',
      );
    }
    return CapturedPhoto(bytes: bytes, format: resultFormat);
  }

  @override
  Future<RegistrationState> getRegistrationState() async {
    final value = await methodChannel.invokeMethod<int>('getRegistrationState');
    return RegistrationState.fromInt(value ?? 0);
  }

  @override
  Stream<RegistrationState> registrationStateStream() {
    return eventChannel.receiveBroadcastStream().map((dynamic event) {
      final state = RegistrationState.fromInt(event as int);
      if (kDebugMode) {
        debugPrint('[MetaWearablesDAT] registrationState → $state');
      }
      return state;
    });
  }

  @override
  Stream<StreamSessionState> streamSessionStateStream() {
    return streamSessionStateEventChannel.receiveBroadcastStream().map((
      dynamic event,
    ) {
      final state = StreamSessionState.fromInt(event as int);
      if (kDebugMode) {
        debugPrint('[MetaWearablesDAT] streamSessionState → $state');
      }
      return state;
    });
  }

  @override
  Stream<StreamSessionError> streamSessionErrorStream() {
    return streamSessionErrorEventChannel.receiveBroadcastStream().map((
      dynamic event,
    ) {
      final map = Map<String, dynamic>.from(event as Map);
      final err = StreamSessionError(
        code: map['code'] as String,
        message: map['message'] as String,
      );
      if (kDebugMode) {
        debugPrint(
          '[MetaWearablesDAT] streamSessionError → ${err.code}: ${err.message}',
        );
      }
      return err;
    });
  }

  @override
  Stream<bool> activeDeviceStream() {
    return activeDeviceEventChannel.receiveBroadcastStream().map((
      dynamic event,
    ) {
      final available = event as bool;
      if (kDebugMode) {
        debugPrint('[MetaWearablesDAT] activeDevice → $available');
      }
      return available;
    });
  }

  @override
  Future<List<WearableDevice>> getDevices() async {
    final raw = await methodChannel.invokeListMethod<dynamic>('getDevices');
    if (raw == null) return <WearableDevice>[];
    final devices = raw
        .map(
          (dynamic e) =>
              WearableDevice.fromMap(Map<String, dynamic>.from(e as Map)),
        )
        .toList();
    if (kDebugMode) {
      debugPrint(
        '[MetaWearablesDAT] getDevices → ${devices.length} device(s): ${devices.map((d) => d.type.name).join(', ')}',
      );
    }
    return devices;
  }

  @override
  Stream<VideoStreamSize> videoStreamSizeStream() {
    return videoStreamSizeEventChannel.receiveBroadcastStream().map((
      dynamic event,
    ) {
      final map = Map<String, dynamic>.from(event as Map);
      final size = VideoStreamSize(
        width: (map['width'] as num).toInt(),
        height: (map['height'] as num).toInt(),
      );
      if (kDebugMode) {
        debugPrint(
          '[MetaWearablesDAT] videoStreamSize → ${size.width}x${size.height}',
        );
      }
      return size;
    });
  }

  @override
  Future<bool> restartActiveDeviceMonitoring() async {
    final ok = await methodChannel.invokeMethod<bool>(
      'restartActiveDeviceMonitoring',
    );
    return ok ?? false;
  }

  @override
  Future<void> enableBackgroundStreaming({
    BackgroundNotification? androidNotification,
  }) async {
    final args = <String, dynamic>{};
    if (androidNotification != null) {
      args['androidNotification'] = androidNotification.toMap();
    }
    await methodChannel.invokeMethod<void>('enableBackgroundStreaming', args);
  }

  @override
  Future<void> disableBackgroundStreaming() async {
    await methodChannel.invokeMethod<void>('disableBackgroundStreaming');
  }

  @override
  Future<bool> isBackgroundStreamingEnabled() async {
    final enabled = await methodChannel.invokeMethod<bool>(
      'isBackgroundStreamingEnabled',
    );
    return enabled ?? false;
  }

  @override
  Stream<VideoFrame> videoFramesStream({double? maxFramesPerSecond}) {
    final arguments = maxFramesPerSecond == null
        ? null
        : <String, dynamic>{'maxFramesPerSecond': maxFramesPerSecond};
    return videoFramesEventChannel.receiveBroadcastStream(arguments).map((
      dynamic event,
    ) {
      final map = Map<String, dynamic>.from(event as Map);
      final codecStr = map['codec'] as String? ?? 'raw';
      final codec = codecStr == 'hvc1' ? VideoCodec.hvc1 : VideoCodec.raw;
      final bytes = map['bytes'] as Uint8List;
      final bytesPerRow = (map['bytesPerRow'] as num?)?.toInt();
      return VideoFrame(
        codec: codec,
        bytes: bytes,
        width: (map['width'] as num).toInt(),
        height: (map['height'] as num).toInt(),
        presentationTimestampUs: (map['ptsUs'] as num).toInt(),
        isKeyframe: (map['isKeyframe'] as bool?) ?? true,
        bytesPerRow: bytesPerRow,
      );
    });
  }

  @override
  Future<bool> openDATGlassesAppUpdate() async {
    final ok = await methodChannel.invokeMethod<bool>(
      'openDATGlassesAppUpdate',
    );
    return ok ?? false;
  }

  @override
  Stream<DeviceState> deviceStateStream() {
    return deviceStateEventChannel.receiveBroadcastStream().map((
      dynamic event,
    ) {
      final map = Map<String, dynamic>.from(event as Map);
      final state = DeviceState(
        thermalLevel: ThermalLevel.fromInt(
          (map['thermalLevel'] as num).toInt(),
        ),
      );
      if (kDebugMode) {
        debugPrint(
          '[MetaWearablesDAT] deviceState → thermalLevel=${state.thermalLevel}',
        );
      }
      return state;
    });
  }

  // CONCETTO FORK (capture session): iOS only. Android has no such methods
  // and answers MissingPluginException, which callers treat as "not here".

  /// The event channel of the capture session (photo, display, inputs).
  @visibleForTesting
  final captureEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/capture_events',
  );

  @override
  Future<Map<String, Object?>> captureStart({
    required bool display,
    required bool inputs,
    int previewFps = 0,
    bool viewfinder = false,
    String resolution = 'high',
    int frameRate = 24,
    bool audio = true,
    int viewfinderMs = 500,
  }) async {
    final status = await methodChannel.invokeMapMethod<String, Object?>(
      'captureStart',
      {
        'display': display,
        'inputs': inputs,
        if (previewFps > 0) 'previewFps': previewFps,
        if (viewfinder) ...{
          'viewfinder': true,
          'resolution': resolution,
          'frameRate': frameRate,
          'audio': audio,
          'viewfinderMs': viewfinderMs,
        },
      },
    );
    return status ?? const {};
  }

  @override
  Future<Uint8List> captureStill({
    required String resolution,
    required String quality,
  }) async {
    final bytes = await methodChannel.invokeMethod<Uint8List>(
      'captureStill',
      {'resolution': resolution, 'quality': quality},
    );
    if (bytes == null) {
      throw PlatformException(
        code: 'PHOTO_EMPTY',
        message: 'captureStill answered no bytes',
      );
    }
    return bytes;
  }

  @override
  Future<bool> captureShow(Map<String, Object?> card) async {
    final ok = await methodChannel.invokeMethod<bool>('captureShow', card);
    return ok ?? false;
  }

  @override
  Future<bool> captureStop({required bool endSession}) async {
    final ok = await methodChannel.invokeMethod<bool>(
      'captureStop',
      {'endSession': endSession},
    );
    return ok ?? false;
  }

  @override
  Future<Map<String, Object?>> captureVideoStart({
    required String path,
    required String resolution,
    required int frameRate,
    required bool audio,
  }) async {
    final status = await methodChannel.invokeMapMethod<String, Object?>(
      'captureVideoStart',
      {
        'path': path,
        'resolution': resolution,
        'frameRate': frameRate,
        'audio': audio,
      },
    );
    return status ?? const {};
  }

  @override
  Future<Map<String, Object?>> captureVideoStop({required bool keep}) async {
    final facts = await methodChannel.invokeMapMethod<String, Object?>(
      'captureVideoStop',
      {'keep': keep},
    );
    return facts ?? const {};
  }

  @override
  Future<bool> captureClick(String kind) async {
    final ok = await methodChannel.invokeMethod<bool>(
      'captureClick',
      {'kind': kind},
    );
    return ok ?? false;
  }

  @override
  Stream<Map<String, Object?>> captureEvents() {
    return captureEventChannel.receiveBroadcastStream().map(
      (dynamic event) => Map<String, Object?>.from(event as Map),
    );
  }

  // CONCETTO FORK (voice on camera glasses, choosing the pair): iOS only.

  /// The event channel of the voice launch, the glasses' recogniser and the
  /// phone's voice.
  @visibleForTesting
  final voiceEventChannel = const EventChannel(
    'flutter_meta_wearables_dat/voice_events',
  );

  @override
  Future<bool> voiceListen() async =>
      await methodChannel.invokeMethod<bool>('voiceListen') ?? false;

  @override
  Future<bool> speechStart() async =>
      await methodChannel.invokeMethod<bool>('speechStart') ?? false;

  @override
  Future<bool> speechStop() async =>
      await methodChannel.invokeMethod<bool>('speechStop') ?? false;

  @override
  Future<bool> speak(String text, {String? language}) async =>
      await methodChannel.invokeMethod<bool>('speak', {
        'text': text,
        'language': ?language,
      }) ??
      false;

  @override
  Future<bool> speakStop() async =>
      await methodChannel.invokeMethod<bool>('speakStop') ?? false;

  @override
  Stream<Map<String, Object?>> voiceEvents() {
    return voiceEventChannel.receiveBroadcastStream().map(
      (dynamic event) => Map<String, Object?>.from(event as Map),
    );
  }

  @override
  Future<bool> setDevice(String? deviceId) async =>
      await methodChannel.invokeMethod<bool>('setDevice', {
        'deviceId': deviceId,
      }) ??
      false;
}
