import 'dart:async';
import 'dart:collection';
import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import '../models/track_point.dart';
import 'battery_info.dart';
import 'gps_fix_filter.dart';
import 'gpx_parser.dart';
import 'live_recording_merge.dart';
import 'native_recording.dart';

const _distance = Distance();

/// Caps Doppler speed by recent ground coverage. Indoor / multipath GPS often
/// reports a steady 2–5 km/h crawl while the phone is still; without this,
/// auto-pause never engages and the HUD shows a fake crawl. When the device
/// is actually moving, displacement speed tracks Doppler and the min is a
/// no-op. Exposed for unit tests.
double effectiveRecordingSpeedKmh({
  required double dopplerKmh,
  required double displacementKmh,
}) =>
    min(dopplerKmh, displacementKmh);


/// Live HUD / auto-pause speed for one fix.
///
/// [parked] (StickyStay still locked at a stop) forces 0 — overnight indoor
/// wander must not look like motion. A hop that is merely "within noise" of
/// the last *accepted track point* must NOT zero speed: with a 25 m track
/// gate (or sparse iPhone updates) that pattern flashes real Doppler every
/// accepted point then drops to 0 until the next one. Indoor phantom crawl
/// is already handled by [effectiveRecordingSpeedKmh]. Exposed for tests.
double recordingHudSpeedKmh({
  required bool parked,
  required double dopplerKmh,
  required double displacementKmh,
}) {
  if (parked) return 0;
  return effectiveRecordingSpeedKmh(
    dopplerKmh: dopplerKmh,
    displacementKmh: displacementKmh,
  );
}

/// Location settings for the Dart-side recording stream on platforms that
/// do **not** use [NativeRecording] (web / desktop). Android and iOS own
/// GPS natively so the screen-off / engine-freeze path cannot drop points.
///
/// Kept for the idle map preview stream on iOS (before a ride starts) and
/// for any non-native recording targets.
LocationSettings recordingLocationSettings() {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
    return AppleSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      activityType: ActivityType.otherNavigation,
      distanceFilter: 0,
      pauseLocationUpdatesAutomatically: false,
      // Ride recording itself uses [RecordingLocationManager]; this stream
      // is only the pre-start map seed. Background flags stay off here so
      // we do not run two background location clients at once.
      allowBackgroundLocationUpdates: false,
      showBackgroundLocationIndicator: false,
    );
  }
  return const LocationSettings(
    accuracy: LocationAccuracy.high,
    distanceFilter: 5,
  );
}

enum RecordingState { idle, recording, paused }

/// Why [GpsRecorder.start] failed, so the UI can show a specific message.
enum RecordingStartError {
  serviceDisabled,
  permissionDenied,

  /// Android / iOS: the OS still has the app on "while in use" location
  /// access. Screen-lock / background recording needs "Allow all the time"
  /// (Android) or "Always" (iOS).
  backgroundPermissionDenied,
}

/// Records the device's live position into a growing list of [TrackPoint]s.
///
/// On Android and iOS, GPS is collected natively ([NativeRecording]) so
/// points keep arriving while the screen is off — Dart Geolocator streams
/// freeze with the Flutter engine. Elsewhere (web / desktop) this uses
/// [Geolocator.getPositionStream] and only works while the tab/window is
/// active.
class GpsRecorder extends ChangeNotifier {
  // Stationary / traffic-light floor. Kept low so a slow walk (~3–5 km/h)
  // stays in the recording state instead of flipping into auto-pause.
  // Effective speed is Doppler capped by recent displacement (see
  // [effectiveRecordingSpeedKmh]), so indoor phantom 2–5 km/h crawls still
  // fall under this threshold once the phone isn't covering ground.
  static const _autoPauseSpeedThresholdKmh = 1.5;
  // Resume is [StickyStay]: three consecutive fixes each ≥80 m from the
  // parked spot. A single 20–40 m indoor hop must not restart the ride.
  // Just a visual "waiting" cue while genuinely stationary (traffic light,
  // junction) - separate from what counts as a "mola" (see
  // _minMolaDuration below), so making this quick doesn't affect rest
  // detection at all.
  static const _autoPauseDelay = Duration(seconds: 3);
  static const _speedSmoothingWindow = 4;
  /// How far back to look when deriving ground speed from position change.
  /// Long enough to average out a couple of jittery indoor fixes, short
  /// enough that a real walk (~3 km/h ≈ 4 m in 5 s) still looks like motion.
  static const _displacementSpeedWindow = Duration(seconds: 5);

  /// Only a stop lasting this long or more counts as an actual "mola" -
  /// shorter ones (a red light, a junction) are momentary, not rest, and
  /// riders don't want them padding out the rest-time figure or breaking up
  /// the ride into false stops. Matches the threshold
  /// [RouteGeographyAnalyzer.detectStops] uses for already-saved routes, so
  /// live and saved figures agree.
  static const _minMolaDuration = Duration(minutes: 10);

