import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../l10n/resolved_language.dart';
import '../models/track_point.dart';
import '../repositories/route_repository.dart';
import 'battery_info.dart';
import 'gps_recorder.dart';
import 'recording_name.dart';
import 'track_io.dart';

const _channel = MethodChannel('com.rideatlas.app/car');

/// Mirrors [GpsRecorder]'s live state to the native car screen (Android
/// Auto in android/app/src/main/kotlin/.../car/, CarPlay in
/// ios/Runner/CarPlay*.swift) and relays button taps from there back into
/// the recorder. A no-op on every other platform.
class CarBridge {
  CarBridge({
    required GpsRecorder recorder,
    required RouteRepository routeRepository,
  }) : _recorder = recorder,
       _routeRepository = routeRepository {
    if (kIsWeb) return;
    _isCarPlay = defaultTargetPlatform == TargetPlatform.iOS;
    if (!_isCarPlay && defaultTargetPlatform != TargetPlatform.android) return;
    _recorder.addListener(_pushState);
    _channel.setMethodCallHandler(_handleCarCommand);
    _pushState();
  }

  final GpsRecorder _recorder;
  final RouteRepository _routeRepository;
  bool _isCarPlay = false;
  bool _carPlayBusy = false;

  /// True once CarPlay has restored or started the ride now in progress.
  static bool _carPlayOwnsRide = false;

  /// Whether [recorder] is running a ride that CarPlay brought up, so the
  /// phone's home screen should open it on first build.
  static bool ownsActiveRide(GpsRecorder recorder) =>
      _carPlayOwnsRide && !recorder.isIdle;

  /// Re-send the latest snapshot (e.g. after the in-app language changes
  /// so Android Auto copy switches with it).
  void refresh() => _pushState();

  void _pushState() {
    if (_recorder.isIdle) _carPlayOwnsRide = false;
    // Fire-and-forget: nothing on the Dart side needs the result, and in
    // widget tests (which default to TargetPlatform.android) there's no
    // native handler registered at all, which throws MissingPluginException.
    final copy = _carCopy();
    unawaited(
      _channel
          .invokeMethod('updateState', {
            'state': _recorder.isRecording
                ? 'recording'
                : _recorder.isPaused
                ? 'paused'
                : 'idle',
            'speedKmh': _recorder.currentSpeedKmh,
            'distanceKm': _recorder.distanceKm,
            'durationSeconds': _recorder.elapsed.inSeconds,
            'altitudeMeters': _recorder.currentAltitude,
            'isAutoPaused': _recorder.isAutoPaused,
            'lat': _recorder.currentLatLng?.latitude,
            'lng': _recorder.currentLatLng?.longitude,
            'headingDegrees': _recorder.currentHeading,
            'idleHint': copy.idleHint,
            'startTitle': copy.startTitle,
            'speedUnit': copy.speedUnit,
            if (_isCarPlay) 'languageCode': resolvedLanguageCode(),
          })
          .catchError((_) {}),
    );
  }

  Future<Object?> _handleCarCommand(MethodCall call) async {
    if (_isCarPlay) return _handleCarPlayCommand(call.method);
    switch (call.method) {
      case 'start':
        final copy = _carCopy();
        await _recorder.start(
          androidNotificationTitle: copy.notificationTitle,
          androidNotificationText: copy.notificationText,
        );
      case 'pause':
        _recorder.pause();
      case 'resume':
        _recorder.resume();
      case 'finish':
        await _finishFromCar();
    }
    return null;
  }