  RecordingState _state = RecordingState.idle;
  final List<TrackPoint> _points = [];
  // Kept incrementally instead of summed from _points on every read - a
  // multi-hour ride's point list keeps growing, and the record screen reads
  // distanceKm on every single GPS update (it watches this whole recorder
  // via context.watch), so a fresh full-list sum each time turns into
  // steadily worsening O(n) work per frame - the likely cause behind
  // reports of the app "closing on its own" partway through very long
  // recordings (thousands of Haversine calls a second by the end of an
  // 10+ hour ride, on the same isolate as the UI).
  double _distanceMeters = 0;
  StreamSubscription<Position>? _sub;
  StreamSubscription<Map<Object?, Object?>>? _nativeSub;
  Timer? _nativePollTimer;
  int _nativeIngestedCount = 0;
  final Set<int> _seenNativeTimeMs = {};
  DateTime? _startedAt;
  // Each completed pause (manual or auto), so only ones >= _minMolaDuration
  // count as "mola" - short ones fold back into elapsed/riding time instead
  // of their own bucket. Records the end time too, so "time since last
  // mola" can be reported.
  final List<({Duration duration, DateTime end})> _completedPauses = [];
  DateTime? _pauseStartedAt;
  double _currentSpeedKmh = 0;
  double? _currentAltitude;
  double? _currentHeading;
  bool _isAutoPaused = false;
  DateTime? _stationarySince;
  /// Fix where auto-pause engaged - used for displacement-based resume.
  LatLng? _autoPauseOrigin;
  /// Parked spot (first fix / auto-pause). Overnight GPS walks 30–80 m
  /// around the building; we stay locked here until [StickyStay] sees a
  /// confirmed leave, so evening-to-morning at home is not a 2 km "ride".
  LatLng? _stickyOrigin;
  final StickyStay _stay = StickyStay();
  /// Previous fix while auto-paused - lets the resume check reject a single
  /// glitchy fix (a multipath reflection or a moment in a pocket reporting a
  /// 1-2 km jump) that would otherwise look like real movement and end a
  /// genuine stop early.
  LatLng? _lastAutoPauseFixLatLng;
  DateTime? _lastAutoPauseFixTime;
  int? _batteryStartPercent;
  final List<double> _recentSpeedsKmh = [];
  /// Fallback anchor for displacement speed before enough track points exist
  /// inside [_displacementSpeedWindow] (first fixes / after a prune).
  LatLng? _dispSpeedOrigin;
  DateTime? _dispSpeedOriginTime;
  String _notificationTitle = 'RideAtlas';
  String _notificationText = 'Recording your ride';

  RecordingState get state => _state;
  int? get batteryStartPercent => _batteryStartPercent;

  /// Wall-clock time [start] was called, or null if idle. Unlike the track
  /// points themselves (GPS timestamps, which can be null/sparse), this is
  /// always the actual device clock reading - used to match this recording
  /// against the device's photo gallery by capture time. Stays set until
  /// [stop] or [discard] resets it, so callers must read it before calling
  /// either.
  DateTime? get startedAt => _startedAt;
  // A live view, not a copy - List.unmodifiable(_points) would allocate and
  // fill a whole new list on every single call, which is the same
  // steadily-worsening-with-ride-length cost distanceKm used to have (see
  // its comment above), for a getter that's read just as often.
  List<TrackPoint> get points => UnmodifiableListView(_points);
  bool get isRecording => _state == RecordingState.recording;
  bool get isPaused => _state == RecordingState.paused;
  bool get isIdle => _state == RecordingState.idle;
  double get currentSpeedKmh => _currentSpeedKmh;
  double? get currentAltitude => _currentAltitude;
  bool get isAutoPaused => _isAutoPaused;

  /// Live GPS heading in degrees (0-360, clockwise from north), or null
  /// until the device reports one while moving. Only updated above a small
  /// speed threshold, same as [record_screen.dart]'s own course-up map, so
  /// it doesn't jitter while stationary.
  double? get currentHeading => _currentHeading;

  /// Most recent recorded point's position, or null before the first fix.
  LatLng? get currentLatLng => _points.isEmpty ? null : _points.last.latLng;

  double get distanceKm => _distanceMeters / 1000;

  /// Active/moving duration - wall-clock time since [start] minus every
  /// pause of [_minMolaDuration] or longer, AND minus whatever pause is
  /// currently in progress (however short). Riders want this to visibly
  /// freeze the instant they stop, not just once a stop turns into a real
  /// "mola" - but a stop under [_minMolaDuration] still doesn't count as
  /// rest once it ends, so its frozen time gets folded back in then (see
  /// the jump this produces: [elapsed] holds steady while paused, then
  /// catches up by the pause's length the moment it resumes, as long as
  /// that pause stayed under the mola threshold).
  Duration get elapsed {
    final started = _startedAt;
    if (started == null) return Duration.zero;
    final now = DateTime.now();
    var result = now.difference(started) - restDuration;
    final pauseStarted = _pauseStartedAt;
    if (pauseStarted != null) {
      final currentPause = now.difference(pauseStarted);
      // Only subtract here if restDuration hasn't already counted it (it
      // starts counting in-progress pauses once they hit the threshold) -
      // otherwise this would double-subtract the same stretch.
      if (currentPause < _minMolaDuration) result -= currentPause;
    }
    return result;
  }

  /// Raw wall-clock time since [start], including every stop/pause - unlike
  /// [elapsed]. Null while idle.
  Duration? get totalDuration {
    final started = _startedAt;
    return started == null ? null : DateTime.now().difference(started);
  }

  /// Time spent on qualifying rests ([_minMolaDuration] or longer, manual or
  /// auto-pause) since [start]. Shorter stops don't count - see [elapsed].
  Duration get restDuration {
    var total = Duration.zero;
    for (final pause in _completedPauses) {
      if (pause.duration >= _minMolaDuration) total += pause.duration;
    }
    final pauseStarted = _pauseStartedAt;
    if (pauseStarted != null) {
      final current = DateTime.now().difference(pauseStarted);
      if (current >= _minMolaDuration) total += current;
    }
    return total;
  }

  /// Wall-clock time since the end of the last qualifying rest (see
  /// [restDuration]), or since [start] if there hasn't been one yet. Null
  /// while idle. Zero while currently mid-mola (an in-progress pause that
  /// has already crossed [_minMolaDuration]) - "since the last rest ended"
  /// doesn't apply while still inside it; this starts counting up again
  /// only once that pause actually ends and riding resumes.
  Duration? get timeSinceLastRest {
    final started = _startedAt;
    if (started == null) return null;
    final now = DateTime.now();
    final pauseStarted = _pauseStartedAt;
    if (pauseStarted != null && now.difference(pauseStarted) >= _minMolaDuration) {
      return Duration.zero;
    }
    DateTime? lastRestEnd;
    for (final pause in _completedPauses) {
      if (pause.duration >= _minMolaDuration) lastRestEnd = pause.end;
    }
    return now.difference(lastRestEnd ?? started);
  }

  Future<RecordingStartError?> start({
    String androidNotificationTitle = 'RideAtlas',
    String androidNotificationText = 'Recording your ride',
  }) async {
    final enabled = await Geolocator.isLocationServiceEnabled();
    if (!enabled) return RecordingStartError.serviceDisabled;

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    final needsAlways = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    if (needsAlways && permission == LocationPermission.whileInUse) {
      // Second prompt upgrades to Always / Allow all the time.
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return RecordingStartError.permissionDenied;
    }
    if (needsAlways && permission != LocationPermission.always) {
      return RecordingStartError.backgroundPermissionDenied;
    }

    _points.clear();
    _distanceMeters = 0;
    _nativeIngestedCount = 0;
    _seenNativeTimeMs.clear();
    _startedAt = DateTime.now();
    _completedPauses.clear();
    _pauseStartedAt = null;
    _currentSpeedKmh = 0;
    _currentAltitude = null;
    _currentHeading = null;
    _isAutoPaused = false;
    _stationarySince = null;
    _autoPauseOrigin = null;
    _stickyOrigin = null;
    // Fresh ride: do not sticky-lock from the first fix. Lock only on
    // auto-pause / manual pause — otherwise the first ~80–240 m of every
    // ride is dropped and HUD speed stays 0 until three 80 m leaves.
    _stay.reset();
    _stay.unlock();
    _lastAutoPauseFixLatLng = null;
    _lastAutoPauseFixTime = null;
    _recentSpeedsKmh.clear();
    _lastAcceptedSpeedKmh = null;
    _lastAcceptedSpeedTime = null;
    _dispSpeedOrigin = null;
    _dispSpeedOriginTime = null;
    _batteryStartPercent = await currentBatteryPercent();
    _notificationTitle = androidNotificationTitle;
    _notificationText = androidNotificationText;
    _state = RecordingState.recording;
    notifyListeners();

    if (NativeRecording.isSupported) {
      await NativeRecording.start(
        title: androidNotificationTitle,
        text: androidNotificationText,
        startedAtMs: _startedAt!.millisecondsSinceEpoch,
        manualPaused: false,
        batteryStartPercent: _batteryStartPercent,
      );
      _attachNativeListeners();
      unawaited(_persistSession());
    } else {
      _sub = Geolocator.getPositionStream(
        locationSettings: recordingLocationSettings(),
      ).listen(_onPosition);
    }
    return null;
  }

  /// Snapshot of timers / pause history / flags for Android process death.
  /// Track points are already on disk (JSONL); this keeps km (via points),
  /// wall-clock start, and recording-vs-paused mode consistent on reopen.
  Future<void> _persistSession() async {
    if (!NativeRecording.isSupported || isIdle) return;
    final started = _startedAt;
    if (started == null) return;
    try {
      await NativeRecording.saveSession(
        startedAtMs: started.millisecondsSinceEpoch,
        manualPaused: _state == RecordingState.paused,
        nativePaused: _state == RecordingState.paused || _isAutoPaused,
        title: _notificationTitle,
        text: _notificationText,
        batteryStartPercent: _batteryStartPercent,
        pauseStartedAtMs: _pauseStartedAt?.millisecondsSinceEpoch,
        completedPauses: [
          for (final p in _completedPauses)
            {
              'durationMs': p.duration.inMilliseconds,
              'endMs': p.end.millisecondsSinceEpoch,
            },
        ],
      );
    } catch (_) {}
  }