  /// CarPlay can launch the app with no phone UI, so commands restore an
  /// interrupted ride first and report a result code the car screen shows.
  Future<String> _handleCarPlayCommand(String command) async {
    if (command == 'sync') {
      await _restoreForCarPlay();
      _pushState();
      return 'ok';
    }
    if (_carPlayBusy) return 'busy';
    _carPlayBusy = true;
    try {
      final copy = _carCopy();
      await _restoreForCarPlay();
      switch (command) {
        case 'start':
          if (!_recorder.isIdle) return 'ok';
          if (!await Geolocator.isLocationServiceEnabled()) {
            return 'serviceDisabled';
          }
          // A permission prompt cannot be answered from the car screen.
          if (await Geolocator.checkPermission() !=
              LocationPermission.always) {
            return 'permission';
          }
          final error = await _recorder.start(
            androidNotificationTitle: copy.notificationTitle,
            androidNotificationText: copy.notificationText,
          );
          if (error != null) {
            return error == RecordingStartError.serviceDisabled
                ? 'serviceDisabled'
                : 'permission';
          }
          _carPlayOwnsRide = true;
          return 'ok';
        case 'pause':
          _recorder.pause();
          return 'ok';
        case 'resume':
          _recorder.resume();
          return 'ok';
        case 'finish':
          if (_recorder.isIdle) return 'ok';
          // Stopping deletes the native buffer, so everything saving needs
          // must be ready before that happens.
          await initializeDateFormatting();
          if (_routeRepository.isLoading) await _routeRepository.load();
          return await _finishFromCar() ? 'saved' : 'empty';
      }
      return 'error';
    } catch (_) {
      return 'error';
    } finally {
      _carPlayBusy = false;
      _pushState();
    }
  }

  Future<void> _restoreForCarPlay() async {
    if (!_recorder.isIdle) return;
    final copy = _carCopy();
    final restored = await _recorder.tryRestoreInterruptedSession(
      androidNotificationTitle: copy.notificationTitle,
      androidNotificationText: copy.notificationText,
    );
    if (restored) _carPlayOwnsRide = true;
  }

  /// No text entry from the car screen - driver-distraction rules rule
  /// that out while moving - so this saves immediately under the same
  /// auto-generated name RecordScreen offers before a rider edits it by
  /// hand on the phone.
  Future<bool> _finishFromCar() async {
    final batteryStart = _recorder.batteryStartPercent;
    final batteryEnd = await currentBatteryPercent();
    final points = await _recorder.stop();
    if (points.isEmpty) return false;

    final name = _recordingName(points);
    final gpx = exportTrack(
      name: name,
      points: points,
      waypoints: const [],
      format: TrackFormat.gpx,
    );
    final bytes = Uint8List.fromList(utf8.encode(gpx));
    await _routeRepository.importFromBytes(
      bytes: bytes,
      suggestedFileName: '$name.gpx',
      batteryStartPercent: batteryStart,
      batteryEndPercent: batteryEnd,
      skipDuplicateCheck: true,
    );
    return true;
  }

  String _recordingName(List<TrackPoint> points) {
    final code = resolvedLanguageCode();
    final locale = code == 'de'
        ? 'de'
        : code == 'en'
        ? 'en'
        : 'tr';
    final date = formatRecordingDateSpan(
      points: points,
      locale: locale,
      fallbackStart: DateTime.now(),
    );
    switch (code) {
      case 'en':
        return 'Recording $date';
      case 'de':
        return 'Aufzeichnung $date';
      default:
        return 'Kayıt $date';
    }
  }

  _CarCopy _carCopy() {
    switch (resolvedLanguageCode()) {
      case 'en':
        return const _CarCopy(
          idleHint: 'Tap to start recording',
          startTitle: 'Start recording',
          speedUnit: 'km/h',
          notificationTitle: 'RideAtlas is recording',
          notificationText: 'Your ride is being tracked in the background',
        );
      case 'de':
        return const _CarCopy(
          idleHint: 'Tippen, um die Aufzeichnung zu starten',
          startTitle: 'Aufzeichnung starten',
          speedUnit: 'km/h',
          notificationTitle: 'RideAtlas zeichnet auf',
          notificationText: 'Ihre Fahrt wird im Hintergrund aufgezeichnet',
        );
      default:
        return const _CarCopy(
          idleHint: 'Kayda başlamak için dokunun',
          startTitle: 'Kayda başla',
          speedUnit: 'km/s',
          notificationTitle: 'RideAtlas kayıt yapıyor',
          notificationText: 'Rotanız arka planda kaydediliyor',
        );
    }
  }

  void dispose() {
    _recorder.removeListener(_pushState);
  }
}

class _CarCopy {
  const _CarCopy({
    required this.idleHint,
    required this.startTitle,
    required this.speedUnit,
    required this.notificationTitle,
    required this.notificationText,
  });

  final String idleHint;
  final String startTitle;
  final String speedUnit;
  final String notificationTitle;
  final String notificationText;
}