  void _attachNativeListeners() {
    _nativeSub?.cancel();
    _nativePollTimer?.cancel();
    _nativeSub = NativeRecording.pointStream().listen(_applyNativePoint);
    // EventChannel drops while the UI isolate is frozen; the native
    // buffer still has every fix — poll as a safety net. Matches the
    // native 2s GPS cadence so we don't wake the isolate more often.
    _nativePollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_drainNativePoints());
    });
  }

  /// Re-attaches to an Android recording that survived process death (OEM
  /// kill, swipe-away, lock-screen) — Motion GPX-style: if we were
  /// recording/paused, open continues that session; if idle, stays idle.
  /// Returns true when a session was restored.
  Future<bool> tryRestoreInterruptedSession({
    String androidNotificationTitle = 'RideAtlas',
    String androidNotificationText = 'Recording your ride',
  }) {
    // CarPlay and the home screen may both ask during launch; share one run.
    return _restoreInFlight ??= _restoreInterruptedSession(
      androidNotificationTitle: androidNotificationTitle,
      androidNotificationText: androidNotificationText,
    ).whenComplete(() => _restoreInFlight = null);
  }

  Future<bool>? _restoreInFlight;

  Future<bool> _restoreInterruptedSession({
    required String androidNotificationTitle,
    required String androidNotificationText,
  }) async {
    if (!NativeRecording.isSupported || !isIdle) return false;

    try {
      final has = await NativeRecording.hasInterruptedSession();
      if (!has) return false;

      final session = await NativeRecording.getSession();
      final running = await NativeRecording.isRunning();
      final rawPoints = running
          ? await NativeRecording.getPoints()
          : await NativeRecording.getOrphanedPoints();

      // Session file missing but leftover points from an older build —
      // still treat as an interrupted ride rather than deleting silently.
      if (session == null && rawPoints.isEmpty && !running) {
        await NativeRecording.clearOrphanedPoints();
        return false;
      }

      final title = session?.title ?? androidNotificationTitle;
      final text = session?.text ?? androidNotificationText;
      final manualPaused = session?.manualPaused ?? false;
      final nativePaused = session?.nativePaused ?? manualPaused;
      final startedAtMs = session?.startedAtMs ??
          (rawPoints.isNotEmpty
              ? (rawPoints.first['timeMs'] as num?)?.toInt()
              : null) ??
          DateTime.now().millisecondsSinceEpoch;
      final battery = session?.batteryStartPercent;

      if (!running) {
        await NativeRecording.start(
          title: title,
          text: text,
          startedAtMs: startedAtMs,
          manualPaused: manualPaused,
          batteryStartPercent: battery,
        );
        if (nativePaused) {
          await NativeRecording.setPaused(
            true,
            manualPaused: manualPaused,
          );
        }
      }

      // Prefer the snapshot taken before startForegroundService - the
      // service loads the JSONL file asynchronously, so an immediate
      // getPoints() right after start can still be empty.
      var batch = rawPoints;
      if (batch.isEmpty) {
        batch = await NativeRecording.getPoints();
      }
      _rebuildPointsFromNative(batch);
      _nativeIngestedCount = batch.length;
      _startedAt = DateTime.fromMillisecondsSinceEpoch(startedAtMs);
      _batteryStartPercent = battery;
      _notificationTitle = title;
      _notificationText = text;
      _completedPauses
        ..clear()
        ..addAll([
          for (final p in session?.completedPauses ?? const <NativeCompletedPause>[])
            (
              duration: Duration(milliseconds: p.durationMs),
              end: DateTime.fromMillisecondsSinceEpoch(p.endMs),
            ),
        ]);
      _isAutoPaused = false;
      _stationarySince = null;
      _autoPauseOrigin = null;
      _lastAutoPauseFixLatLng = null;
      _lastAutoPauseFixTime = null;
      _stay.reset();
      _stay.unlock();
      if (manualPaused) {
        _state = RecordingState.paused;
        final pauseStartMs = session?.pauseStartedAtMs;
        _pauseStartedAt = pauseStartMs != null
            ? DateTime.fromMillisecondsSinceEpoch(pauseStartMs)
            : DateTime.now();
        if (_points.isNotEmpty) {
          _stickyOrigin = _points.last.latLng;
          _stay.lock();
        }
      } else {
        _state = RecordingState.recording;
        // Auto-pause may have left nativePaused true without manual pause —
        // keep GPS slow until motion resumes, but Dart stays "recording".
        if (nativePaused && !manualPaused) {
          _isAutoPaused = true;
          final pauseStartMs = session?.pauseStartedAtMs;
          _pauseStartedAt = pauseStartMs != null
              ? DateTime.fromMillisecondsSinceEpoch(pauseStartMs)
              : DateTime.now();
          if (_points.isNotEmpty) {
            _autoPauseOrigin = _points.last.latLng;
            _stickyOrigin = _autoPauseOrigin;
            _stay.lock();
          }
        } else {
          _pauseStartedAt = null;
        }
      }
      _attachNativeListeners();
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _drainNativePoints() async {
    if (!NativeRecording.isSupported || _state == RecordingState.idle) return;
    try {
      final batch = await NativeRecording.getPointsSince(_nativeIngestedCount);
      for (final raw in batch) {
        _applyNativePoint(raw);
        _nativeIngestedCount++;
      }
    } catch (_) {}
  }

  void _applyNativePoint(Map<Object?, Object?> raw) {
    final lat = (raw['latitude'] as num?)?.toDouble();
    final lng = (raw['longitude'] as num?)?.toDouble();
    if (lat == null || lng == null) return;
    final timeMs = (raw['timeMs'] as num?)?.toInt();
    if (timeMs != null && !_seenNativeTimeMs.add(timeMs)) return;

    final altitude = (raw['altitude'] as num?)?.toDouble() ?? 0;
    final speedMs = (raw['speed'] as num?)?.toDouble() ?? 0;
    final bearing = (raw['bearing'] as num?)?.toDouble() ?? 0;
    _onPosition(
      Position(
        longitude: lng,
        latitude: lat,
        timestamp: timeMs != null
            ? DateTime.fromMillisecondsSinceEpoch(timeMs, isUtc: true)
            : DateTime.now(),
        accuracy: (raw['accuracy'] as num?)?.toDouble() ?? 0,
        altitude: altitude,
        altitudeAccuracy: 0,
        heading: bearing,
        headingAccuracy: 0,
        speed: speedMs,
        speedAccuracy: 0,
      ),
    );
  }

  double _smoothedSpeedKmh(double reading) {
    _recentSpeedsKmh.add(reading);
    if (_recentSpeedsKmh.length > _speedSmoothingWindow) {
      _recentSpeedsKmh.removeAt(0);
    }
    return _recentSpeedsKmh.reduce((a, b) => a + b) / _recentSpeedsKmh.length;
  }

  /// Ground speed implied by how far [here] moved over
  /// [_displacementSpeedWindow]. Returns a large value when the window is
  /// too short to judge, so Doppler is left uncapped for the first second.
  ///
  /// While auto-paused no track points are appended, so this falls back to a
  /// rolling probe: every window it re-anchors and reports crow-flies speed
  /// over that window (indoor wander stays low; a real walk-away does not).
  double _displacementSpeedKmh(LatLng here, DateTime time) {
    LatLng? origin;
    DateTime? originTime;
    final cutoff = time.subtract(_displacementSpeedWindow);
    for (var i = _points.length - 1; i >= 0; i--) {
      final t = _points[i].time;
      if (t == null) continue;
      if (t.isBefore(cutoff)) break;
      origin = _points[i].latLng;
      originTime = t;
    }
    if (origin == null || originTime == null) {
      final probeOrigin = _dispSpeedOrigin;
      final probeTime = _dispSpeedOriginTime;
      if (probeOrigin == null || probeTime == null) {
        _dispSpeedOrigin = here;
        _dispSpeedOriginTime = time;
        return 999;
      }
      if (time.difference(probeTime) > _displacementSpeedWindow) {
        final meters = _distance(probeOrigin, here);
        final speedKmh =
            (meters / _displacementSpeedWindow.inSeconds) * 3.6;
        _dispSpeedOrigin = here;
        _dispSpeedOriginTime = time;
        return speedKmh;
      }
      origin = probeOrigin;
      originTime = probeTime;
    } else {
      _dispSpeedOrigin = origin;
      _dispSpeedOriginTime = originTime;
    }
    final dtSeconds = time.difference(originTime).inMilliseconds / 1000.0;
    if (dtSeconds < 1.0) return 999;
    return (_distance(origin, here) / dtSeconds) * 3.6;
  }

  /// Rejects a speed reading that implies physically implausible
  /// acceleration/deceleration since the last accepted one (a GPS glitch -
  /// a single bad fix or a momentary Doppler misread - not real riding),
  /// keeping the last good value instead of a spike. Generous enough
  /// (~8 m/s^2) to allow genuine hard acceleration/braking through.
  static const _maxAccelerationKmhPerSec = 30.0;
  double? _lastAcceptedSpeedKmh;
  DateTime? _lastAcceptedSpeedTime;

  double _plausibleSpeedKmh(double rawKmh, DateTime time) {
    final lastKmh = _lastAcceptedSpeedKmh;
    final lastTime = _lastAcceptedSpeedTime;
    if (lastKmh != null && lastTime != null) {
      final dtSeconds = time.difference(lastTime).inMilliseconds / 1000.0;
      if (dtSeconds > 0 &&
          (rawKmh - lastKmh).abs() > _maxAccelerationKmhPerSec * dtSeconds) {
        return lastKmh;
      }
    }
    _lastAcceptedSpeedKmh = rawKmh;
    _lastAcceptedSpeedTime = time;
    return rawKmh;
  }

  /// Hard teleport ceiling while recording — same as
  /// [maxPlausibleTrackSpeedKmh]. Isolated >120 km/h hops are cleaned by
  /// [_pruneGpsGlitchPoints] once the next fix arrives (need two hops to
  /// tell a lone glitch from sustained highway speed).

  /// How many recent points to re-scan for spike-and-return glitches after
  /// each fix ([findExcursionPointIndices] lookahead is ~150).
  static const _glitchPruneWindow = 220;

  /// Full-track glitch sweep every N accepted points so an old spike outside
  /// the recent window still gets cleaned once the return pattern is visible.
  static const _glitchFullScanInterval = 40;

  /// Cap on how many of the most recent points a "full" sweep re-scans.
  /// Without this, scanning the *entire* ride from the start on every sweep
  /// turns into ever-growing main-isolate work as a long recording keeps
  /// going (each sweep costs roughly current-length x lookahead) - the
  /// likely cause of reports of the map/UI locking up partway through
  /// multi-hour, multi-thousand-point rides. A spike further back than this
  /// has already been through the window scan on every point since, so
  /// capping the sweep keeps its cost constant instead of growing with the
  /// whole ride.
  static const _glitchFullScanMaxPoints = 3000;

  bool _isPlausiblePoint(LatLng latLng, DateTime time) {
    if (_points.isEmpty) return true;
    final last = _points.last;
    final lastTime = last.time;
    if (lastTime == null) return true;
    final dtSeconds = time.difference(lastTime).inMilliseconds / 1000.0;
    if (dtSeconds <= 0) return true;
    final meters = _distance(last.latLng, latLng);
    final impliedKmh = (meters / dtSeconds) * 3.6;
    return impliedKmh <= maxPlausibleTrackSpeedKmh;
  }

  void _recomputeDistanceMeters() {
    _distanceMeters = 0;
    for (var i = 1; i < _points.length; i++) {
      _distanceMeters += _distance(_points[i - 1].latLng, _points[i].latLng);
    }
  }

  /// Drops GPS spike-and-return clusters live — same rules as saved-route
  /// cleanup ([filterImplausiblePoints]), so the red line does not shoot out
  /// to a wrong fix and snap back minutes later.
  void _pruneGpsGlitchPoints({required bool fullScan}) {
    if (_points.length < 4) return;
    final before = _points.length;
    final scanWindow = fullScan ? _glitchFullScanMaxPoints : _glitchPruneWindow;
    final start = _points.length > scanWindow ? _points.length - scanWindow : 0;
    final flagged = findImplausiblePointIndices(_points.sublist(start))
        .map((i) => i + start)
        .toSet();
    if (flagged.isEmpty) return;
    final kept = [
      for (var i = 0; i < _points.length; i++)
        if (!flagged.contains(i)) _points[i],
    ];
    _points
      ..clear()
      ..addAll(kept);
    if (_points.length == before) return;
    _recomputeDistanceMeters();
  }

  void _onPosition(Position pos) {
    if (_state != RecordingState.recording) return;

    final here = LatLng(pos.latitude, pos.longitude);
    final rawSpeedKmh = (pos.speed.isFinite && pos.speed > 0)
        ? pos.speed * 3.6
        : 0.0;
    final speedKmh = _plausibleSpeedKmh(rawSpeedKmh, pos.timestamp);
    // Sticky origin: first fix / auto-pause spot. Overnight indoor GPS
    // walks 30–80 m around the building all night; that is still "here"
    // until three consecutive fixes are each ≥80 m away.
    _stickyOrigin ??= here;
    final parked = _stay.consider(
      metersFromOrigin: _distance(_stickyOrigin!, here),
      accuracyMeters: pos.accuracy,
    );
    final hopFromLast =
        _points.isEmpty ? 0.0 : _distance(_points.last.latLng, here);
    // Track thinning only — must not drive HUD speed (see
    // [recordingHudSpeedKmh]). While sticky-locked, every fix is "noise"
    // for the track; while riding, drop jitter inside the accuracy circle
    // with a small floor (not the 25 m overnight gate — that made rides
    // accept a point every ~25 m and flash speed in between).
    final hopIsNoise = parked ||
        (_points.isNotEmpty &&
            isGpsHopWithinNoise(
              meters: hopFromLast,
              accuracyMeters: pos.accuracy,
              // Riding: thin jitter only. Overnight 25 m floor stays on
              // StickyStay-locked stops via [parked] above.
              minMeters: 5,
            ));
    final displacementKmh =
        parked ? 0.0 : _displacementSpeedKmh(here, pos.timestamp);
    final smoothedDopplerKmh =
        _smoothedSpeedKmh(parked ? 0.0 : speedKmh);
    final smoothedSpeedKmh = recordingHudSpeedKmh(
      parked: parked,
      dopplerKmh: smoothedDopplerKmh,
      displacementKmh: displacementKmh,
    );
    // HUD: parked → 0; otherwise Doppler capped by displacement. Never
    // zero just because this hop is too small to append to the track.
    _currentSpeedKmh = recordingHudSpeedKmh(
      parked: parked,
      dopplerKmh: speedKmh,
      displacementKmh: displacementKmh,
    );
    if (!parked) {
      _currentAltitude = pos.altitude;
    }
    if (pos.heading.isFinite && pos.heading >= 0 && smoothedSpeedKmh > 3) {
      _currentHeading = pos.heading;
    }

    if (_isAutoPaused) {
      _autoPauseOrigin ??= here;

      // A single fix that implies an impossible speed since the previous
      // one (same cap as the recording-side glitch filter) is a GPS glitch,
      // not the rider actually moving 1-2 km in a couple of seconds -
      // ignore it for resume purposes and keep waiting instead of ending
      // the stop.
      final prevFixLatLng = _lastAutoPauseFixLatLng;
      final prevFixTime = _lastAutoPauseFixTime;
      _lastAutoPauseFixLatLng = here;
      _lastAutoPauseFixTime = pos.timestamp;
      if (prevFixLatLng != null && prevFixTime != null) {
        final dtSeconds =
            pos.timestamp.difference(prevFixTime).inMilliseconds / 1000.0;
        if (dtSeconds > 0) {
          final impliedKmh =
              (_distance(prevFixLatLng, here) / dtSeconds) * 3.6;
          if (impliedKmh > maxPlausibleTrackSpeedKmh) {
            notifyListeners();
            return;
          }
        }
      }

      // A single 20–40 m hop used to resume and then write the overnight
      // scribble. Only a confirmed leave (StickyStay unlocked) resumes.
      if (parked) {
        notifyListeners();
        return;
      }
      _isAutoPaused = false;
      _stationarySince = null;
      _autoPauseOrigin = null;
      _stickyOrigin = here;
      _lastAutoPauseFixLatLng = null;
      _lastAutoPauseFixTime = null;
      final pauseStarted = _pauseStartedAt;
      if (pauseStarted != null) {
        final now = DateTime.now();
        _completedPauses.add((duration: now.difference(pauseStarted), end: now));
        _pauseStartedAt = null;
      }
      // Back to the fast/high-accuracy GPS cadence now that the ride
      // has actually resumed - see the matching setPaused(true) below.
      if (NativeRecording.isSupported) {
        unawaited(NativeRecording.setPaused(false, manualPaused: false));
        unawaited(_persistSession());
      }
    } else if (smoothedSpeedKmh < _autoPauseSpeedThresholdKmh) {
      _stationarySince ??= DateTime.now();
      if (DateTime.now().difference(_stationarySince!) >= _autoPauseDelay) {
        _isAutoPaused = true;
        _pauseStartedAt = DateTime.now();
        _autoPauseOrigin = LatLng(pos.latitude, pos.longitude);
        _stickyOrigin = _autoPauseOrigin;
        _stay.lock();
        // Slows the native GPS request cadence while genuinely stationary
        // (see RecordingLocationService.buildLocationRequest) - auto-pause
        // was previously a display-only/recording filter that left GPS
        // polling at full rate the whole time, burning battery identically
        // whether the rider was moving or sitting at a light.
        if (NativeRecording.isSupported) {
          unawaited(NativeRecording.setPaused(true, manualPaused: false));
          unawaited(_persistSession());
        }
        notifyListeners();
        return;
      }
    } else {
      _stationarySince = null;
    }

    // Coastal multipath often reports a large accuracy circle while the
    // fix jumps tens of metres toward open water. Keep the HUD update
    // above, but do not append those hops to the red line.
    final accuracyTooPoorForHop = _points.isNotEmpty &&
        pos.accuracy.isFinite &&
        pos.accuracy > 40 &&
        hopFromLast > 35;

    if (_isPlausiblePoint(here, pos.timestamp) &&
        (_points.isEmpty || !hopIsNoise) &&
        !accuracyTooPoorForHop) {
      _points.add(
        TrackPoint(
          latLng: here,
          elevation: pos.altitude,
          time: pos.timestamp,
        ),
      );
      final countAfterAdd = _points.length;
      _pruneGpsGlitchPoints(
        fullScan: countAfterAdd % _glitchFullScanInterval == 0,
      );
      if (_points.length == countAfterAdd && countAfterAdd > 1) {
        _distanceMeters += _distance(
          _points[countAfterAdd - 2].latLng,
          _points[countAfterAdd - 1].latLng,
        );
      }
    }
    notifyListeners();
  }

  void pause() {
    if (_state != RecordingState.recording) return;
    _state = RecordingState.paused;
    _pauseStartedAt ??= DateTime.now();
    if (_points.isNotEmpty) {
      _stickyOrigin = _points.last.latLng;
      _stay.lock();
    }
    if (NativeRecording.isSupported) {
      unawaited(NativeRecording.setPaused(true, manualPaused: true));
      unawaited(_persistSession());
    }
    notifyListeners();
  }

  void resume() {
    if (_state != RecordingState.paused) return;
    final pauseStarted = _pauseStartedAt;
    if (pauseStarted != null) {
      final now = DateTime.now();
      _completedPauses.add((duration: now.difference(pauseStarted), end: now));
      _pauseStartedAt = null;
    }
    _isAutoPaused = false;
    _stationarySince = null;
    _autoPauseOrigin = null;
    _stickyOrigin = null;
    _stay.unlock();
    _lastAutoPauseFixLatLng = null;
    _lastAutoPauseFixTime = null;
    _dispSpeedOrigin = null;
    _dispSpeedOriginTime = null;
    _state = RecordingState.recording;
    if (NativeRecording.isSupported) {
      unawaited(NativeRecording.setPaused(false, manualPaused: false));
      unawaited(_persistSession());
    }
    notifyListeners();
  }

  /// Folds an external track into this unfinished session: for every local
  /// calendar day present in [incoming], existing live points on that day
  /// are replaced; other days are kept. Sorts by GPS time, rewrites the
  /// Android JSONL when supported, and leaves the session **paused** so the
  /// rider can check the map before resuming.
  ///
  /// Returns a no-op result (empty [LiveRecordingMergeResult.replacedDays])
  /// when [incoming] has no timed points. Throws if the recorder is idle.
  Future<LiveRecordingMergeResult> mergeExternalPoints(
    List<TrackPoint> incoming,
  ) async {
    if (isIdle) {
      throw StateError('Cannot merge into an idle recording');
    }

    // Pull any buffered native fixes while still unlocked, then pause so
    // Android stops appending during the JSONL rewrite and the rider can
    // review before resuming. Pausing first would sticky-lock and drop the
    // drained hops as "noise".
    if (NativeRecording.isSupported) {
      await _drainNativePoints();
    }
    if (isRecording) {
      pause();
    }

    final result = mergePointsReplacingImportedDays(
      existing: List<TrackPoint>.from(_points),
      incoming: incoming,
    );
    if (result.replacedDays.isEmpty) {
      notifyListeners();
      return result;
    }

    await _installMergedPoints(result.points);
    return result;
  }

  /// Installs a precomputed full track (e.g. [replaceSingleCalendarDay]) into
  /// the live buffer and Android JSONL. Leaves the session paused.
  Future<void> installMergedPoints(List<TrackPoint> points) async {
    if (isIdle) {
      throw StateError('Cannot install into an idle recording');
    }
    if (NativeRecording.isSupported) {
      await _drainNativePoints();
    }
    if (isRecording) {
      pause();
    }
    await _installMergedPoints(points);
  }

  Future<void> _installMergedPoints(List<TrackPoint> points) async {
    _points
      ..clear()
      ..addAll(points);
    _recomputeDistanceMeters();
    _seenNativeTimeMs
      ..clear()
      ..addAll([
        for (final p in _points)
          if (p.time != null) p.time!.toUtc().millisecondsSinceEpoch,
      ]);

    DateTime? earliestGps;
    for (final p in _points) {
      final t = p.time;
      if (t == null) continue;
      if (earliestGps == null || t.isBefore(earliestGps)) earliestGps = t;
    }
    if (earliestGps != null) {
      final localStart = earliestGps.toLocal();
      if (_startedAt == null || localStart.isBefore(_startedAt!)) {
        _startedAt = localStart;
      }
    }

    if (_points.isNotEmpty) {
      _currentAltitude = _points.last.elevation;
    }

    if (NativeRecording.isSupported) {
      final maps = <Map<String, Object?>>[
        for (final p in _points)
          {
            'latitude': p.latLng.latitude,
            'longitude': p.latLng.longitude,
            'altitude': p.elevation ?? 0.0,
            'speed': 0.0,
            'bearing': 0.0,
            'timeMs': p.time?.toUtc().millisecondsSinceEpoch ?? 0,
            'accuracy': 0.0,
          },
      ];
      try {
        await NativeRecording.replaceAllPoints(maps);
        _nativeIngestedCount = maps.length;
      } catch (_) {
        _nativeIngestedCount = maps.length;
      }
      unawaited(_persistSession());
    }

    notifyListeners();
  }

  /// Ends the session and returns the recorded points, resetting to idle.
  Future<List<TrackPoint>> stop() async {
    if (NativeRecording.isSupported) {
      try {
        final batch = await NativeRecording.stop();
        // Authoritative rebuild: includes every fix collected while Flutter
        // was frozen with the screen off.
        _rebuildPointsFromNative(batch);
      } catch (_) {
        await _drainNativePoints();
        try {
          await NativeRecording.discard();
        } catch (_) {}
      }
    }
    final result = List<TrackPoint>.from(_points);
    _reset();
    return result;
  }

  void _rebuildPointsFromNative(List<Map<Object?, Object?>> batch) {
    // Do not re-run live auto-pause on a historical burst (wall-clock
    // delays would be wrong). Still drop hops inside the GPS accuracy
    // circle — the same indoor-wander gate as [_onPosition] — so saving
    // after a screen-off session cannot restore kilometres of home jitter.
    _points.clear();
    _distanceMeters = 0;
    _seenNativeTimeMs.clear();
    _isAutoPaused = false;
    _stationarySince = null;
    _autoPauseOrigin = null;
    _stickyOrigin = null;
    // Historical burst is not a live stop — do not sticky-lock from the
    // first fix or the start of every saved ride is eaten (~80 m+). Indoor
    // overnight scribble is kept out live via auto-pause; here only the
    // hop-within-noise gate remains.
    _stay.reset();
    _stay.unlock();
    _lastAutoPauseFixLatLng = null;
    _lastAutoPauseFixTime = null;
    _recentSpeedsKmh.clear();
    _dispSpeedOrigin = null;
    _dispSpeedOriginTime = null;
    for (final raw in batch) {
      final lat = (raw['latitude'] as num?)?.toDouble();
      final lng = (raw['longitude'] as num?)?.toDouble();
      if (lat == null || lng == null) continue;
      final timeMs = (raw['timeMs'] as num?)?.toInt();
      if (timeMs != null && !_seenNativeTimeMs.add(timeMs)) continue;
      final altitude = (raw['altitude'] as num?)?.toDouble();
      final speedMs = (raw['speed'] as num?)?.toDouble() ?? 0;
      final accuracy = (raw['accuracy'] as num?)?.toDouble() ?? 0;
      final latLng = LatLng(lat, lng);
      if (_points.isNotEmpty) {
        final hop = _distance(_points.last.latLng, latLng);
        if (isGpsHopWithinNoise(
          meters: hop,
          accuracyMeters: accuracy,
          minMeters: 5,
        )) {
          continue;
        }
        _distanceMeters += hop;
      }
      _points.add(
        TrackPoint(
          latLng: latLng,
          elevation: altitude,
          time: timeMs != null
              ? DateTime.fromMillisecondsSinceEpoch(timeMs, isUtc: true)
              : null,
        ),
      );
      _currentSpeedKmh = speedMs > 0 ? speedMs * 3.6 : 0;
      _currentAltitude = altitude;
    }
    final cleaned = filterImplausiblePoints(_points);
    if (cleaned.length != _points.length) {
      _points
        ..clear()
        ..addAll(cleaned);
      _recomputeDistanceMeters();
    }
  }

  Future<void> discard() async {
    if (NativeRecording.isSupported) {
      try {
        await NativeRecording.discard();
      } catch (_) {}
    }
    _reset();
  }

  void _reset() {
    _sub?.cancel();
    _sub = null;
    _nativeSub?.cancel();
    _nativeSub = null;
    _nativePollTimer?.cancel();
    _nativePollTimer = null;
    _nativeIngestedCount = 0;
    _seenNativeTimeMs.clear();
    _points.clear();
    _distanceMeters = 0;
    _startedAt = null;
    _pauseStartedAt = null;
    _completedPauses.clear();
    _currentSpeedKmh = 0;
    _currentAltitude = null;
    _currentHeading = null;
    _isAutoPaused = false;
    _stationarySince = null;
    _autoPauseOrigin = null;
    _stickyOrigin = null;
    _stay.reset();
    _lastAutoPauseFixLatLng = null;
    _lastAutoPauseFixTime = null;
    _recentSpeedsKmh.clear();
    _lastAcceptedSpeedKmh = null;
    _lastAcceptedSpeedTime = null;
    _dispSpeedOrigin = null;
    _dispSpeedOriginTime = null;
    _batteryStartPercent = null;
    _notificationTitle = 'RideAtlas';
    _notificationText = 'Recording your ride';
    _state = RecordingState.idle;
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _nativeSub?.cancel();
    _nativePollTimer?.cancel();
    super.dispose();
  }
}
