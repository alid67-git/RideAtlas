import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:hive/hive.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:photo_manager/photo_manager.dart' hide LatLng;
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../l10n/gen/app_localizations.dart';
import '../l10n/import_errors.dart';
import '../models/base_map_style.dart';
import '../models/gpx_route.dart';
import '../models/route_photo.dart';
import '../models/track_point.dart';
import '../models/waypoint.dart';
import '../repositories/advanced_mode_controller.dart';
import '../repositories/daily_drive_backup_controller.dart';
import '../repositories/live_stats_layout_controller.dart';
import '../repositories/photo_repository.dart';
import '../repositories/route_repository.dart';
import '../repositories/vehicle_icon_controller.dart';
import '../services/backup_folder_bridge.dart';
import '../services/battery_info.dart';
import '../services/battery_optimization.dart';
import '../services/daily_analysis.dart';
import '../services/day_export.dart';
import '../services/exif_gps.dart';
import '../services/gallery_scan.dart';
import '../services/gps_recorder.dart';
import '../services/live_location.dart';
import '../services/live_recording_merge.dart';
import '../services/gpx_parser.dart';
import '../services/app_update_controller.dart';
import '../services/map_camera_fit.dart';
import '../services/track_heading.dart';
import '../services/track_display_loader.dart';
import '../services/track_display_simplify.dart';
import '../services/recording_name.dart';
import '../services/run_day_export.dart'
    show exportSingleCalendarDay, pickExportFormat, runPreparedDayExport;
import '../services/track_io.dart';
import '../widgets/app_update_ui.dart';
import '../widgets/busy_progress_dialog.dart';
import '../widgets/day_detail_sheet.dart';
import '../widgets/day_export_dialog.dart';
import '../widgets/heading_cone.dart';
import '../widgets/recording_indicator.dart';
import '../widgets/route_picker_dialog.dart';
import '../widgets/satellite_count_badge.dart';
import '../widgets/vehicle_marker.dart';
import '../widgets/route_photo_strip.dart' show PhotoViewerDialog;
import '../widgets/map_attribution.dart';
import 'analysis_sheet.dart' show AnalysisStatCard;
import 'location_picker_screen.dart';
import 'map_screen.dart' show MapStylePickerDialog, buildTrackPolylines;
import 'ride_photo_picker_screen.dart';
import 'settings_screen.dart';

const _metaBoxName = 'rideatlas_meta';
const _mapStyleKey = 'base_map_style_id';
const _recordShowMapKey = 'record_show_map';
const _recordOverlayRouteIdsKey = 'record_overlay_route_ids';
const _annotationUuid = Uuid();

/// True on native Android (foreground service) and native iOS (Core Location
/// background mode + Always permission). Everywhere else (web, desktop)
/// recording only continues while this screen is the active, visible tab/app.
final _supportsBackgroundRecording = !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Records a ride live using [GpsRecorder] and, once finished, saves it
/// through the same import pipeline as a regular GPX file. [GpsRecorder]
/// lives above the Navigator (see main.dart's providers), so leaving this
/// screen - back button, navigating elsewhere - never stops a recording in
/// progress; [RecordingIndicatorOverlay] shows a floating pill back to it
/// from anywhere in the app. On Android the recording survives minimize via a
/// foreground service; on iOS it continues with Location → Always (blue
/// status bar indicator). Elsewhere it only runs while a tab/window stays
/// open — see AppLocalizations.recordingForegroundNotice.
class RecordScreen extends StatefulWidget {
  const RecordScreen({
    super.key,
    this.initialShowMap = false,
    this.showResumedBanner = false,
    this.useSavedPagePreference = true,
    this.initialCenter,
  });

  /// When returning from home/list while a ride is already running: `true`
  /// opens the live map with the track; `false` opens the text/stats page
  /// (unless [useSavedPagePreference] restores the rider's last Data/Map choice).
  final bool initialShowMap;

  /// Shows a brief centered "recording resumed" flash after an interrupted
  /// session was restored - auto-dismisses, no tap required.
  final bool showResumedBanner;

  /// When true (default), the last Data/Map page is restored from Hive.
  /// [initialShowMap] still wins when this is false (e.g. home locate).
  final bool useSavedPagePreference;

  /// Seed camera from the home map's last GPS fix so the record screen does
  /// not open on the ocean fallback (blank white look) while live GPS catches up.
  final LatLng? initialCenter;

  @override
  State<RecordScreen> createState() => _RecordScreenState();
}

class _RecordScreenState extends State<RecordScreen>
    with TickerProviderStateMixin {
  /// How much bigger than the vehicle marker itself the heading cone's
  /// bounding box is, so the cone has room to fan out beyond the icon.
  static const _coneMarkerScale = 2.3;

  final _mapController = MapController();

  /// Bumped to remount [TileLayer] after delayed kicks if the first attach
  /// still left a blank white map (common after home record / locate push).
  int _tileLayerEpoch = 0;

  late final AnimationController _rotationController;

  /// Drives the info page's slowly-breathing background gradient/glow - a
  /// single continuous ticker (hence [TickerProviderStateMixin] instead of
  /// [SingleTickerProviderStateMixin], since [_rotationController] already
  /// needs one) reused for both the gradient shift and the glow blobs'
  /// opacity pulse, so they stay in sync.
  late final AnimationController _bgController;
  double? _lastAcceptedHeading;
  DateTime? _lastAcceptedHeadingTime;
  Timer? _tickTimer;
  /// Clock-only tick so the duration label advances without rebuilding
  /// [FlutterMap] (a full-screen setState every second was tearing down
  /// tiles/polylines and locking the recording map after a couple minutes).
  final _clockTick = ValueNotifier<int>(0);
  final _overlayPolylines = ValueNotifier<List<Polyline>>(const []);
  final _headingListenable = ValueNotifier<double?>(null);
  List<LatLng> _liveLineCache = [];
  /// Parallel to [_liveLineCache]: calendar day number for each vertex.
  List<int> _liveLineDayNumbers = [];
  int _liveLineCacheCount = 0;
  /// Display-simplified red line (capped); rebuilt on a throttle while recording.
  List<LatLng> _liveDisplayLine = [];
  int _liveDisplayLineSourceCount = -1;
  DateTime? _lastLiveDisplaySimplifyAt;
  /// Cached day-colored polylines (breakdown / single-day filter).
  List<Polyline> _liveBreakdownPolys = const [];
  int _liveBreakdownPolysStamp = -1;
  DateTime? _lastLiveBreakdownBuildAt;
  /// Calendar-day split of the live track (incremental while points append).
  List<DayStats> _liveDays = const [];
  int _liveDaysPointCount = -1;
  /// Last time driven-km stats were recomputed for the current live day.
  DateTime? _lastLiveDayStatsAt;
  static const _liveDayStatsInterval = Duration(seconds: 12);
  /// null = all days; otherwise only these day numbers (same as RouteMapScreen).
  Set<int>? _liveVisibleDayNumbers;
  /// Day chip strip under mini stats — toggled by the Ruta (route) button.
  bool _showLiveDayChips = false;
  /// Multi-day live track starts as one red line; tap the red line (or open
  /// chips via Ruta) to expand into day-colored segments + labels.
  bool _liveDayBreakdownMode = false;
  /// Advanced: day badge parked at the last track tap (tap badge → filter).
  DayStats? _trackTapDay;
  LatLng? _trackTapDayPoint;
  bool _starting = false;
  bool _saving = false;

  /// True once recording has started and the rider has switched to the map
  /// page (see [_buildInfoPage]/[_buildMapPage]). Recording always opens on
  /// the data page; the only Data ↔ Map switch is the bottom-left button.
  /// Top-left is track management only (no back). Idle still shows a back
  /// button so the rider can leave before starting. [initialShowMap] opens
  /// the map when returning mid-ride (e.g. home locate).
  bool _showMap = false;

  /// Brief centered flash after an interrupted recording was restored.
  bool _showResumedFlash = false;
  Timer? _resumedFlashTimer;

  /// Route id whose name label is currently shown (tap track to toggle).
  /// Live recording uses the sentinel [_liveTrackLabelId].
  String? _labeledTrackId;
  static const _liveTrackLabelId = '__live__';
  LatLng? _labeledTrackPoint;
  String? _labeledTrackName;

  /// Overlay tracks with identity (for tap-to-name + photo pins).
  final List<_OverlayTrack> _overlayTracks = [];

  /// Same Hive-backed base map style as the home / route map screens, so
  /// picking Topo (or satellite, dark, ...) on any map sticks everywhere -
  /// including the live recording map, which previously always forced
  /// street tiles.
  BaseMapStyle _mapStyle = kBaseMapStyles.first;

  /// Optional saved GPX routes drawn under the live track so the rider can
  /// follow / compare against a previous ride. Empty until they pick some.
  Set<String> _referenceRouteIds = {};

  GpsRecorder get _recorder => context.read<GpsRecorder>();

  /// Whether the FlutterMap is currently the visible page. Idle always
  /// shows the map (see [build]); once recording, [_showMap] tracks the
  /// rider's info/map toggle. Camera work (centering, course-up follow)
  /// only makes sense while this is true - [_showMap] alone misses the
  /// idle case, which left the idle map stuck wherever it opened.
  bool get _mapVisible => _showMap || _recorder.isIdle;

  /// Idle map position comes from a Dart [Geolocator] stream. Once a
  /// recording has track points, course-up follow is driven by the same
  /// [GpsRecorder] tip that draws the red line (last 2–3 points → location
  /// + heading). Using a second GPS stream for the camera while the line
  /// came from native FGS made the tip creep up-screen then "flow down"
  /// as the camera tween chased a different fix.
  StreamSubscription<Position>? _liveLocationSub;
  LatLng? _currentLocation;
  bool _centeredOnce = false;

  /// Point-count at the last track-driven follow update - skip no-op
  /// [GpsRecorder] notifies (timer ticks, pause flags, …).
  int _lastFollowPointCount = 0;
  GpsRecorder? _recorderListened;

  /// Where the vehicle marker is actually drawn. While course-up follow is
  /// active this is driven by the *same* tween as the camera (see
  /// [_animateCameraTo]) so the marker stays glued to the screen center
  /// instead of jumping ahead of the gliding camera on every GPS fix -
  /// that desync was the long-standing "creeps up the screen, then flows
  /// back down" pumping motion: the marker snapped to the new fix
  /// instantly (up-screen, since travel direction points up) while the
  /// camera took ~2s to catch up (dragging it back down). A ValueNotifier
  /// rather than setState keeps the per-frame updates scoped to the
  /// MarkerLayer alone.
  final _markerLocation = ValueNotifier<LatLng?>(null);

  /// The in-flight camera animation, tracked so a new GPS fix can detach
  /// the previous one before starting its own. Previously cleanup relied
  /// on `forward().whenComplete(...)`, which never fires for an animation
  /// that gets stopped mid-flight - and with a fix every ~2s retargeting a
  /// ~2s glide, essentially *every* animation was stopped mid-flight, so
  /// stale listeners piled up on the shared controller for the entire
  /// ride (thousands per hour), each still writing its outdated camera
  /// position every frame: wasted CPU/heat and visible fighting/stutter.
  CurvedAnimation? _cameraAnimation;
  VoidCallback? _cameraAnimationListener;

  /// How many track points had been recorded at the moment of the last
  /// mid-ride save, or -1 if this session hasn't been saved yet. Reset asks
  /// for confirmation only when there's data newer than the last save.
  int _savedPointCount = -1;

  /// Notes / photos dropped on the live track during this session. Exported
  /// as GPX waypoints + [PhotoRepository] attachments on save, then cleared.
  final List<_SessionAnnotation> _sessionAnnotations = [];

  /// GPS course-over-ground in degrees (0-360, clockwise from north), from
  /// the same position stream - null until the device reports one (it
  /// needs to actually be moving to be meaningful).
  double? _currentHeading;

  /// True while the map should keep auto-centering on the live position,
  /// rotated to keep the direction of travel pointing up (course-up), like
  /// a normal navigation app. Any user-driven map interaction (drag, pinch,
  /// fling, ...) turns this off, so panning around to look at the
  /// surroundings isn't constantly fought by the auto-follow; the recenter
  /// button turns it back on (see [_recenter]).
  bool _followMe = true;

  /// Whether a [MapEvent] represents the rider actually touching/panning
  /// the map, as opposed to flutter_map's own internal bookkeeping events
  /// (constructing the map fresh when switching from the info page back to
  /// the map tab fires a [MapEventSource.nonRotatedSizeChange] the instant
  /// it's laid out, for one) - those aren't gestures and shouldn't silently
  /// cancel course-up follow the way a real drag/pinch should. This was the
  /// actual root cause behind the map seemingly refusing to rotate to
  /// course-up: follow mode was being turned off on essentially every
  /// screen switch, well before the rider ever touched anything.
  static bool _isUserMapGesture(MapEventSource source) {
    switch (source) {
      case MapEventSource.dragStart:
      case MapEventSource.onDrag:
      case MapEventSource.dragEnd:
      case MapEventSource.multiFingerGestureStart:
      case MapEventSource.onMultiFinger:
      case MapEventSource.multiFingerEnd:
      case MapEventSource.flingAnimationController:
      case MapEventSource.doubleTapZoomAnimationController:
      case MapEventSource.scrollWheel:
      case MapEventSource.cursorKeyboardRotation:
        return true;
      default:
        return false;
    }
  }

  late final StreamSubscription<MapEvent> _mapEventSub;

  @override
  void initState() {
    super.initState();
    recordScreenVisible.value = true;
    // Seed before first build so a return-from-home locate opens the map
    // with the live track instead of the info page. Preference load may
    // still override this when [useSavedPagePreference] is true.
    _showMap = widget.initialShowMap;
    _currentLocation = widget.initialCenter;
    if (_currentLocation != null) {
      _markerLocation.value = _currentLocation;
    }
    _showResumedFlash = widget.showResumedBanner;
    if (_showResumedFlash) {
      _resumedFlashTimer = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _showResumedFlash = false);
      });
    }
    _loadRecordPagePreference();
    _loadOverlayRoutePreference();
    _rotationController = AnimationController(
      vsync: this,
      // Match the ~2s native GPS cadence so one camera glide is still
      // finishing when the next fix retargets it (continuous motion
      // instead of snap-and-sit).
      duration: const Duration(milliseconds: 1800),
    );
    _bgController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 7),
    )..repeat(reverse: true);
    _startLiveLocation();
    _loadMapStyle();
    // Tile kicks: first frame often races the route push from home record /
    // locate (map size still 0 → kick no-ops). Retry via kickMapTileLayer
    // backoff and schedule delayed kicks after the transition settles.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) kickMapTileLayer(_mapController);
    });
    Future<void>.delayed(const Duration(milliseconds: 350), () {
      if (mounted) kickMapTileLayer(_mapController);
    });
    Future<void>.delayed(const Duration(milliseconds: 900), () {
      if (mounted) kickMapTileLayer(_mapController);
    });
    Future<void>.delayed(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      setState(() => _tileLayerEpoch++);
      kickMapTileLayer(_mapController);
    });
    _mapEventSub = _mapController.mapEventStream.listen((event) {
      if (_isUserMapGesture(event.source) && _followMe) {
        // Stop any in-flight glide so a pan isn't yanked by the last GPS
        // tween for up to ~1.8s after the rider touches the map.
        _cancelCameraAnimation();
        setState(() => _followMe = false);
      }
    });
    // Refreshes the elapsed-time label even between GPS fixes — notifier
    // only, so the map tiles are not rebuilt every second.
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _recorder.isRecording) {
        _clockTick.value++;
      }
    });
    // Same shared update check as the home screen - so the banner also
    // appears here if the rider jumped straight into recording.
    if (AppUpdateController.isSupported) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.read<AppUpdateController>().check();
      });
    }
    if (widget.initialShowMap) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_showMap) return;
        final location = _recorder.currentLatLng ?? _currentLocation;
        if (location != null) {
          _followMe = true;
          _mapController.move(location, 15);
          _markerLocation.value = location;
          kickMapTileLayer(_mapController);
          _applyRotation();
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final recorder = context.read<GpsRecorder>();
    if (!identical(recorder, _recorderListened)) {
      _recorderListened?.removeListener(_onRecorderChanged);
      _recorderListened = recorder;
      _recorderListened!.addListener(_onRecorderChanged);
    }
  }

  /// True while recording and the red track already has at least one point
  /// — camera/marker must follow that tip, not the parallel Geolocator stream.
  bool get _followFromTrack =>
      !_recorder.isIdle && _recorder.points.isNotEmpty;

  void _onRecorderChanged() {
    if (!mounted) return;
    if (_recorder.isIdle) {
      _lastFollowPointCount = 0;
      return;
    }
    final points = _recorder.points;
    if (points.isEmpty) return;
    if (points.length == _lastFollowPointCount) return;
    _lastFollowPointCount = points.length;
    _followFromTrackTip(points);
  }

  /// Frames course-up from the drawn track: tip = last point; heading from
  /// the last 2–3 points (old → new), matching what the red polyline shows.
  void _followFromTrackTip(List<TrackPoint> points) {
    final tip = points.last.latLng;
    final recent = _recentLatLngs(points);
    final rawHeading = headingFromRecentTrackPoints(recent);
    final time = points.last.time ?? DateTime.now();
    final heading = rawHeading != null
        ? _plausibleHeading(rawHeading, time)
        : (_recorder.currentHeading ?? _currentHeading);

    _currentLocation = tip;
    if (heading != null) {
      _currentHeading = heading;
      _headingListenable.value = heading;
    }

    if (!_centeredOnce) {
      _centeredOnce = true;
      _markerLocation.value = tip;
      if (_mapVisible) {
        _mapController.move(tip, 15);
        kickMapTileLayer(_mapController);
      }
      return;
    }

    if (_followMe && _mapVisible) {
      _animateCameraTo(location: tip, heading: heading);
    } else {
      _markerLocation.value = tip;
    }
  }

  Future<void> _loadMapStyle() async {
    final box = await Hive.openBox<String>(_metaBoxName);
    final savedId = box.get(_mapStyleKey);
    if (savedId == null || !mounted) return;
    setState(() => _mapStyle = findBaseMapStyle(savedId));
    // Remounted TileLayer (ValueKey(style.id)) needs a kick, same as home.
    kickMapTileLayer(_mapController);
  }

  Future<void> _changeMapStyle(BaseMapStyle style) async {
    setState(() => _mapStyle = style);
    kickMapTileLayer(_mapController);
    final box = await Hive.openBox<String>(_metaBoxName);
    await box.put(_mapStyleKey, style.id);
  }

  Future<void> _loadRecordPagePreference() async {
    if (!widget.useSavedPagePreference) return;
    // Explicit map open (home locate) wins over the saved Data/Map choice.
    if (widget.initialShowMap) return;
    final box = await Hive.openBox<String>(_metaBoxName);
    final saved = box.get(_recordShowMapKey);
    if (!mounted || saved == null) return;
    // A fresh "Kayıt" tap (nothing recording yet) always opens on the Data
    // page regardless of what the last *previous* ride ended up on - the
    // remembered page is only meaningful for reopening a ride already in
    // progress (locate-while-recording, the blinking REC pill, a recovered
    // interrupted session).
    if (_recorder.isIdle) return;
    final wantMap = saved == '1';
    if (wantMap != _showMap) {
      setState(() => _showMap = wantMap);
    }
  }

  Future<void> _persistRecordPagePreference(bool showMap) async {
    final box = await Hive.openBox<String>(_metaBoxName);
    await box.put(_recordShowMapKey, showMap ? '1' : '0');
  }

  /// Restores whichever reference routes were last shown as an overlay -
  /// selecting them once shouldn't need to be repeated on every new
  /// recording. Silently drops ids for routes that no longer exist (deleted
  /// since); applies nothing if the saved set is now empty.
  Future<void> _loadOverlayRoutePreference() async {
    final box = await Hive.openBox<String>(_metaBoxName);
    final saved = box.get(_recordOverlayRouteIdsKey);
    if (!mounted || saved == null || saved.isEmpty) return;
    final savedIds = saved.split(',').toSet();
    final availableIds = context
        .read<RouteRepository>()
        .routes
        .map((r) => r.id)
        .toSet();
    final idsToShow = savedIds.intersection(availableIds);
    if (idsToShow.isEmpty) return;
    await _applyReferenceRoutes(idsToShow);
  }

  Future<void> _persistOverlayRouteIds(Set<String> ids) async {
    final box = await Hive.openBox<String>(_metaBoxName);
    await box.put(_recordOverlayRouteIdsKey, ids.join(','));
  }

  void _setShowMap(bool showMap) {
    setState(() => _showMap = showMap);
    _persistRecordPagePreference(showMap);
    if (showMap) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        kickMapTileLayer(_mapController);
      });
      Future<void>.delayed(const Duration(milliseconds: 400), () {
        if (!mounted) return;
        setState(() => _tileLayerEpoch++);
        kickMapTileLayer(_mapController);
      });
    }
  }

  void _showMapStylePicker() {
    showDialog<void>(
      context: context,
      builder: (_) =>
          MapStylePickerDialog(current: _mapStyle, onSelected: _changeMapStyle),
    );
  }


  /// Soft/hard caps for "show all" so dozens of long GPX files cannot OOM.
  Future<List<String>?> _confirmShowAllRouteIds(List<String> allIds) async {
    final l10n = AppLocalizations.of(context)!;
    if (allIds.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.recordOverlayNoRoutes)),
      );
      return null;
    }
    if (allIds.length > kShowAllRoutesHardCap) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.showAllTracksTooManyTitle),
          content: Text(
            l10n.showAllTracksTooManyMessage(
              allIds.length,
              kShowAllRoutesHardCap,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.showAllTracksLimitButton),
            ),
          ],
        ),
      );
      if (ok != true) return null;
      return allIds.take(kShowAllRoutesHardCap).toList();
    }
    if (allIds.length > kShowAllRoutesSoftCap) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.showAllTracksHeavyTitle),
          content: Text(l10n.showAllTracksHeavyMessage(allIds.length)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.recordOverlayShow),
            ),
          ],
        ),
      );
      if (ok != true) return null;
    }
    return allIds;
  }

  Future<void> _handleOverlayMenuAction(_OverlayMenuAction action) async {
    switch (action) {
      case _OverlayMenuAction.toggleDayChips:
        setState(() {
          _showLiveDayChips = !_showLiveDayChips;
          if (_showLiveDayChips) {
            _liveDayBreakdownMode = true;
          }
        });
      case _OverlayMenuAction.pick:
        await _pickReferenceRoutes();
      case _OverlayMenuAction.importFile:
        await _importReferenceRoute();
      case _OverlayMenuAction.importIntoRecording:
        await _importIntoLiveRecording();
    }
  }

  /// Lets the rider bring in a new GPX/KML/KMZ file from the recording
  /// screen itself, without leaving to the routes list first. Saved through
  /// the same [RouteRepository.importFromBytes] pipeline as the normal
  /// import flow - the file becomes a permanent saved route, not just a
  /// one-off overlay - and is immediately added to the reference overlay so
  /// it shows on the map right away.
  Future<void> _importReferenceRoute() async {
    final result = await pickTrackFiles();
    if (result == null || result.files.isEmpty || !mounted) return;
    final file = result.files.single;
    final l10n = AppLocalizations.of(context)!;

    if (!isSupportedTrackFileName(file.name)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.unsupportedTrackFileType)));
      return;
    }
    final bytes = await readPickedTrackBytes(file);
    if (bytes == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.fileNotReadable)));
      return;
    }

    final repo = context.read<RouteRepository>();
    GpxRoute route;
    try {
      route = await repo.importFromBytes(
        bytes: bytes,
        suggestedFileName: file.name,
      );
    } on DuplicateRouteException catch (e) {
      route = e.existing;
    } on FormatException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(importFormatErrorMessage(l10n, e))),
        );
      }
      return;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.importFailedGeneric('$e'))),
        );
      }
      return;
    }
    if (!mounted) return;
    await _applyReferenceRoutes({..._referenceRouteIds, route.id});
    if (!mounted) return;
    // Without this, importing while looking at the Data page had no
    // visible effect at all - the file *was* saved and added as an
    // overlay, just nowhere the rider could see it, which read as the
    // import silently doing nothing.
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.importedRoutesCount(1))));
    _setShowMap(true);
  }

  /// Imports GPX/KML from another app into the **current** unfinished
  /// recording: replaces live points on the imported calendar days, keeps
  /// other days, then leaves the session paused so the rider can resume.
  Future<void> _importIntoLiveRecording() async {
    final recorder = context.read<GpsRecorder>();
    final l10n = AppLocalizations.of(context)!;
    if (recorder.isIdle) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.recordImportIntoRecordingNeedActive)),
      );
      return;
    }

    final result = await pickTrackFiles(allowMultiple: true);
    if (result == null || result.files.isEmpty || !mounted) return;

    final files = result.files;
    final incoming = <TrackPoint>[];
    final busy = await showBusyProgress(
      context,
      message: l10n.busyReadingFilesProgress(1, files.length),
    );
    try {
      for (var i = 0; i < files.length; i++) {
        final file = files[i];
        busy.update(l10n.busyReadingFilesProgress(i + 1, files.length));
        if (!isSupportedTrackFileName(file.name)) {
          await busy.close();
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.unsupportedTrackFileType)),
          );
          return;
        }
        final bytes = await readPickedTrackBytes(file);
        if (bytes == null) {
          await busy.close();
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.fileNotReadable)),
          );
          return;
        }
        try {
          final xml = decodeTrackBytes(bytes, fileName: file.name);
          await Future<void>.delayed(Duration.zero);
          final parsed = parseTrackXml(xml);
          incoming.addAll(parsed.points);
        } on FormatException catch (e) {
          await busy.close();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(importFormatErrorMessage(l10n, e))),
            );
          }
          return;
        } catch (e) {
          await busy.close();
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.importFailedGeneric('$e'))),
          );
          return;
        }
      }
    } finally {
      await busy.close();
    }
    if (!mounted) return;

    final preview = mergePointsReplacingImportedDays(
      existing: recorder.points,
      incoming: incoming,
    );
    if (preview.replacedDays.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.recordImportIntoRecordingNoTimedPoints)),
      );
      return;
    }

    final locale = Localizations.localeOf(context).languageCode;
    final dayFmt = DateFormat('d MMM y', locale);
    final dayList = [
      for (final d in preview.replacedDays) dayFmt.format(d),
    ].join(', ');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.recordImportIntoRecordingTitle),
        content: Text(
          l10n.recordImportIntoRecordingMessage(
            preview.replacedDays.length,
            dayList,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.recordImportIntoRecordingConfirm),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await runBusyProgress(
        context: context,
        message: l10n.busyMergingRecording,
        action: (_) async {
          final merged = await recorder.mergeExternalPoints(incoming);
          if (!mounted) return merged;
          _liveDaysPointCount = -1;
          _syncLiveDays(recorder.points);
          await context
              .read<DailyDriveBackupController>()
              .forgetBackedUpDays(merged.replacedDays);
          return merged;
        },
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.recordImportIntoRecordingSuccess(preview.replacedDays.length),
          ),
        ),
      );
      _setShowMap(true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.importFailedGeneric('$e'))),
      );
    }
  }

  /// Lets the rider optionally overlay one or more saved GPX tracks under
  /// the live recording line (e.g. to retrace yesterday's ride). Empty
  /// selection removes the overlays.
  Future<void> _pickReferenceRoutes() async {
    final l10n = AppLocalizations.of(context)!;
    final routes = context.read<RouteRepository>().routes;
    if (routes.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.recordOverlayNoRoutes)),
      );
      return;
    }

    final selected = await showRoutePickerDialog(
      context: context,
      routes: routes,
      initiallySelected: _referenceRouteIds,
    );
    if (selected == null || !mounted) return;
    // Empty Tamam must clear overlays. The old path treated empty as a
    // no-op (and even snacked "no routes"), so deselecting the one shown
    // track left it stuck on the map.
    if (selected.isEmpty) {
      await _applyReferenceRoutes({});
      return;
    }
    final capped = await _confirmShowAllRouteIds(selected.toList());
    if (capped == null || !mounted) return;
    await _applyReferenceRoutes(capped.toSet());
  }

  /// Clears overlays immediately, then parses each selected GPX off the UI
  /// isolate and grows the polyline in batches so selecting many long
  /// tracks never freezes the recording screen.
  ///
  /// After the first readable route is known, frames the map MediaAtlas-style:
  /// one selected track fills the window; several zoom out to cover all
  /// (plus any live recording points already on the map).
  Future<void> _applyReferenceRoutes(Set<String> ids) async {
    unawaited(_persistOverlayRouteIds(ids));
    if (ids.isEmpty) {
      setState(() {
        _referenceRouteIds = {};
        _overlayTracks.clear();
        if (_labeledTrackId != null &&
            _labeledTrackId != _liveTrackLabelId) {
          _labeledTrackId = null;
          _labeledTrackPoint = null;
          _labeledTrackName = null;
        }
      });
      _overlayPolylines.value = const [];
      return;
    }

    setState(() {
      _referenceRouteIds = ids;
      _overlayTracks.clear();
    });
    _overlayPolylines.value = const [];

    final repo = context.read<RouteRepository>();
    final byId = {for (final r in repo.routes) r.id: r};
    final selectedRoutes = [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
    // Fit as soon as metadata is known - don't wait for XML parse.
    _fitLoadedTracks(selectedRoutes);

    final budget = mapDisplayBudget(selectedRoutes.length);
    final loaded = await loadTracksForMapDisplay(
      repo: repo,
      routes: selectedRoutes,
      maxPoints: budget.maxPoints,
      minSpacingMeters: budget.minSpacingMeters,
      isCancelled: () => !mounted,
    );
    if (!mounted) return;

    final built = <Polyline>[];
    _overlayTracks.clear();
    for (final track in loaded) {
      // skip red (0) — reserved for the live track
      final color = colorForDay(track.index + 1);
      _overlayTracks.add(
        _OverlayTrack(
          id: track.route.id,
          name: track.route.name,
          points: track.points,
          color: color,
        ),
      );
      built.add(
        Polyline(points: track.points, strokeWidth: 4, color: color),
      );
    }
    _overlayPolylines.value = built;
    setState(() {});
  }

  /// MediaAtlas-style: frame [routes] (1 → that track, N → union). When a
  /// live recording already has points, those are included too.
  void _fitLoadedTracks(List<GpxRoute> routes) {
    if (!_mapVisible) return;
    var bounds = boundsForRoutes(routes);
    bounds = extendBoundsWithPoints(
      bounds,
      [for (final p in _recorder.points) p.latLng],
    );
    if (bounds == null) return;
    _cancelCameraAnimation();
    setState(() => _followMe = false);
    _mapController.rotate(0);
    fitMapToBounds(
      _mapController,
      bounds: bounds,
      padding: const EdgeInsets.fromLTRB(48, 240, 48, 170),
    );
  }

  /// Switches from the info page to the map and re-enables course-up follow.
  /// The map stays mounted under an [Offstage] while the info page is
  /// showing (see [build]), so [MapController] stays attached - we only
  /// need to snap to the latest position/heading.
  void _switchToMap() {
    setState(() {
      _showMap = true;
      _followMe = true;
    });
    _persistRecordPagePreference(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_showMap) return;
      final location = _recorder.currentLatLng ?? _currentLocation;
      final heading = _headingFromTrackOrLive;
      if (location != null) {
        _animateCameraTo(location: location, heading: heading);
      } else if (heading != null) {
        _animateCameraTo(heading: heading);
      }
    });
  }

  /// Prefer track-derived course while recording; fall back to live GPS COG.
  double? get _headingFromTrackOrLive {
    final points = _recorder.points;
    if (points.length >= 2) {
      final raw = headingFromRecentTrackPoints(_recentLatLngs(points));
      if (raw != null) {
        return _plausibleHeading(raw, points.last.time ?? DateTime.now());
      }
    }
    return _recorder.currentHeading ?? _currentHeading;
  }

  /// Last up-to-three track positions (old → new) for course-up heading.
  static List<LatLng> _recentLatLngs(List<TrackPoint> points) {
    if (points.length <= 3) {
      return [for (final p in points) p.latLng];
    }
    final n = points.length;
    return [
      points[n - 3].latLng,
      points[n - 2].latLng,
      points[n - 1].latLng,
    ];
  }

  /// Snaps the camera to the live GPS fix at a fixed close zoom (same as the
  /// home map's locate button), then resumes course-up follow. Always does
  /// this - even when already following - so a tap never lands mid-tween or
  /// on a leftover overview zoom. Whole-track overview stays on
  /// [_showWholeTrack].
  Future<void> _recenter() async {
    _cancelCameraAnimation();
    LatLng? location = _recorder.currentLatLng;
    if (location == null) {
      final pos = await fetchFreshDevicePosition();
      if (pos != null) {
        location = LatLng(pos.latitude, pos.longitude);
        if (mounted) {
          setState(() {
            _currentLocation = location;
            _currentHeading = pos.heading.isFinite && pos.heading >= 0
                ? pos.heading
                : _currentHeading;
          });
        }
      }
    }
    location ??= _currentLocation;
    setState(() => _followMe = true);
    if (location != null) {
      _mapController.move(location, 15);
      _markerLocation.value = location;
      kickMapTileLayer(_mapController);
      // Locate after a long overview / style change can still leave a white
      // plane — remount tiles once the move has been laid out.
      Future<void>.delayed(const Duration(milliseconds: 300), () {
        if (!mounted) return;
        setState(() => _tileLayerEpoch++);
        kickMapTileLayer(_mapController);
      });
    }
    _applyRotation();
  }

  /// Zooms out to fit the live track (and any loaded reference overlays)
  /// on screen, north-up, and stops auto-follow so the overview stays put.
  /// Tapping the recenter button ([_recenter]) returns to the live position.
  void _showWholeTrack() {
    final repo = context.read<RouteRepository>();
    final byId = {for (final r in repo.routes) r.id: r};
    final overlayRoutes = [
      for (final id in _referenceRouteIds)
        if (byId[id] != null) byId[id]!,
    ];
    var bounds = boundsForRoutes(overlayRoutes);
    bounds = extendBoundsWithPoints(
      bounds,
      [for (final p in _recorder.points) p.latLng],
    );
    if (bounds == null) return;
    _fitLoadedTracks(overlayRoutes);
  }

  /// Overview of the last 15 minutes of the live track (north-up), then
  /// stops auto-follow. Falls back to the whole ride when the session is
  /// shorter than that window.
  void _showRecentTrack() {
    final recent = _pointsInLastMinutes(_recorder.points, 15);
    if (recent.length < 2) {
      _showWholeTrack();
      return;
    }
    _cancelCameraAnimation();
    setState(() => _followMe = false);
    _mapController.rotate(0);
    fitMapToBounds(
      _mapController,
      bounds: LatLngBounds.fromPoints(recent),
      padding: const EdgeInsets.fromLTRB(48, 240, 48, 170),
    );
  }

  /// Points from [window] minutes ago to now. If timestamps are missing,
  /// uses the last third of the track as a rough stand-in.
  static List<LatLng> _pointsInLastMinutes(
    List<TrackPoint> points,
    int minutes,
  ) {
    if (points.length < 2) return const [];
    final cutoff = DateTime.now().subtract(Duration(minutes: minutes));
    final dated = [
      for (final p in points)
        if (p.time != null && !p.time!.isBefore(cutoff)) p.latLng,
    ];
    if (dated.length >= 2) return dated;
    final start = (points.length * 2 / 3).floor();
    return [
      for (var i = start; i < points.length; i++) points[i].latLng,
    ];
  }

  /// Rotates the map to the live heading (course-up), if known yet.
  void _applyRotation() {
    final heading = _headingFromTrackOrLive;
    if (heading != null) _animateCameraTo(heading: heading);
  }

  /// Rejects a heading reading that implies a physically implausible turn
  /// rate since the last accepted one (a single bad GPS course fix, not a
  /// real maneuver), keeping the last good heading instead of snapping to
  /// noise. Generous enough that even a tight hairpin passes straight
  /// through - unlike averaging several readings together (this file's
  /// previous approach), this never lags behind a genuine curve, since a
  /// real turn is accepted the instant it's seen rather than waiting for
  /// several more fixes to pull a moving average round to it.
  static const _maxHeadingChangeDegPerSec = 60.0;

  double _plausibleHeading(double rawHeading, DateTime time) {
    final lastHeading = _lastAcceptedHeading;
    final lastTime = _lastAcceptedHeadingTime;
    if (lastHeading != null && lastTime != null) {
      final dtSeconds = time.difference(lastTime).inMilliseconds / 1000.0;
      if (dtSeconds > 0) {
        var diff = (rawHeading - lastHeading) % 360;
        if (diff > 180) diff -= 360;
        if (diff < -180) diff += 360;
        if (diff.abs() > _maxHeadingChangeDegPerSec * dtSeconds) {
          return lastHeading;
        }
      }
    }
    _lastAcceptedHeading = rawHeading;
    _lastAcceptedHeadingTime = time;
    return rawHeading;
  }

  /// Animates the map's center and/or rotation to the given target(s)
  /// together, over the same [_rotationController] duration, instead of
  /// snapping instantly - a real GPS chip can't reasonably produce fixes
  /// much faster than about once a second, so without this the map would
  /// otherwise sit still for most of every second and then jump, which
  /// reads as laggy even once the fixes themselves arrive as fast as
  /// they realistically can. Rotation takes the shorter way round (e.g.
  /// 350deg -> 10deg animates as +20, not -340). Reads the map's actual
  /// current center/rotation each call rather than tracking separate
  /// copies of them, so this can't drift out of sync with the map itself.
  void _animateCameraTo({LatLng? location, double? heading}) {
    // Info page keeps the map Offstage but still mounted; skip camera work
    // while it's hidden so we don't fight a zero-size map viewport.
    if (!_mapVisible) return;
    // Detach the previous fix's animation *before* starting this one -
    // see [_cameraAnimation] for why relying on whenComplete leaked a
    // listener on nearly every fix.
    _cancelCameraAnimation();
    final camera = _mapController.camera;
    final startLat = camera.center.latitude;
    final startLng = camera.center.longitude;
    final startRotation = camera.rotation;
    final endLat = location?.latitude ?? startLat;
    final endLng = location?.longitude ?? startLng;
    var endRotation = startRotation;
    if (heading != null) {
      // Course-up: travel at the top, older points at the bottom.
      final targetRotation = courseUpMapRotation(heading);
      var delta = (targetRotation - startRotation) % 360;
      if (delta > 180) delta -= 360;
      if (delta < -180) delta += 360;
      endRotation = startRotation + delta;
    }
    if (location == null && (endRotation - startRotation).abs() < 0.5) return;

    final zoom = camera.zoom;
    final latTween = Tween<double>(begin: startLat, end: endLat);
    final lngTween = Tween<double>(begin: startLng, end: endLng);
    final rotationTween = Tween<double>(begin: startRotation, end: endRotation);
    // Linear, not eased - this approximates constant real-world motion
    // between two fixes rather than a one-off discrete correction, so
    // decelerating toward the end (like the old easeOut) would read as a
    // stutter right before the next fix retargets it anyway.
    final animation = CurvedAnimation(
      parent: _rotationController,
      curve: Curves.linear,
    );
    void listener() {
      final target = LatLng(
        latTween.evaluate(animation),
        lngTween.evaluate(animation),
      );
      _mapController.moveAndRotate(
        target,
        zoom,
        rotationTween.evaluate(animation),
      );
      // The marker rides the exact same tween as the camera center, so it
      // stays pinned to the screen center throughout the glide instead of
      // jumping ahead and drifting back (see [_markerLocation]).
      if (location != null) _markerLocation.value = target;
    }

    animation.addListener(listener);
    _cameraAnimation = animation;
    _cameraAnimationListener = listener;
    _rotationController
      ..stop()
      ..reset()
      ..forward();
  }

  /// Stops the current camera glide and detaches its listener from the
  /// shared controller. Safe to call when nothing is animating.
  void _cancelCameraAnimation() {
    _rotationController.stop();
    final animation = _cameraAnimation;
    final listener = _cameraAnimationListener;
    if (animation != null && listener != null) {
      animation.removeListener(listener);
    }
    _cameraAnimation = null;
    _cameraAnimationListener = null;
  }

  Future<void> _startLiveLocation() async {
    try {
      final enabled = await Geolocator.isLocationServiceEnabled();
      if (!enabled) return;
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        return;
      }
    } catch (_) {
      // No geolocation support on this platform/browser - the map still
      // works, just centered on the fallback location until recording
      // starts producing points.
      return;
    }

    _liveLocationSub =
        Geolocator.getPositionStream(
          locationSettings: !kIsWeb &&
                  defaultTargetPlatform == TargetPlatform.android
              ? AndroidSettings(
                  accuracy: LocationAccuracy.high,
                  distanceFilter: 0,
                  // Match native recording's 2s cadence - a second GPS
                  // stream at 1Hz on top of the FGS was doubling radio/
                  // CPU work and heating phones during long rides.
                  intervalDuration: const Duration(seconds: 2),
                )
              : recordingLocationSettings(),
        ).listen((pos) {
          if (!mounted) return;
          if (!isAcceptableLivePosition(pos)) return;
          // While recording, the drawn track tip owns camera/marker follow.
          // Geolocator still seeds the map before the first native point.
          if (_followFromTrack) return;

          final location = LatLng(pos.latitude, pos.longitude);
          // A heading reading near 0 accuracy/while stationary is noisy
          // GPS jitter, not a real course - ignore it rather than let the
          // map twitch around when stopped. What's left is filtered for
          // physically-implausible single-fix jumps before it ever reaches
          // the map, rather than averaged (averaging lagged behind genuine
          // curves - see _plausibleHeading).
          final heading = (pos.heading >= 0 && pos.speed > 0.5)
              ? _plausibleHeading(pos.heading, pos.timestamp)
              : _currentHeading;
          setState(() {
            _currentLocation = location;
            _currentHeading = heading;
          });
          if (!_centeredOnce) {
            _centeredOnce = true;
            _markerLocation.value = location;
            if (_mapVisible) {
              _mapController.move(location, 15);
              kickMapTileLayer(_mapController);
            }
          } else if (_followMe && _mapVisible) {
            // Position and rotation animate together over the same
            // duration - see _animateCameraTo - rather than the map
            // snapping to the new spot and then separately swinging to
            // the new heading. The vehicle marker is driven by that same
            // animation, so it never jumps ahead of the camera.
            _animateCameraTo(location: location, heading: heading);
          } else {
            // Not following (rider panned away, or map hidden behind the
            // info page) - the marker just tracks the raw fix directly.
            _markerLocation.value = location;
          }
        });
  }

  @override
  void dispose() {
    recordScreenVisible.value = false;
    _recorderListened?.removeListener(_onRecorderChanged);
    _tickTimer?.cancel();
    _liveLocationSub?.cancel();
    _mapEventSub.cancel();
    _cancelCameraAnimation();
    _rotationController.dispose();
    _bgController.dispose();
    _markerLocation.dispose();
    _clockTick.dispose();
    _overlayPolylines.dispose();
    _resumedFlashTimer?.cancel();
    _headingListenable.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    // Ask for the two things screen-off recording needs *before* the
    // stream starts, so we don't begin a ride that will silently gap.
    if (_supportsBackgroundRecording) {
      if (!await isIgnoringBatteryOptimizations()) {
        await requestIgnoreBatteryOptimizations();
      }
      if (!mounted) return;
      if (!await _ensureBackgroundLocationPermission()) return;
      if (!mounted) return;
    }

    setState(() => _starting = true);
    final l10nForStart = AppLocalizations.of(context)!;
    final error = await _recorder.start(
      androidNotificationTitle: l10nForStart.recordingNotificationTitle,
      androidNotificationText: l10nForStart.recordingNotificationText,
    );
    if (!mounted) return;
    setState(() => _starting = false);
    if (error != null) {
      final l10n = AppLocalizations.of(context)!;
      if (error == RecordingStartError.backgroundPermissionDenied) {
        await _promptBackgroundLocationSettings();
        return;
      }
      final message = error == RecordingStartError.serviceDisabled
          ? l10n.locationServiceDisabledError
          : l10n.locationPermissionDeniedError;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
      return;
    }
    // Starting a fresh recording stays on whichever page (Data by default,
    // or Map if the rider had already switched to it) they were already
    // looking at - it doesn't jump to whatever page a *previous* ride
    // happened to end on. See _loadRecordPagePreference for why that saved
    // choice only applies to reopening a ride already in progress.
    setState(() {
      _followMe = true;
      _savedPointCount = -1;
    });
    // Starting remounts the map into the Offstage stack; kick tiles when
    // the map page is the one already being shown.
    if (_showMap) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) kickMapTileLayer(_mapController);
      });
    }
  }

  /// Returns true when Android/iOS has granted Always / "Allow all the
  /// time", or when this platform doesn't need it. Shows the settings
  /// dialog and returns false if the user still only has while-in-use.
  Future<bool> _ensureBackgroundLocationPermission() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.whileInUse) {
      // Second prompt upgrades to Always (iOS) / Allow all the time (Android).
      permission = await Geolocator.requestPermission();
    }
    if (!mounted) return false;
    if (permission == LocationPermission.always) return true;
    await _promptBackgroundLocationSettings();
    if (!mounted) return false;
    return await Geolocator.checkPermission() == LocationPermission.always;
  }

  Future<void> _promptBackgroundLocationSettings() async {
    final l10n = AppLocalizations.of(context)!;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.backgroundLocationDialogTitle),
        content: Text(l10n.backgroundLocationDialogMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              Geolocator.openAppSettings();
            },
            child: Text(l10n.openSettings),
          ),
        ],
      ),
    );
  }

  /// True when there are recorded points newer than the last mid-ride save
  /// (or any points at all if this session was never saved), or unsaved
  /// note/photo pins - the data a reset would actually lose.
  bool get _hasUnsavedData {
    final points = _recorder.points;
    return (points.isNotEmpty && points.length != _savedPointCount) ||
        _sessionAnnotations.isNotEmpty;
  }

  /// Resets the session back to idle, zeroing every stat. Asks for
  /// confirmation only when there's unsaved data to lose - right after a
  /// save there's nothing at risk, so it resets silently. Stays on this
  /// screen (idle map with the start button) rather than popping, so
  /// starting the next ride is one tap away.
  Future<void> _resetRecording() async {
    if (_hasUnsavedData) {
      final l10n = AppLocalizations.of(context)!;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.resetRecordingConfirmTitle),
          content: Text(l10n.resetRecordingConfirmMessage),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton.tonal(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.resetRecordingButton),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    _savedPointCount = -1;
    _liveLineCache = [];
    _liveLineDayNumbers = [];
    _liveLineCacheCount = 0;
    _liveDisplayLine = [];
    _liveDisplayLineSourceCount = -1;
    _liveBreakdownPolys = const [];
    _liveBreakdownPolysStamp = -1;
    _liveDays = const [];
    _liveDaysPointCount = -1;
    _liveVisibleDayNumbers = null;
    _showLiveDayChips = false;
    _liveDayBreakdownMode = false;
    _trackTapDay = null;
    _trackTapDayPoint = null;
    _sessionAnnotations.clear();
    await _recorder.discard();
  }

  /// Saves the ride recorded so far without ending the session - only
  /// reachable while paused (see [_buildControls]). The recorder keeps its
  /// full state (km, timers, pauses), so afterwards the rider chooses:
  /// resume recording (the ride continues cumulatively) or reset to zero
  /// (silently - the data was just saved, nothing is lost). Dismissing the
  /// dialog stays paused.
  /// Default library name: single day keeps start time; multi-day uses
  /// first–last calendar span (e.g. `Kayıt 4-21 Kas 2026`).
  String _defaultRecordingName(AppLocalizations l10n) {
    return l10n.recordingDefaultName(
      formatRecordingDateSpan(
        points: _recorder.points,
        locale: Localizations.localeOf(context).languageCode,
        fallbackStart: _recorder.startedAt,
      ),
    );
  }

  Future<void> _saveRecording() async {
    final l10n = AppLocalizations.of(context)!;
    final defaultName = _defaultRecordingName(l10n);
    final controller = TextEditingController(text: defaultName);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.saveRecordingTitle),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(l10n.save),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;

    setState(() => _saving = true);
    final repo = context.read<RouteRepository>();
    final photoRepo = context.read<PhotoRepository>();
    final batteryStart = _recorder.batteryStartPercent;
    final batteryEnd = await currentBatteryPercent();
    final recordingStart = _recorder.startedAt;
    // Snapshot - the recorder stays alive (still paused) rather than being
    // stopped, so the session can continue after the save.
    final points = _recorder.points;
    final annotations = List<_SessionAnnotation>.from(_sessionAnnotations);
    final waypoints = [
      for (final a in annotations)
        if (a.hasNote || a.hasPhoto)
          Waypoint(
            latLng: a.latLng,
            name: a.hasNote
                ? a.note!.trim()
                : l10n.recordingPhotoWaypointName,
            description: a.hasPhoto && a.hasNote
                ? l10n.recordingPhotoWaypointName
                : null,
          ),
    ];
    final gpx = exportTrack(
      name: name,
      points: points,
      waypoints: waypoints,
      format: TrackFormat.gpx,
    );
    final bytes = Uint8List.fromList(utf8.encode(gpx));
    final route = await repo.importFromBytes(
      bytes: bytes,
      suggestedFileName: '$name.gpx',
      batteryStartPercent: batteryStart,
      batteryEndPercent: batteryEnd,
      skipDuplicateCheck: true,
    );
    for (final a in annotations) {
      final photoBytes = a.photoBytes;
      if (photoBytes == null) continue;
      await photoRepo.add(
        routeId: route.id,
        bytes: photoBytes,
        lat: a.latLng.latitude,
        lng: a.latLng.longitude,
        type: a.mediaType ?? RouteMediaType.photo,
      );
    }
    _savedPointCount = points.length;
    _sessionAnnotations.clear();
    // Mid-ride save closes each present local day into its own Drive/SAF
    // GPX (today included) - never the cumulative multi-day file.
    if (mounted) {
      unawaited(
        context.read<DailyDriveBackupController>().backupDaysPresent(
          points: points,
          includeToday: true,
        ),
      );
    }
    if (!mounted) return;
    setState(() => _saving = false);

    // Ask where/how to also write outside the app immediately after naming
    // — before gallery scan, which can take a long time on multi-day rides
    // and made riders think Save was already finished.
    if (mounted) {
      await _offerExternalSaveAfterRecording(
        routeName: name,
        points: points,
        waypoints: waypoints,
      );
      if (!mounted) return;
    }

    if (recordingStart != null) {
      await _offerGalleryMedia(route, recordingStart, points);
      if (!mounted) return;
    }

    final resume = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.recordingSavedTitle),
        content: Text(l10n.recordingSavedMessage),
        actions: [
          TextButton(
            // Just saved, so this resets without asking (see
            // _resetRecording - it only confirms for unsaved data).
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.resetRecordingButton),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.resumeRecordingButton),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (resume == true) {
      _recorder.resume();
    } else if (resume == false) {
      await _resetRecording();
    }
    // Dismissed (tap outside / back): stay paused, decide later.
  }

  /// Mid-recording (or paused): export selected calendar days from the
  /// live track without finishing the session. Shown when the ride already
  /// spans 2+ local days — this is the menu riders look for.
  Future<void> _exportDaysFromLiveRecording() async {
    final l10n = AppLocalizations.of(context)!;
    final recorder = context.read<GpsRecorder>();
    if (recorder.isIdle) return;
    final points = List<TrackPoint>.from(recorder.points);
    final days = splitIntoDays(points);
    if (days.length < 2) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.recordingExportDaysNeedMulti)),
      );
      return;
    }

    final waypoints = [
      for (final a in _sessionAnnotations)
        if (a.hasNote || a.hasPhoto)
          Waypoint(
            latLng: a.latLng,
            name: a.hasNote
                ? a.note!.trim()
                : l10n.recordingPhotoWaypointName,
            description: a.hasPhoto && a.hasNote
                ? l10n.recordingPhotoWaypointName
                : null,
          ),
    ];
    final routeName = _defaultRecordingName(l10n);

    // Days + destination first (destination stays pinned in the dialog).
    final plan = await showDayExportDialog(context: context, days: days);
    if (plan == null || !mounted) return;

    final format = await pickExportFormat(context);
    if (format == null || !mounted) return;

    await runPreparedDayExport(
      context: context,
      plan: plan,
      routeName: routeName,
      points: points,
      waypoints: waypoints,
      format: format,
    );
  }

  /// After the ride is in the app library: ask where to write the GPX
  /// file(s) externally. Folder choice always opens the system picker —
  /// never silently reuse the daily-backup URI (riders expect to pick).
  Future<void> _offerExternalSaveAfterRecording({
    required String routeName,
    required List<TrackPoint> points,
    required List<Waypoint> waypoints,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final days = splitIntoDays(points);
    final folderOk = BackupFolderBridge.isSupported;

    final destination = await showDialog<DayExportDestination?>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        var selected = folderOk
            ? DayExportDestination.folder
            : DayExportDestination.share;
        return StatefulBuilder(
          builder: (context, setLocal) => AlertDialog(
            title: Text(l10n.recordingExternalSaveTitle),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    days.length >= 2
                        ? l10n.recordingExternalSaveMultiDayMessage(days.length)
                        : l10n.recordingExternalSaveMessage,
                  ),
                  const SizedBox(height: 12),
                  RadioGroup<DayExportDestination>(
                    groupValue: selected,
                    onChanged: (v) {
                      if (v == null) return;
                      setLocal(() => selected = v);
                    },
                    child: Column(
                      children: [
                        if (folderOk)
                          RadioListTile<DayExportDestination>(
                            value: DayExportDestination.folder,
                            title: Text(l10n.dayExportDestinationFolder),
                            subtitle:
                                Text(l10n.dayExportDestinationFolderHint),
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                          ),
                        RadioListTile<DayExportDestination>(
                          value: DayExportDestination.share,
                          title: Text(l10n.dayExportDestinationShare),
                          subtitle: Text(l10n.dayExportDestinationShareHint),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, null),
                child: Text(l10n.recordingExternalSaveAppOnly),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, selected),
                child: Text(l10n.dayExportContinue),
              ),
            ],
          ),
        );
      },
    );
    // null = "app only" or dismissed
    if (destination == null || !mounted) return;

    final format = await pickExportFormat(context);
    if (format == null || !mounted) return;

    // Day-scope picker is Advanced-only; otherwise write the full track.
    late final DayExportPlan plan;
    final advanced = context.read<AdvancedModeController>().enabled;
    if (advanced && days.length >= 2) {
      final chosen = await showDayExportDialog(
        context: context,
        days: days,
        // Destination already chosen above — dialog only picks scope/days.
        fixedDestination: destination,
      );
      if (chosen == null || !mounted) return;
      plan = chosen;
    } else {
      plan = DayExportPlan(
        scope: DayExportScope.fullRoute,
        destination: destination,
        selectedDays: const [],
      );
    }

    await runPreparedDayExport(
      context: context,
      plan: plan,
      routeName: routeName,
      points: points,
      waypoints: waypoints,
      format: format,
    );
  }

  /// Looks for photos/videos the gallery gained during this ride and, if
  /// any turn up, lets the rider pick which to attach. Location is resolved
  /// in order: gallery GPS tag → photo EXIF → nearest recorded track point
  /// at the shot's timestamp (Android often strips MediaStore location, so
  /// the track fallback is what actually places mid-ride shots). Manual
  /// placement is only asked when all three fail. Never blocks saving.
  Future<void> _offerGalleryMedia(
    GpxRoute route,
    DateTime recordingStart,
    List<TrackPoint> trackPoints,
  ) async {
    List<GalleryCandidate> candidates;
    try {
      candidates = await findGalleryMediaBetween(recordingStart, DateTime.now());
    } catch (_) {
      return;
    }
    if (candidates.isEmpty || !mounted) return;

    // Only keep shots that already carry real GPS (gallery tag or EXIF).
    // No track-time guess, no manual pin - locationless media are skipped.
    final withGps = <GalleryCandidate>[];
    final gpsByAsset = <String, LatLng>{};
    for (final candidate in candidates) {
      final file = await candidate.asset.originFile ?? await candidate.asset.file;
      if (file == null) continue;
      final bytes = await file.readAsBytes();
      final gps = await _gpsOnlyLocation(asset: candidate.asset, bytes: bytes);
      if (gps == null) continue;
      withGps.add(candidate);
      gpsByAsset[candidate.asset.id] = gps;
    }
    if (withGps.isEmpty || !mounted) return;

    final selected = await Navigator.of(context).push<List<GalleryCandidate>>(
      MaterialPageRoute(
        builder: (_) => RidePhotoPickerScreen(candidates: withGps),
      ),
    );
    if (selected == null || selected.isEmpty || !mounted) return;

    final photoRepo = context.read<PhotoRepository>();
    for (final candidate in selected) {
      if (!mounted) return;
      final asset = candidate.asset;
      final file = await asset.originFile ?? await asset.file;
      if (file == null) continue;
      final fileBytes = await file.readAsBytes();
      final gps = gpsByAsset[asset.id] ??
          await _gpsOnlyLocation(asset: asset, bytes: fileBytes);
      if (gps == null) continue;
      await photoRepo.add(
        routeId: route.id,
        bytes: fileBytes,
        lat: gps.latitude,
        lng: gps.longitude,
        type: candidate.mediaType,
      );
    }
  }

  /// Gallery MediaStore GPS first, then EXIF GPS. No track fallback.
  Future<LatLng?> _gpsOnlyLocation({
    required AssetEntity asset,
    required Uint8List bytes,
  }) async {
    try {
      final assetLocation = await asset.latlngAsync();
      final lat = assetLocation?.latitude;
      final lng = assetLocation?.longitude;
      if (lat != null && lng != null && !(lat == 0 && lng == 0)) {
        return LatLng(lat, lng);
      }
    } catch (_) {}

    try {
      return await extractExifGps(bytes);
    } catch (_) {
      return null;
    }
  }

  Future<LatLng?> _pickLocationManually(GpxRoute route) async {
    final l10n = AppLocalizations.of(context)!;
    final wantsToPlace = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.noLocationFoundTitle),
        content: Text(l10n.noLocationFoundMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.skipLocationButton),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.pickOnMapButton),
          ),
        ],
      ),
    );
    if (wantsToPlace != true || !mounted) return null;

    final center = LatLng(
      (route.north + route.south) / 2,
      (route.east + route.west) / 2,
    );
    return Navigator.of(context).push<LatLng>(
      MaterialPageRoute(
        builder: (_) => LocationPickerScreen(initialCenter: center),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Only rebuild this scaffold when idle↔recording flips — not on every
    // GPS point. Watching GpsRecorder here used to remount FlutterMap
    // (tiles + full polyline) every fix / every clock tick.
    final isIdle = context.select<GpsRecorder, bool>((r) => r.isIdle);
    // Keep FlutterMap mounted while the info page is visible so
    // MapController stays attached - tearing it down broke course-up
    // (rotate/move threw or no-oped until the next full remap).
    //
    // No toolbar back anywhere: top-left is track management only, Data ↔
    // Map is only the bottom-left toggle, on both the idle and the
    // recording page alike - a fresh "Kayıt" and an already-running
    // recording being reopened both land on the same two pages, just with
    // different defaults (see initState/_loadRecordPagePreference). System
    // back leaves the screen straight away while idle (nothing to protect);
    // while recording it switches Data → Map first, and only actually
    // leaves from the map page (recording continues via
    // [RecordingIndicatorOverlay]).
    return PopScope(
      canPop: _showMap || isIdle,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _switchToMap();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          TickerMode(
            enabled: _showMap,
            child: Offstage(offstage: !_showMap, child: _buildMapPage(context)),
          ),
          if (!_showMap)
            ValueListenableBuilder<int>(
              valueListenable: _clockTick,
              builder: (_, _, _) => Consumer<GpsRecorder>(
                builder: (context, recorder, _) =>
                    _buildInfoPage(context, recorder),
              ),
            ),
        ],
      ),
    );
  }

  /// Top-left track-management menu: day chips / select / import / add into
  /// this recording. Always opens on tap so “Bu kayda ekle” is findable
  /// (multi-day used to only toggle chips on short press).
  Widget _buildOverlayMenuButton(AppLocalizations l10n) {
    return ValueListenableBuilder<List<Polyline>>(
      valueListenable: _overlayPolylines,
      builder: (context, overlays, _) {
        final scheme = Theme.of(context).colorScheme;
        final overlayActive = overlays.isNotEmpty;
        _syncLiveDays(_recorder.points);
        final multiDayLive =
            !_recorder.isIdle && _liveDays.length >= 2;
        final daysOpen = multiDayLive && _showLiveDayChips;
        final highlighted = overlayActive || daysOpen;

        Future<void> openOverlayMenu() async {
          final box = context.findRenderObject() as RenderBox?;
          final overlay =
              Overlay.of(context).context.findRenderObject() as RenderBox?;
          if (box == null || overlay == null) return;
          final position = RelativeRect.fromRect(
            Rect.fromPoints(
              box.localToGlobal(Offset.zero, ancestor: overlay),
              box.localToGlobal(
                box.size.bottomRight(Offset.zero),
                ancestor: overlay,
              ),
            ),
            Offset.zero & overlay.size,
          );
          final action = await showMenu<_OverlayMenuAction>(
            context: context,
            position: position,
            items: [
              if (multiDayLive)
                PopupMenuItem(
                  value: _OverlayMenuAction.toggleDayChips,
                  child: Text(
                    _showLiveDayChips
                        ? l10n.recordingHideDayChipsMenuItem
                        : l10n.recordingShowDayChipsMenuItem,
                  ),
                ),
              PopupMenuItem(
                value: _OverlayMenuAction.pick,
                child: Text(l10n.recordOverlaySelectMenuItem),
              ),
              PopupMenuItem(
                value: _OverlayMenuAction.importFile,
                child: Text(l10n.recordOverlayImportMenuItem),
              ),
              if (!_recorder.isIdle &&
                  context.read<AdvancedModeController>().enabled)
                PopupMenuItem(
                  value: _OverlayMenuAction.importIntoRecording,
                  child: Text(l10n.recordImportIntoRecordingMenuItem),
                ),
            ],
          );
          if (action != null) await _handleOverlayMenuAction(action);
        }

        return Material(
          color: highlighted
              ? scheme.primary
              : scheme.surface.withValues(alpha: 0.92),
          shape: const CircleBorder(),
          elevation: 2,
          child: IconButton(
            tooltip: !_recorder.isIdle
                ? l10n.recordingRouteMenuTooltip
                : l10n.recordOverlayTooltip,
            icon: Icon(
              Icons.route,
              color: highlighted ? scheme.onPrimary : null,
            ),
            onPressed: () => unawaited(openOverlayMenu()),
          ),
        );
      },
    );
  }

  /// This is the entire "beyaz ekran" (white/blank screen) bug: every other
  /// child in [_buildMapPage]'s Stack is a [Positioned]. Returning a bare,
  /// non-Positioned widget here (the old code returned a plain
  /// `SizedBox.shrink()`) for the common case - not resumed, every fresh
  /// recording/locate navigation - made the *entire* Stack fail to paint,
  /// not just this one child: nothing else in it painted either, and the
  /// route's own Scaffold background color was all that showed through.
  /// Wrapping the empty case in [Positioned.fill] too, matching the other
  /// branch, is the fix. (The many "fix white screen" attempts on top of
  /// this before - tile-layer kicks, retry/epoch remounts - never touched
  /// the actual cause and never worked.)
  Widget _buildResumedFlash(AppLocalizations l10n) {
    if (!_showResumedFlash) {
      return Positioned.fill(child: const SizedBox.shrink());
    }
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: AnimatedOpacity(
            opacity: _showResumedFlash ? 1 : 0,
            duration: const Duration(milliseconds: 250),
            child: Material(
              color: Colors.black.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(16),
              elevation: 8,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
                child: Text(
                  l10n.recordingSessionResumedFlash,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMapPage(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      backgroundColor: const Color(0xFFE8EEF2),
      body: Stack(
        children: [
          Positioned.fill(child: _buildMap()),
          _buildResumedFlash(l10n),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Consumer<GpsRecorder>(
                  builder: (context, recorder, _) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // The system back button/gesture already leaves
                        // from here (see build's PopScope), but on iOS web
                        // there's often no reliable equivalent gesture -
                        // riders had no way at all back to the home map
                        // while recording. An explicit button, only on the
                        // map page (idle or recording), matches exactly
                        // what PopScope already allows from here.
                        _RoundIconButton(
                          icon: Icons.arrow_back,
                          tooltip: l10n.backToHomeTooltip,
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        const SizedBox(width: 8),
                        _buildOverlayMenuButton(l10n),
                        const SizedBox(width: 8),
                        // Recording: one Expanded between the left icons and
                        // the right icons - a trailing Spacer used to steal
                        // half that space and shove the speed pill left,
                        // which then wrapped mid-number (e.g. "9"/"7") once
                        // fontSize 92 no longer fit. Center keeps the pill
                        // in the middle of the full remaining width. Idle's
                        // Expanded (no Center) is unchanged - notice text
                        // should fill and wrap, not sit as a centered number.
                        recorder.isIdle
                            ? Expanded(
                                child: _buildStats(context, l10n, recorder),
                              )
                            : Expanded(
                                child: Center(
                                  child: _buildStats(context, l10n, recorder),
                                ),
                              ),
                        const Padding(
                          padding: EdgeInsets.only(top: 4),
                          child: SatelliteCountBadge(),
                        ),
                        if (!recorder.isIdle &&
                            context.watch<AdvancedModeController>().enabled) ...[
                          const SizedBox(width: 8),
                          _RoundIconButton(
                            icon: Icons.ios_share,
                            tooltip: l10n.recordingExportDaysTooltip,
                            onPressed: _exportDaysFromLiveRecording,
                          ),
                        ],
                        const SizedBox(width: 8),
                        _RoundIconButton(
                          icon: Icons.settings,
                          tooltip: l10n.settingsTitle,
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const SettingsScreen(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    // Süre/Mesafe/Yükseklik now live on their own full-width
                    // row below the icon row instead of squeezed next to the
                    // speed box - their width no longer depends on how many
                    // digits the speed number has, or on the icons above.
                    if (!recorder.isIdle) ...[
                      const SizedBox(height: 8),
                      ValueListenableBuilder<int>(
                        valueListenable: _clockTick,
                        builder: (_, _, _) =>
                            _buildMiniStatsRow(context, l10n, recorder),
                      ),
                      if (_showLiveDayChips)
                        _buildLiveDayChipStrip(context, l10n, recorder),
                    ],
                    // Selector: progress ticks must not rebuild this whole
                    // chrome column (map overlays / day chips / stats).
                    Selector<AppUpdateController, bool>(
                      selector: (_, c) => c.showBanner,
                      builder: (context, show, _) {
                        if (!show) return const SizedBox.shrink();
                        return const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: AppUpdateBanner(),
                        );
                      },
                    ),
                  ],
                ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: 100,
            child: SafeArea(
              top: false,
              child: Consumer<GpsRecorder>(
                builder: (context, recorder, _) {
                  _syncLiveDays(recorder.points);
                  final multiDayLive =
                      !recorder.isIdle && _liveDays.length >= 2;
                  return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (multiDayLive) ...[
                    FloatingActionButton.small(
                      heroTag: 'liveDayBreakdown',
                      tooltip: _liveDayBreakdownMode
                          ? l10n.dayBreakdownHideTooltip
                          : l10n.dayBreakdownShowTooltip,
                      backgroundColor: _liveDayBreakdownMode
                          ? Theme.of(context).colorScheme.primary
                          : null,
                      foregroundColor: _liveDayBreakdownMode
                          ? Theme.of(context).colorScheme.onPrimary
                          : null,
                      onPressed: () {
                        setState(() {
                          _liveDayBreakdownMode = !_liveDayBreakdownMode;
                          _showLiveDayChips = _liveDayBreakdownMode;
                          if (!_liveDayBreakdownMode) {
                            _liveVisibleDayNumbers = null;
                            _trackTapDay = null;
                            _trackTapDayPoint = null;
                          }
                        });
                      },
                      child: Icon(
                        _liveDayBreakdownMode
                            ? Icons.calendar_view_day
                            : Icons.calendar_view_day_outlined,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  FloatingActionButton.small(
                    heroTag: 'recordMapStyle',
                    tooltip: AppLocalizations.of(context)!.mapStyleTitle,
                    onPressed: _showMapStylePicker,
                    child: Icon(_mapStyle.icon),
                  ),
                  const SizedBox(height: 8),
                  // Overview of everything recorded so far; the recenter
                  // button below returns to the live position, course-up.
                  if (recorder.points.length > 1) ...[
                    const SizedBox(height: 8),
                    FloatingActionButton.small(
                      heroTag: 'recordShowRecentTrack',
                      tooltip: l10n.showRecentTrackTooltip,
                      onPressed: _showRecentTrack,
                      child: const Icon(Icons.history),
                    ),
                    const SizedBox(height: 8),
                    FloatingActionButton.small(
                      heroTag: 'recordShowWholeTrack',
                      tooltip: l10n.showWholeTrackTooltip,
                      onPressed: _showWholeTrack,
                      child: const Icon(Icons.zoom_out_map),
                    ),
                  ],
                  const SizedBox(height: 8),
                  FloatingActionButton.small(
                    heroTag: 'recordRecenter',
                    tooltip: l10n.recenterTooltip,
                    backgroundColor: _followMe
                        ? Theme.of(context).colorScheme.primary
                        : null,
                    foregroundColor: _followMe
                        ? Theme.of(context).colorScheme.onPrimary
                        : null,
                    onPressed: _recenter,
                    // A compass-needle icon while auto-following (course-up),
                    // the plain dot otherwise - the same visual language most
                    // map/nav apps use for this.
                    child: Icon(
                      _followMe ? Icons.navigation : Icons.my_location,
                    ),
                  ),
                ],
              );
                },
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 24,
            child: SafeArea(
              top: false,
              child: Consumer<GpsRecorder>(
                builder: (context, recorder, _) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 48,
                        // Always available, idle or recording - Map ⟷ Data
                        // stays a two-way toggle regardless of whether a
                        // ride is actually running yet.
                        child: _RoundIconButton(
                          icon: Icons.dashboard_outlined,
                          tooltip: l10n.recordInfoTabTooltip,
                          onPressed: () => _setShowMap(false),
                        ),
                      ),
                      Expanded(
                        child: Center(child: _buildControls(l10n, recorder)),
                      ),
                      const SizedBox(width: 48),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStats(
    BuildContext context,
    AppLocalizations l10n,
    GpsRecorder recorder,
  ) {
    final theme = Theme.of(context);
    if (recorder.isIdle) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface.withValues(alpha: 0.92),
          borderRadius: BorderRadius.circular(20),
          boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 6)],
        ),
        child: Text(
          !_supportsBackgroundRecording
              ? l10n.recordingForegroundNotice
              : defaultTargetPlatform == TargetPlatform.iOS
                  ? l10n.recordingBackgroundNoticeIos
                  : l10n.recordingBackgroundNoticeAndroid,
          style: theme.textTheme.bodySmall,
        ),
      );
    }

    // LayoutBuilder sees the Expanded+Center max width so FittedBox can
    // scale the 92pt digits down when 2–3 figures would otherwise wrap
    // mid-number on a narrow landscape strip.
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxDigitsWidth = constraints.maxWidth.isFinite
            ? (constraints.maxWidth - 40).clamp(48.0, 320.0)
            : 320.0;
        final autoPaused = recorder.isAutoPaused;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface.withValues(alpha: 0.92),
            borderRadius: BorderRadius.circular(24),
            boxShadow: const [
              BoxShadow(color: Colors.black26, blurRadius: 6),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // One centered line: shrink the glyphs if needed, never wrap.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxDigitsWidth),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _AnimatedNumber(
                        value: recorder.currentSpeedKmh,
                        builder: (context, value) => Text(
                          value.round().toString(),
                          maxLines: 1,
                          softWrap: false,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 92,
                            fontWeight: FontWeight.w800,
                            height: 1,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Text(l10n.speedLabel, style: theme.textTheme.titleMedium),
                ],
              ),
              // Light wash + diagonal red slash + pause mark — speed digits
              // stay readable; no cramped “Otomatik” text on the pill.
              if (autoPaused)
                Positioned.fill(
                  child: Semantics(
                    label: l10n.autoPausedLabel,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0x55E65100),
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: CustomPaint(
                        painter: const _AutoPauseSlashPainter(),
                        child: const Center(
                          child: Icon(
                            Icons.pause_rounded,
                            size: 52,
                            color: Color(0xE6FFFFFF),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// Süre/Mesafe/Yükseklik strip, on its own full-width row below the top
  /// icon row - kept separate from the speed box (see [_buildStats]) so its
  /// width never depends on how many digits the speed currently has.
  Widget _buildMiniStatsRow(
    BuildContext context,
    AppLocalizations l10n,
    GpsRecorder recorder,
  ) {
    final theme = Theme.of(context);
    final durationStr = _formatDuration(recorder.elapsed);
    final altitude = recorder.currentAltitude;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(20),
        boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 6)],
      ),
      child: Row(
        children: [
          Expanded(child: _StatRow(label: l10n.duration, value: durationStr)),
          _statDividerVertical(theme),
          Expanded(
            child: _StatRow(
              label: l10n.distance,
              value: '${recorder.distanceKm.toStringAsFixed(2)} km',
            ),
          ),
          _statDividerVertical(theme),
          Expanded(
            child: _StatRow(
              label: l10n.currentAltitudeLabel,
              value: altitude == null ? '—' : '${altitude.round()} m',
            ),
          ),
        ],
      ),
    );
  }

  /// Day chips under mini stats while a multi-day session is in progress.
  Widget _buildLiveDayChipStrip(
    BuildContext context,
    AppLocalizations l10n,
    GpsRecorder recorder,
  ) {
    _syncLiveDays(recorder.points);
    if (_liveDays.length < 2) return const SizedBox.shrink();
    final locale = Localizations.localeOf(context).languageCode;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.recordingLiveDaysCount(_liveDays.length),
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _liveDays.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final day = _liveDays[i];
                final selected = _liveVisibleDayNumbers == null ||
                    _liveVisibleDayNumbers!.contains(day.dayNumber);
                final short = DateFormat('d MMM', locale).format(day.date);
                return FilterChip(
                  selected: selected && _liveVisibleDayNumbers?.length == 1,
                  showCheckmark: false,
                  avatar: CircleAvatar(
                    backgroundColor: day.color,
                    radius: 6,
                  ),
                  label: Text('${l10n.dayLabel(day.dayNumber)} · $short'),
                  onSelected: (_) {
                    _fitToLiveDay(day);
                    _openLiveDayDetail(day);
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// The single accent every card/tile on the info page shares - a
  /// deliberate departure from the earlier per-stat rainbow of colors
  /// (blue/orange/teal/pink/brown/green/red/...), which read as busy and
  /// carnival-like rather than a coherent dashboard. Deliberately a fixed
  /// blue rather than [ThemeData.colorScheme.primary] - the app's own seed
  /// color is red, so the theme's primary/secondary render as a pink/maroon
  /// wash in dark mode, which is exactly the "everything is reddish" look
  /// requested to move away from in favor of a cooler, blue-white weighted
  /// dashboard (the app's other red accents - the record button, discard
  /// button - are untouched, so red hasn't disappeared entirely).
  static const _infoAccent = Color(0xFF4FA3FF);

  Color _cardAccent(ThemeData theme) => _infoAccent;

  /// The default page while recording/paused: speed front and center (the
  /// one number a rider actually cares about mid-ride), duration/rest right
  /// below it, then every other stat and a compact speed/elevation chart -
  /// all sized to fit one screen without scrolling. The map itself is one
  /// tap away via the bottom-left toggle button, mirroring [_buildMapPage]'s
  /// own toggle so both pages switch from the same corner.
  Widget _buildInfoPage(BuildContext context, GpsRecorder recorder) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final points = recorder.points;
    final speedStats = buildSpeedStats(points);
    final elevationChange = computeElevationChange(points);
    final elevationSamples = buildElevationProfile(points);
    final altitude = recorder.currentAltitude;
    double? maxAltitude;
    double? minAltitude;
    for (final s in elevationSamples) {
      if (maxAltitude == null || s.elevation > maxAltitude) {
        maxAltitude = s.elevation;
      }
      if (minAltitude == null || s.elevation < minAltitude) {
        minAltitude = s.elevation;
      }
    }
    final accent = _cardAccent(theme);
    final layoutController = context.watch<LiveStatsLayoutController>();

    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(child: _InfoPageBackground(animation: _bgController)),
          _buildResumedFlash(l10n),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      // Same PopScope-respecting pop as the map page's back
                      // button - while recording this switches to the map
                      // page first (canPop is false here), a second tap
                      // from there actually leaves to Home.
                      _RoundIconButton(
                        icon: Icons.arrow_back,
                        tooltip: l10n.backToHomeTooltip,
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      const SizedBox(width: 8),
                      _buildOverlayMenuButton(l10n),
                      const Spacer(),
                      const SatelliteCountBadge(),
                      if (!recorder.isIdle &&
                          context.watch<AdvancedModeController>().enabled) ...[
                        const SizedBox(width: 8),
                        _RoundIconButton(
                          icon: Icons.ios_share,
                          tooltip: l10n.recordingExportDaysTooltip,
                          onPressed: _exportDaysFromLiveRecording,
                        ),
                      ],
                      const SizedBox(width: 8),
                      _RoundIconButton(
                        icon: Icons.settings,
                        tooltip: l10n.settingsTitle,
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const SettingsScreen(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Selector<AppUpdateController, bool>(
                  selector: (_, c) => c.showBanner,
                  builder: (context, show, _) {
                    if (!show) return const SizedBox.shrink();
                    return const Padding(
                      padding: EdgeInsets.fromLTRB(12, 0, 12, 8),
                      child: AppUpdateBanner(),
                    );
                  },
                ),
                // Total duration lives here, above the auto-paused banner,
                // rather than paired with "Aktif sürüş süresi" below the
                // hero speed number - that slot now holds "Mola süresi"
                // instead, which is the pairing riders actually want to see
                // at a glance next to how long they've been moving.
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(
                        alpha: theme.brightness == Brightness.dark ? 0.20 : 0.12,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: accent.withValues(alpha: 0.35)),
                    ),
                    // Label (with icon) on top, the duration itself centered
                    // below, large - was a single crammed row (icon+label+
                    // value all inline), which read unevenly since the
                    // label and the giant value fought for the same line.
                    // At least double the old titleMedium size, and bigger
                    // than the "large" stat cards below it (titleLarge) -
                    // total duration is the one figure meant to stand out
                    // above everything else on this strip. FittedBox keeps
                    // it from overflowing on narrow screens/long durations.
                    //
                    // No "Toplam süre" text label here anymore - this is
                    // the very first thing on the screen and a big clock
                    // icon next to a big duration already says what it is
                    // without spelling it out.
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Icon(Icons.schedule, size: 28, color: accent),
                          const SizedBox(width: 10),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              _formatDuration(
                                recorder.totalDuration ?? Duration.zero,
                              ),
                              style: const TextStyle(
                                fontSize: 40,
                                fontWeight: FontWeight.w900,
                                height: 1,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (recorder.isAutoPaused)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.tertiaryContainer,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(
                        l10n.autoPausedLabel,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      children: [
                        // The one number a rider actually needs at a glance -
                        // everything else here is secondary to this. Bigger,
                        // slanted and glowing rather than the plain
                        // displayLarge style used elsewhere, so it reads as
                        // a dashboard's hero figure, not just another label.
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              _AnimatedNumber(
                                value: recorder.currentSpeedKmh,
                                builder: (context, value) => Text(
                                  value.round().toString(),
                                  style: TextStyle(
                                    fontSize: 150,
                                    fontWeight: FontWeight.w900,
                                    fontStyle: FontStyle.italic,
                                    letterSpacing: -6,
                                    height: 0.95,
                                    color: theme.colorScheme.onSurface,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    shadows: [
                                      Shadow(
                                        color: accent.withValues(alpha: 0.55),
                                        blurRadius: 32,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  bottom: 20,
                                  left: 6,
                                ),
                                child: Text(
                                  'km/h',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        // Which cards show and in what order is a
                        // per-rider choice (Settings > Kayıt ekranı
                        // kartları, or press-and-hold directly on a card
                        // below) rather than fixed here. Each row is
                        // Expanded so the cards grow to fill whatever
                        // vertical space is left instead of a small stack
                        // sitting above empty screen.
                        Expanded(
                          child: Column(
                            children: [
                              for (final row in _pairUp(
                                layoutController.visibleOrder,
                              ))
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: row.length == 1
                                        ? _draggableStatCard(
                                            row[0],
                                            layoutController,
                                            l10n,
                                            recorder,
                                            speedStats,
                                            elevationChange,
                                            altitude,
                                            maxAltitude,
                                            minAltitude,
                                            accent,
                                          )
                                        : Row(
                                            // Without this the row's own
                                            // height only wraps its (small)
                                            // content and centers it in the
                                            // Expanded slot above - stretch
                                            // makes each card's colored box
                                            // actually fill that slot.
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              Expanded(
                                                child: _draggableStatCard(
                                                  row[0],
                                                  layoutController,
                                                  l10n,
                                                  recorder,
                                                  speedStats,
                                                  elevationChange,
                                                  altitude,
                                                  maxAltitude,
                                                  minAltitude,
                                                  accent,
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: _draggableStatCard(
                                                  row[1],
                                                  layoutController,
                                                  l10n,
                                                  recorder,
                                                  speedStats,
                                                  elevationChange,
                                                  altitude,
                                                  maxAltitude,
                                                  minAltitude,
                                                  accent,
                                                ),
                                              ),
                                            ],
                                          ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 12,
                    horizontal: 16,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 48,
                        child: _RoundIconButton(
                          icon: Icons.map_outlined,
                          tooltip: l10n.recordMapTabTooltip,
                          onPressed: _switchToMap,
                        ),
                      ),
                      Expanded(
                        child: Center(child: _buildControls(l10n, recorder)),
                      ),
                      const SizedBox(width: 48),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Thin vertical separator between the duration/distance/altitude
  /// columns, so their values read as distinct fields instead of running
  /// into each other on narrow screens.
  Widget _statDividerVertical(ThemeData theme) {
    return Container(
      width: 1,
      height: 28,
      margin: const EdgeInsets.symmetric(horizontal: 4),
      color: theme.colorScheme.outlineVariant,
    );
  }

  Widget _buildControls(AppLocalizations l10n, GpsRecorder recorder) {
    if (recorder.isIdle) {
      return FilledButton.icon(
        onPressed: _starting ? null : _start,
        icon: _starting
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.fiber_manual_record, color: Colors.red),
        label: Text(l10n.startRecordingButton),
      );
    }

    // While actively recording, pausing is the single control - saving and
    // resetting deliberately require pausing first, so neither can be fat-
    // fingered mid-ride.
    if (!recorder.isPaused) {
      return FloatingActionButton.extended(
        heroTag: 'recordPauseResume',
        onPressed: recorder.pause,
        icon: const Icon(Icons.pause),
        label: Text(l10n.pauseRecordingButton),
      );
    }

    // Paused: resume, save, or reset. Day export is only the top-bar share.
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 12,
      children: [
        FloatingActionButton(
          heroTag: 'recordPauseResume',
          tooltip: l10n.resumeRecordingButton,
          onPressed: recorder.resume,
          child: const Icon(Icons.play_arrow),
        ),
        FilledButton.icon(
          onPressed: _saving ? null : _saveRecording,
          icon: _saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.save_outlined),
          label: Text(l10n.save),
        ),
        FloatingActionButton(
          heroTag: 'recordReset',
          tooltip: l10n.resetRecordingButton,
          backgroundColor: Theme.of(context).colorScheme.errorContainer,
          onPressed: _saving ? null : _resetRecording,
          child: Icon(
            Icons.restart_alt,
            color: Theme.of(context).colorScheme.onErrorContainer,
          ),
        ),
      ],
    );
  }

  int _dayNumberForLivePoint(TrackPoint p) {
    final t = p.time;
    if (t == null) {
      return _liveLineDayNumbers.isEmpty ? 1 : _liveLineDayNumbers.last;
    }
    final day = calendarDayLocal(t);
    for (final d in _liveDays) {
      if (d.date == day) return d.dayNumber;
    }
    return _liveDays.isEmpty ? 1 : _liveDays.last.dayNumber;
  }

  void _invalidateLiveDisplayLine() {
    _liveDisplayLineSourceCount = -1;
    _liveBreakdownPolysStamp = -1;
  }

  void _syncLiveLineCache(List<TrackPoint> points) {
    if (points.length < _liveLineCacheCount) {
      _liveLineCache = <LatLng>[];
      _liveLineDayNumbers = <int>[];
      for (final p in points) {
        _liveLineCache.add(p.latLng);
        _liveLineDayNumbers.add(_dayNumberForLivePoint(p));
      }
      _liveLineCacheCount = points.length;
      _invalidateLiveDisplayLine();
      return;
    }
    for (var i = _liveLineCacheCount; i < points.length; i++) {
      final p = points[i];
      _liveLineCache.add(p.latLng);
      _liveLineDayNumbers.add(_dayNumberForLivePoint(p));
    }
    if (points.length != _liveLineCacheCount) {
      _liveLineCacheCount = points.length;
      // Tip moved — allow display simplify to refresh on throttle.
    } else {
      _liveLineCacheCount = points.length;
    }
  }

  List<LatLng> _ensureLiveDisplayLine({bool force = false}) {
    _syncLiveLineCache(_recorder.points);
    if (_liveLineCache.length < 2) {
      _liveDisplayLine = const [];
      _liveDisplayLineSourceCount = _liveLineCacheCount;
      return _liveDisplayLine;
    }
    final now = DateTime.now();
    final grew = _liveLineCacheCount - _liveDisplayLineSourceCount;
    final freshEnough = !force &&
        _liveDisplayLine.length >= 2 &&
        _lastLiveDisplaySimplifyAt != null &&
        now.difference(_lastLiveDisplaySimplifyAt!) <
            const Duration(seconds: 5) &&
        grew >= 0 &&
        grew < 80;
    if (freshEnough) {
      final tip = _liveLineCache.last;
      if (_liveDisplayLine.isEmpty || _liveDisplayLine.last != tip) {
        _liveDisplayLine = List<LatLng>.of(_liveDisplayLine)..add(tip);
      }
      return _liveDisplayLine;
    }
    if (!force &&
        _liveDisplayLineSourceCount == _liveLineCacheCount &&
        _liveDisplayLine.length >= 2) {
      return _liveDisplayLine;
    }
    _liveDisplayLine = latLngsForMapDisplay(_liveLineCache);
    _liveDisplayLineSourceCount = _liveLineCacheCount;
    _lastLiveDisplaySimplifyAt = now;
    return _liveDisplayLine;
  }

  void _pruneLiveVisibleDayFilter() {
    final filter = _liveVisibleDayNumbers;
    if (filter == null) return;
    final valid = {for (final d in _liveDays) d.dayNumber};
    final next = {for (final n in filter) if (valid.contains(n)) n};
    _liveVisibleDayNumbers = next.isEmpty ? null : next;
  }

  void _rebuildLiveDaysFull(List<TrackPoint> points) {
    _liveDays = splitIntoDays(points);
    _liveDaysPointCount = points.length;
    _lastLiveDayStatsAt = DateTime.now();
    _pruneLiveVisibleDayFilter();
    _invalidateLiveDisplayLine();
    // Refresh day numbers against the new split (boundaries may move).
    if (_liveLineDayNumbers.length == points.length) {
      for (var i = 0; i < points.length; i++) {
        _liveLineDayNumbers[i] = _dayNumberForLivePoint(points[i]);
      }
    }
  }

  /// Keeps [_liveDays] in sync without re-running [splitIntoDays] over the
  /// whole multi-day track on every GPS fix. Append-only updates touch only
  /// the current calendar day; driven-km stats for that day refresh at most
  /// every [_liveDayStatsInterval] (forced on day detail / full rebuild).
  void _syncLiveDays(List<TrackPoint> points, {bool forceStats = false}) {
    if (points.length == _liveDaysPointCount && !forceStats) return;

    if (_liveDaysPointCount < 0 ||
        points.length < _liveDaysPointCount ||
        _liveDays.isEmpty) {
      _rebuildLiveDaysFull(points);
      return;
    }

    final from = _liveDaysPointCount;
    _liveDaysPointCount = points.length;

    DateTime? batchDay;
    final appended = <TrackPoint>[];
    for (var i = from; i < points.length; i++) {
      final p = points[i];
      final t = p.time;
      if (t == null) continue;
      final day = calendarDayLocal(t);
      if (batchDay != null && day != batchDay) {
        _rebuildLiveDaysFull(points);
        return;
      }
      batchDay = day;
      appended.add(p);
    }
    if (batchDay == null || appended.isEmpty) {
      if (forceStats && _liveDays.isNotEmpty) {
        final last = _liveDays.last;
        _liveDays = [
          ..._liveDays.sublist(0, _liveDays.length - 1),
          buildDayStats(
            dayNumber: last.dayNumber,
            date: last.date,
            dayPoints: last.points,
          ),
        ];
        _lastLiveDayStatsAt = DateTime.now();
      }
      return;
    }

    final last = _liveDays.last;
    if (batchDay.isBefore(last.date)) {
      _rebuildLiveDaysFull(points);
      return;
    }

    if (batchDay.isAfter(last.date)) {
      _liveDays = [
        ..._liveDays,
        buildDayStats(
          dayNumber: last.dayNumber + 1,
          date: batchDay,
          dayPoints: List<TrackPoint>.from(appended),
        ),
      ];
      _lastLiveDayStatsAt = DateTime.now();
      return;
    }

    final dayPoints = List<TrackPoint>.of(last.points)..addAll(appended);
    final now = DateTime.now();
    final statsDue = forceStats ||
        _lastLiveDayStatsAt == null ||
        now.difference(_lastLiveDayStatsAt!) >= _liveDayStatsInterval;
    if (statsDue) {
      _liveDays = [
        ..._liveDays.sublist(0, _liveDays.length - 1),
        buildDayStats(
          dayNumber: last.dayNumber,
          date: last.date,
          dayPoints: dayPoints,
        ),
      ];
      _lastLiveDayStatsAt = now;
    } else {
      _liveDays = [
        ..._liveDays.sublist(0, _liveDays.length - 1),
        DayStats(
          dayNumber: last.dayNumber,
          date: last.date,
          points: dayPoints,
          color: last.color,
          distanceKm: last.distanceKm,
          elevationGainM: last.elevationGainM,
          elevationLossM: last.elevationLossM,
          maxElevation: last.maxElevation,
          minElevation: last.minElevation,
          ridingDuration: last.ridingDuration,
          restDuration: last.restDuration,
          countries: last.countries,
        ),
      ];
    }
  }

  List<DayStats> get _liveVisibleDays {
    final filter = _liveVisibleDayNumbers;
    if (filter == null) return _liveDays;
    return [for (final d in _liveDays) if (filter.contains(d.dayNumber)) d];
  }

  List<Polyline> _buildLiveTrackPolylines(List<TrackPoint> points) {
    _syncLiveDays(points);
    // Single-day, or multi-day still in “one red line” mode.
    if (_liveDays.length < 2 || !_liveDayBreakdownMode) {
      final display = _ensureLiveDisplayLine();
      if (display.length < 2) return const [];
      return [
        Polyline(
          points: display,
          strokeWidth: 4,
          color: const Color(0xFFE53935),
        ),
      ];
    }

    // Rebuild day-colored polylines only when the visible set / sizes change,
    // and at most every few seconds while the current day is still growing.
    var stamp = Object.hash(
      _liveVisibleDayNumbers?.length ?? -1,
      _liveDays.length,
    );
    for (final d in _liveVisibleDays) {
      stamp = Object.hash(stamp, d.dayNumber, d.points.length);
    }
    final now = DateTime.now();
    final canReuse = _liveBreakdownPolys.isNotEmpty &&
        _liveBreakdownPolysStamp == stamp;
    final recentlyBuilt = _lastLiveBreakdownBuildAt != null &&
        now.difference(_lastLiveBreakdownBuildAt!) <
            const Duration(seconds: 4);
    if (canReuse) return _liveBreakdownPolys;
    if (recentlyBuilt &&
        _liveBreakdownPolys.isNotEmpty &&
        _liveVisibleDayNumbers != null) {
      // Same filter, day still appending — keep last geometry briefly.
      return _liveBreakdownPolys;
    }
    _liveBreakdownPolys = buildTrackPolylines(
      points: points,
      days: _liveDays,
      visibleDayNumbers: _liveVisibleDayNumbers,
    );
    _liveBreakdownPolysStamp = stamp;
    _lastLiveBreakdownBuildAt = now;
    return _liveBreakdownPolys;
  }

  void _fitToLiveDay(DayStats day) {
    final raw = [for (final p in day.points) p.latLng];
    if (raw.isEmpty) return;
    final pts = latLngsForMapDisplay(raw);
    if (pts.isEmpty) return;
    if (pts.length < 2) {
      _mapController.move(pts.first, 14);
      return;
    }
    fitMapToBounds(
      _mapController,
      bounds: LatLngBounds.fromPoints(pts),
    );
  }

  void _openLiveDayDetail(DayStats day, {LatLng? noteAt}) {
    _syncLiveDays(_recorder.points, forceStats: true);
    final previousFilter = _liveVisibleDayNumbers;
    var keepFocus = false;
    final advanced = context.read<AdvancedModeController>().enabled;
    showDayDetailSheet(
      context: context,
      day: day,
      days: _liveDays,
      startAtFirstDay: false,
      onExportDay: advanced ? _exportLiveDay : null,
      onReviseDay: advanced ? _reviseLiveDay : null,
      onAddNote: noteAt == null
          ? null
          : () => unawaited(_addAnnotationAt(noteAt)),
      onDayChanged: (d) {
        setState(() => _liveVisibleDayNumbers = {d.dayNumber});
        _fitToLiveDay(d);
      },
      onShowOnlyThisDay: (d) {
        keepFocus = true;
        setState(() => _liveVisibleDayNumbers = {d.dayNumber});
        _fitToLiveDay(d);
      },
      onShowAllDays: previousFilter == null
          ? null
          : () {
              keepFocus = true;
              setState(() => _liveVisibleDayNumbers = null);
            },
    ).whenComplete(() {
      if (!mounted || keepFocus) return;
      setState(() => _liveVisibleDayNumbers = previousFilter);
    });
  }

  /// Export one live calendar day: destination → format → RideAtlas_yyyy-MM-dd.
  Future<void> _exportLiveDay(DayStats day) async {
    final recorder = context.read<GpsRecorder>();
    final l10n = AppLocalizations.of(context)!;
    if (recorder.isIdle) return;
    final waypoints = [
      for (final a in _sessionAnnotations)
        if (a.hasNote || a.hasPhoto)
          Waypoint(
            latLng: a.latLng,
            name: a.hasNote
                ? a.note!.trim()
                : l10n.recordingPhotoWaypointName,
            description: a.hasPhoto && a.hasNote
                ? l10n.recordingPhotoWaypointName
                : null,
          ),
    ];
    await exportSingleCalendarDay(
      context: context,
      routeName: _defaultRecordingName(l10n),
      points: recorder.points,
      waypoints: waypoints,
      day: day.date,
    );
  }

  /// Replace one calendar day in the live session with a picked GPX/KML.
  Future<bool> _reviseLiveDay(DayStats day) async {
    final recorder = context.read<GpsRecorder>();
    final l10n = AppLocalizations.of(context)!;
    if (recorder.isIdle) return false;

    final picked = await pickTrackFiles();
    if (picked == null || picked.files.isEmpty || !mounted) return false;
    final file = picked.files.single;
    if (!isSupportedTrackFileName(file.name)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.unsupportedTrackFileType)),
      );
      return false;
    }

    late final List<TrackPoint> incoming;
    final readBusy = await showBusyProgress(
      context,
      message: l10n.busyReadingFileNamed(file.name),
    );
    try {
      final bytes = await readPickedTrackBytes(file);
      if (bytes == null) {
        await readBusy.close();
        if (!mounted) return false;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.fileNotReadable)),
        );
        return false;
      }
      try {
        final xml = decodeTrackBytes(bytes, fileName: file.name);
        await Future<void>.delayed(Duration.zero);
        incoming = parseTrackXml(xml).points;
      } on FormatException catch (e) {
        await readBusy.close();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(importFormatErrorMessage(l10n, e))),
          );
        }
        return false;
      } catch (e) {
        await readBusy.close();
        if (!mounted) return false;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.importFailedGeneric('$e'))),
        );
        return false;
      }
    } finally {
      await readBusy.close();
    }
    if (!mounted) return false;

    final preview = replaceSingleCalendarDay(
      existing: recorder.points,
      targetDay: day.date,
      incoming: incoming,
    );
    if (preview.replacedDays.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.dayDetailReviseNoPoints)),
      );
      return false;
    }

    final dayLabel =
        '${l10n.dayLabel(day.dayNumber)} · ${DateFormat('d MMMM yyyy, EEEE', Localizations.localeOf(context).languageCode).format(day.date)}';
    final ok = await confirmDayReviseDialog(
      context: context,
      dayLabel: dayLabel,
      fileName: file.name,
    );
    if (!ok || !mounted) return false;

    try {
      await runBusyProgress(
        context: context,
        message: l10n.busyWritingDay,
        action: (_) async {
          await recorder.installMergedPoints(preview.points);
          if (!mounted) return;
          _liveDaysPointCount = -1;
          _syncLiveDays(recorder.points);
          await context
              .read<DailyDriveBackupController>()
              .forgetBackedUpDays(preview.replacedDays);
        },
      );
      if (!mounted) return true;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.dayDetailReviseSuccessDetailed(dayLabel, incoming.length),
          ),
        ),
      );
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.importFailedGeneric('$e'))),
        );
      }
      return false;
    }
  }

  void _toggleTrackLabel({
    required String id,
    required String name,
    required LatLng point,
  }) {
    setState(() {
      if (_labeledTrackId == id) {
        _labeledTrackId = null;
        _labeledTrackName = null;
        _labeledTrackPoint = null;
      } else {
        _labeledTrackId = id;
        _labeledTrackName = name;
        _labeledTrackPoint = point;
      }
    });
  }

  /// Nearest multi-day live segment under [tap], if any.
  ///
  /// Uses the shared live-line cache + parallel day numbers — never copies
  /// every day's TrackPoint list on tap (that froze long multi-day rides).
  ({DayStats day, LatLng point})? _hitLiveDayTrack(
    LatLng tap, {
    required List<DayStats> days,
  }) {
    if (days.isEmpty) return null;
    _syncLiveLineCache(_recorder.points);
    if (_liveLineCache.length < 2 ||
        _liveLineDayNumbers.length != _liveLineCache.length) {
      return null;
    }
    final index = findNearestTrackPointIndex(
      tap: tap,
      zoom: _mapController.camera.zoom,
      points: _liveLineCache,
    );
    if (index == null) return null;
    final dayNumber = _liveLineDayNumbers[index];
    for (final d in days) {
      if (d.dayNumber == dayNumber) {
        return (day: d, point: _liveLineCache[index]);
      }
    }
    return null;
  }

  void _applyTrackTapDayFilter() {
    final day = _trackTapDay;
    if (day == null) return;
    setState(() {
      _liveVisibleDayNumbers = {day.dayNumber};
      _liveDayBreakdownMode = true;
      _showLiveDayChips = true;
      _liveBreakdownPolysStamp = -1;
    });
    _fitToLiveDay(day);
  }

  bool _tapNearTrackDayBadge(LatLng tap) {
    final badge = _trackTapDayPoint;
    if (badge == null || _trackTapDay == null) return false;
    final zoom = _mapController.camera.zoom;
    final thresholdM = 48.0 * (1 << max(0, (15 - zoom).round()));
    return const Distance()(tap, badge) <= thresholdM;
  }

  /// Permanently deletes the tapped overlay route (not the live line) and
  /// drops it from the recording map overlays - same confirm path as the
  /// routes list.
  Future<void> _deleteLabeledOverlayRoute() async {
    final id = _labeledTrackId;
    final name = _labeledTrackName;
    if (id == null || name == null || id == _liveTrackLabelId) return;

    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deleteRouteTitle),
        content: Text(l10n.deleteRouteConfirm(name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    await context.read<RouteRepository>().delete(id);
    if (!mounted) return;
    await context.read<PhotoRepository>().deleteForRoute(id);
    if (!mounted) return;

    setState(() {
      _labeledTrackId = null;
      _labeledTrackName = null;
      _labeledTrackPoint = null;
    });
    await _applyReferenceRoutes({..._referenceRouteIds}..remove(id));
  }

  /// Rough geographic hit-test: nearest polyline within ~35 m * 2^(15-zoom).
  /// Multi-day live: red line tap → expand day colors; day segment → detail.
  /// Advanced: track tap parks a day badge at the hit; badge tap filters.
  /// Single-day: live line opens note/photo add.
  void _onMapTap(TapPosition tapPosition, LatLng latlng) {
    final l10n = AppLocalizations.of(context)!;
    _syncLiveDays(_recorder.points);
    final multiDayLive =
        !_recorder.isIdle && _liveDays.length >= 2 && _recorder.points.length >= 2;
    final advanced = context.read<AdvancedModeController>().enabled;

    if (multiDayLive && advanced) {
      // Badge is drawn above the line; map onTap often wins the gesture, so
      // treat a tap near the badge as “filter to that day”.
      if (_tapNearTrackDayBadge(latlng)) {
        _applyTrackTapDayFilter();
        return;
      }
      final dayHit = _hitLiveDayTrack(latlng, days: _liveDays);
      if (dayHit != null) {
        setState(() {
          // Park badge only — do not expand full day-colored breakdown
          // (that rebuild was freezing 1000+ km rides on every GPS tick).
          _trackTapDay = dayHit.day;
          _trackTapDayPoint = dayHit.point;
        });
        return;
      }
      if (_trackTapDay != null ||
          _liveDayBreakdownMode ||
          _liveVisibleDayNumbers != null) {
        setState(() {
          _trackTapDay = null;
          _trackTapDayPoint = null;
          _liveDayBreakdownMode = false;
          _showLiveDayChips = false;
          _liveVisibleDayNumbers = null;
          _liveBreakdownPolysStamp = -1;
        });
        return;
      }
      // Miss with nothing day-related open — fall through to overlay labels.
    } else if (multiDayLive && !_liveDayBreakdownMode) {
      _syncLiveLineCache(_recorder.points);
      final hitRed = findNearestTrackHit(
        tap: latlng,
        zoom: _mapController.camera.zoom,
        tracks: [
          if (_liveLineCache.length >= 2)
            (
              id: _liveTrackLabelId,
              name: l10n.recordingLiveTrackLabel,
              points: _liveLineCache,
            ),
        ],
      );
      if (hitRed != null) {
        setState(() => _liveDayBreakdownMode = true);
        return;
      }
    } else if (multiDayLive && _liveDayBreakdownMode) {
      final dayHit = _hitLiveDayTrack(latlng, days: _liveVisibleDays);
      if (dayHit != null) {
        _openLiveDayDetail(dayHit.day, noteAt: dayHit.point);
        return;
      }
      // Empty map tap collapses back to the single red line.
      setState(() {
        _liveDayBreakdownMode = false;
        _showLiveDayChips = false;
        _liveVisibleDayNumbers = null;
      });
      return;
    }

    final liveActive = !_recorder.isIdle &&
        (_liveDays.length < 2) &&
        _liveLineCache.length >= 2;
    final hit = findNearestTrackHit(
      tap: latlng,
      zoom: _mapController.camera.zoom,
      tracks: [
        for (final track in _overlayTracks)
          (id: track.id, name: track.name, points: track.points),
        if (liveActive)
          (
            id: _liveTrackLabelId,
            name: l10n.recordingLiveTrackLabel,
            points: _liveLineCache,
          ),
      ],
    );
    if (hit == null) {
      if (_labeledTrackId != null) {
        setState(() {
          _labeledTrackId = null;
          _labeledTrackName = null;
          _labeledTrackPoint = null;
        });
      }
      return;
    }
    if (hit.id == _liveTrackLabelId) {
      unawaited(_addAnnotationAt(hit.point));
      return;
    }
    _toggleTrackLabel(id: hit.id, name: hit.name, point: hit.point);
  }

  /// Note and/or photo at a point on the live track. Saved into the session
  /// until [_saveRecording] exports them as GPX waypoints + route photos.
  Future<void> _addAnnotationAt(LatLng point) async {
    final l10n = AppLocalizations.of(context)!;
    final noteController = TextEditingController();
    Uint8List? photoBytes;
    var mediaType = RouteMediaType.photo;

    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        return Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 8,
            bottom: MediaQuery.viewInsetsOf(sheetContext).bottom + 16,
          ),
          child: StatefulBuilder(
            builder: (context, setSheetState) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    l10n.recordingAddNoteTitle,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    l10n.recordingAddNoteMessage,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteController,
                    autofocus: true,
                    maxLines: 3,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: InputDecoration(
                      labelText: l10n.recordingNoteFieldLabel,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (photoBytes != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: Image.memory(
                              photoBytes!,
                              width: 56,
                              height: 56,
                              fit: BoxFit.cover,
                            ),
                          ),
                          const SizedBox(width: 12),
                          TextButton(
                            onPressed: () => setSheetState(() {
                              photoBytes = null;
                            }),
                            child: Text(l10n.delete),
                          ),
                        ],
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            try {
                              final file = await ImagePicker().pickImage(
                                source: ImageSource.camera,
                                imageQuality: 85,
                              );
                              if (file == null) return;
                              final bytes = await file.readAsBytes();
                              setSheetState(() {
                                photoBytes = bytes;
                                mediaType = RouteMediaType.photo;
                              });
                            } catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    l10n.photoAddFailedGeneric('$e'),
                                  ),
                                ),
                              );
                            }
                          },
                          icon: const Icon(Icons.photo_camera),
                          label: Text(l10n.cameraSourceLabel),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            try {
                              final file = await ImagePicker().pickMedia(
                                imageQuality: 85,
                              );
                              if (file == null) return;
                              final bytes = await file.readAsBytes();
                              final isVideo = _annotationLooksLikeVideo(file);
                              setSheetState(() {
                                photoBytes = bytes;
                                mediaType = isVideo
                                    ? RouteMediaType.video
                                    : RouteMediaType.photo;
                              });
                            } catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    l10n.photoAddFailedGeneric('$e'),
                                  ),
                                ),
                              );
                            }
                          },
                          icon: const Icon(Icons.photo_library),
                          label: Text(l10n.gallerySourceLabel),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(sheetContext, false),
                        child: Text(l10n.cancel),
                      ),
                      const Spacer(),
                      FilledButton(
                        onPressed: () {
                          final note = noteController.text.trim();
                          if (note.isEmpty && photoBytes == null) {
                            Navigator.pop(sheetContext, false);
                            return;
                          }
                          Navigator.pop(sheetContext, true);
                        },
                        child: Text(l10n.save),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
        );
      },
    );

    final note = noteController.text.trim();
    noteController.dispose();
    if (saved != true || !mounted) return;
    if (note.isEmpty && photoBytes == null) return;

    setState(() {
      _sessionAnnotations.add(
        _SessionAnnotation(
          id: _annotationUuid.v4(),
          latLng: point,
          note: note.isEmpty ? null : note,
          photoBytes: photoBytes,
          mediaType: photoBytes == null ? null : mediaType,
        ),
      );
    });
  }

  Widget _buildMap() {
    final l10n = AppLocalizations.of(context)!;
    final recorder = context.read<GpsRecorder>();
    final vehicleIcon = context.watch<VehicleIconController>().option;
    final style = _mapStyle;
    final markerSize = vehicleMarkerSize(vehicleIcon);

    return FlutterMap(
      mapController: _mapController,
      options: MapOptions(
        initialCenter: _currentLocation ?? kUnknownLocationMapCenter,
        // Wide zoom until GPS — zoom 16 on the ocean fallback looked like a
        // blank white plane before tiles/kick caught up.
        initialZoom: _currentLocation == null ? 5 : 16,
        backgroundColor: const Color(0xFFE8EEF2),
        onTap: _onMapTap,
        onMapReady: () {
          if (!mounted) return;
          kickMapTileLayer(_mapController);
        },
      ),
      children: [
        TileLayer(
          key: ValueKey('${style.id}-$_tileLayerEpoch'),
          urlTemplate: style.urlTemplate,
          subdomains: style.subdomains,
          tileProvider: createRideAtlasTileProvider(),
          maxNativeZoom: style.maxNativeZoom,
          evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
          // Soft fill while tiles load — pure white read as a frozen blank.
          tileBuilder: (context, widget, tile) => ColoredBox(
            color: const Color(0xFFE8EEF2),
            child: widget,
          ),
        ),
        ListenableBuilder(
          listenable: Listenable.merge([recorder, _overlayPolylines]),
          builder: (context, _) {
            final livePolys = _buildLiveTrackPolylines(recorder.points);
            return PolylineLayer(
              simplificationTolerance: 0.4,
              polylines: [
                ..._overlayPolylines.value,
                ...livePolys,
              ],
            );
          },
        ),
        ListenableBuilder(
          listenable: recorder,
          builder: (context, _) {
            _syncLiveDays(recorder.points);
            if (_liveDays.length < 2 || !_liveDayBreakdownMode) {
              return const SizedBox.shrink();
            }
            final labeled = [
              for (final day in _liveVisibleDays)
                if (day.points.isNotEmpty) day,
            ];
            final offsets = dayLabelStackOffsets(labeled);
            return MarkerLayer(
              markers: [
                for (var i = 0; i < labeled.length; i++)
                  Marker(
                    point: dayLabelAnchor(labeled[i]),
                    width: 108 + offsets[i].dx.abs() + 8,
                    height: 28 + offsets[i].dy.abs() + 8,
                    alignment: Alignment.center,
                    child: Transform.translate(
                      offset: offsets[i],
                      child: DayMapLabel(
                        day: labeled[i],
                        onTap: () => _openLiveDayDetail(labeled[i]),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        // The marker position updates every animation frame while
        // course-up follow glides the camera (see _markerLocation) - a
        // ValueListenableBuilder keeps those per-frame rebuilds scoped to
        // this one layer instead of re-running the whole screen's build.
        ValueListenableBuilder<LatLng?>(
          valueListenable: _markerLocation,
          builder: (context, markerLocation, _) {
            if (markerLocation == null) return const SizedBox.shrink();
            return MarkerLayer(
              markers: [
                Marker(
                  point: markerLocation,
                  width: markerSize * _coneMarkerScale,
                  height: markerSize * _coneMarkerScale,
                  alignment: Alignment.center,
                  // The actual root cause of the vehicle icon appearing to
                  // point sideways instead of up: flutter_map's Marker
                  // defaults to rotate:false, which means it rotates *with*
                  // the map's own content (tiles, roads) instead of staying
                  // screen-fixed. Since the map is deliberately rotated to
                  // keep the direction of travel pointing up (course-up), an
                  // embedded marker was being dragged along by that same
                  // rotation instead of staying upright - counter-rotating
                  // it is what actually keeps it pointing up regardless of
                  // the map's current rotation.
                  rotate: true,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      // MotionX-GPS-style translucent "cone of light"
                      // showing the GPS heading. The map itself already
                      // turns to keep the direction of travel pointing up
                      // (course-up), so the cone always points straight up
                      // too.
                      ValueListenableBuilder<double?>(
                        valueListenable: _headingListenable,
                        builder: (_, heading, _) {
                          if (heading == null) {
                            return const SizedBox.shrink();
                          }
                          return HeadingCone(
                            size: markerSize * _coneMarkerScale,
                            color: const Color(0xFFFFA726),
                          );
                        },
                      ),
                      // Always points straight up: the map itself rotates
                      // to keep the direction of travel pointing up.
                      SizedBox(
                        width: markerSize,
                        height: markerSize,
                        child: buildVehicleMarker(vehicleIcon),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        // Lightweight photo pins (icons only) for overlay tracks.
        Builder(
          builder: (context) {
            if (_overlayTracks.length > kMapPhotoPinRouteCap) {
              return const SizedBox.shrink();
            }
            final photos = context.read<PhotoRepository>();
            var remaining = kMapPhotoPinCap;
            final markers = <Marker>[];
            for (final track in _overlayTracks) {
              if (remaining <= 0) break;
              for (final photo
                  in photos.photosFor(track.id).where((p) => p.hasLocation)) {
                if (remaining <= 0) break;
                remaining--;
                final routeId = track.id;
                final photoId = photo.id;
                final isVideo = photo.isVideo;
                markers.add(
                  Marker(
                    point: photo.latLng!,
                    width: 28,
                    height: 28,
                    child: GestureDetector(
                      onTap: () {
                        showDialog<void>(
                          context: context,
                          builder: (_) => PhotoViewerDialog(
                            routeId: routeId,
                            initialPhotoId: photoId,
                          ),
                        );
                      },
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: isVideo ? Colors.deepPurple : Colors.teal,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2),
                          boxShadow: const [
                            BoxShadow(color: Colors.black38, blurRadius: 3),
                          ],
                        ),
                        child: Icon(
                          isVideo ? Icons.videocam : Icons.photo_camera,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                );
              }
            }
            if (markers.isEmpty) return const SizedBox.shrink();
            return MarkerLayer(markers: markers);
          },
        ),
        // Session note / photo pins for the in-progress recording.
        if (_sessionAnnotations.isNotEmpty)
          MarkerLayer(
            markers: [
              for (final a in _sessionAnnotations)
                Marker(
                  point: a.latLng,
                  width: 28,
                  height: 28,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: a.hasPhoto
                          ? (a.mediaType == RouteMediaType.video
                              ? Colors.deepPurple
                              : Colors.teal)
                          : Colors.orange.shade800,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2),
                      boxShadow: const [
                        BoxShadow(color: Colors.black38, blurRadius: 3),
                      ],
                    ),
                    child: Icon(
                      a.hasPhoto
                          ? (a.mediaType == RouteMediaType.video
                              ? Icons.videocam
                              : Icons.photo_camera)
                          : Icons.sticky_note_2,
                      size: 14,
                      color: Colors.white,
                    ),
                  ),
                ),
            ],
          ),
        if (_labeledTrackPoint != null && _labeledTrackName != null)
          MarkerLayer(
            markers: [
              Marker(
                point: _labeledTrackPoint!,
                width: 220,
                height: _labeledTrackId == _liveTrackLabelId ? 36 : 76,
                alignment: Alignment.bottomCenter,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.75),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Text(
                          _labeledTrackName!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    if (_labeledTrackId != null &&
                        _labeledTrackId != _liveTrackLabelId) ...[
                      const SizedBox(height: 6),
                      FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _deleteLabeledOverlayRoute,
                        child: Text(
                          l10n.delete,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        if (_trackTapDay != null && _trackTapDayPoint != null)
          MarkerLayer(
            markers: [
              Marker(
                point: _trackTapDayPoint!,
                width: 120,
                height: 44,
                alignment: Alignment.bottomCenter,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _applyTrackTapDayFilter,
                  child: Material(
                    elevation: 6,
                    borderRadius: BorderRadius.circular(16),
                    color: _trackTapDay!.color,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.calendar_today,
                            size: 14,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              l10n.dayLabel(_trackTapDay!.dayNumber),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),

        rideAtlasMapAttribution(context, style),
      ],
    );
  }
}

/// Actions offered by the top-left reference-route menu on the recording
/// map (see [_RecordScreenState._handleOverlayMenuAction]).

bool _annotationLooksLikeVideo(XFile file) {
  final mime = file.mimeType;
  if (mime != null) return mime.startsWith('video/');
  final name = file.name.toLowerCase();
  return name.endsWith('.mp4') ||
      name.endsWith('.mov') ||
      name.endsWith('.m4v') ||
      name.endsWith('.avi') ||
      name.endsWith('.webm') ||
      name.endsWith('.3gp');
}

/// A note and/or photo attached to the live track before the ride is saved.
class _SessionAnnotation {
  const _SessionAnnotation({
    required this.id,
    required this.latLng,
    this.note,
    this.photoBytes,
    this.mediaType,
  });

  final String id;
  final LatLng latLng;
  final String? note;
  final Uint8List? photoBytes;
  final RouteMediaType? mediaType;

  bool get hasNote => note != null && note!.trim().isNotEmpty;
  bool get hasPhoto => photoBytes != null;
}

class _OverlayTrack {
  const _OverlayTrack({
    required this.id,
    required this.name,
    required this.points,
    required this.color,
  });

  final String id;
  final String name;
  final List<LatLng> points;
  final Color color;
}

enum _OverlayMenuAction {
  toggleDayChips,
  pick,
  importFile,
  importIntoRecording,
}

/// One row of the map page's stacked duration/distance/altitude box - label
/// on the left, value on the right, both on one line.
class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Label on top, value centered below - reads more clearly than the old
    // label-left/value-right row, especially once the mini stats row got
    // its own full-width strip (see _buildMiniStatsRow) with room to spare.
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            maxLines: 1,
            style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }
}

String _formatDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  return h > 0
      ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
      : '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

/// Groups a flat list into consecutive pairs, a trailing odd one out kept
/// as a single-element group - used to lay the live info page's stat cards
/// out two-per-row regardless of how many are currently visible.
List<List<LiveStatKey>> _pairUp(List<LiveStatKey> keys) {
  final rows = <List<LiveStatKey>>[];
  for (var i = 0; i < keys.length; i += 2) {
    rows.add(
      i + 1 < keys.length ? [keys[i], keys[i + 1]] : [keys[i]],
    );
  }
  return rows;
}

/// Wraps [_liveStatCard] so a rider can press-and-hold a card and drag it
/// onto another to swap their positions, right on this screen - the phone
/// home-screen icon-rearranging gesture riders already know, rather than
/// only being able to reorder from a separate settings screen.
Widget _draggableStatCard(
  LiveStatKey key,
  LiveStatsLayoutController layoutController,
  AppLocalizations l10n,
  GpsRecorder recorder,
  SpeedStats speedStats,
  ({double gain, double loss}) elevationChange,
  double? altitude,
  double? maxAltitude,
  double? minAltitude,
  Color accent,
) {
  final card = _liveStatCard(
    key,
    l10n,
    recorder,
    speedStats,
    elevationChange,
    altitude,
    maxAltitude,
    minAltitude,
    accent,
  );
  return LayoutBuilder(
    builder: (context, constraints) {
      return LongPressDraggable<LiveStatKey>(
        data: key,
        delay: const Duration(milliseconds: 350),
        // Matches the cell's own size so the floating copy doesn't jump
        // to some arbitrary width mid-drag.
        feedback: SizedBox(
          width: constraints.maxWidth,
          height: constraints.maxHeight,
          child: Material(
            color: Colors.transparent,
            child: Opacity(opacity: 0.9, child: card),
          ),
        ),
        childWhenDragging: Opacity(opacity: 0.25, child: card),
        child: DragTarget<LiveStatKey>(
          onWillAcceptWithDetails: (details) => details.data != key,
          onAcceptWithDetails: (details) =>
              layoutController.swap(details.data, key),
          builder: (context, candidateData, rejectedData) {
            if (candidateData.isEmpty) return card;
            return DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: accent, width: 2),
              ),
              child: card,
            );
          },
        ),
      );
    },
  );
}

/// Builds the [AnalysisStatCard] for a single stat on the live info page -
/// the icon/label come from [liveStatIcon]/[liveStatLabel], only the value
/// string depends on the current recording state.
Widget _liveStatCard(
  LiveStatKey key,
  AppLocalizations l10n,
  GpsRecorder recorder,
  SpeedStats speedStats,
  ({double gain, double loss}) elevationChange,
  double? altitude,
  double? maxAltitude,
  double? minAltitude,
  Color accent,
) {
  final String value;
  switch (key) {
    case LiveStatKey.ridingDuration:
      value = _formatDuration(recorder.elapsed);
    case LiveStatKey.distance:
      value = '${recorder.distanceKm.toStringAsFixed(2)} km';
    case LiveStatKey.restDuration:
      value = _formatDuration(recorder.restDuration);
    case LiveStatKey.currentAltitude:
      value = altitude == null ? '—' : '${altitude.round()} m';
    case LiveStatKey.maxAltitude:
      value = maxAltitude == null ? '—' : '${maxAltitude.round()} m';
    case LiveStatKey.minAltitude:
      value = minAltitude == null ? '—' : '${minAltitude.round()} m';
    case LiveStatKey.timeSinceLastRest:
      value = recorder.timeSinceLastRest == null
          ? '—'
          : _formatDuration(recorder.timeSinceLastRest!);
    case LiveStatKey.averageSpeed:
      value = speedStats.averageMovingKmh == null
          ? '—'
          : '${speedStats.averageMovingKmh!.toStringAsFixed(1)} km/h';
    case LiveStatKey.maxSpeed:
      value = speedStats.maxKmh == null
          ? '—'
          : '${speedStats.maxKmh!.toStringAsFixed(1)} km/h';
    case LiveStatKey.climb:
      value = '${elevationChange.gain.round()} m';
    case LiveStatKey.descent:
      value = '${elevationChange.loss.round()} m';
  }
  return AnalysisStatCard(
    icon: liveStatIcon(key),
    label: liveStatLabel(key, l10n),
    value: value,
    accentColor: accent,
    large: true,
  );
}

/// The info page's full-screen backdrop: a slowly breathing gradient plus
/// two soft glow blobs, replacing the plain theme background so the page
/// reads as a modern dashboard rather than a flat list of colored boxes.
/// Driven by [animation] (a looping 0..1 controller owned by the screen),
/// kept subtle and slow on purpose - this is glanced at while riding, not
/// something that should demand attention.
class _InfoPageBackground extends StatelessWidget {
  const _InfoPageBackground({required this.animation});

  final Animation<double> animation;

  // Fixed blue/white glow colors rather than the theme's own primary/
  // secondary - see [_RecordScreenState._infoAccent] for why: the app's
  // red seed color renders as pink/maroon in dark mode, which is the
  // "lunapark" look this whole page moved away from.
  static const _glowBlue = Color(0xFF4FA3FF);
  static const _glowWhite = Color(0xFFCFE8FF);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;

    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = animation.value;
        return Stack(
          fit: StackFit.expand,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.lerp(
                    Alignment.topLeft,
                    Alignment.topRight,
                    t,
                  )!,
                  end: Alignment.lerp(
                    Alignment.bottomRight,
                    Alignment.bottomLeft,
                    t,
                  )!,
                  colors: dark
                      ? const [
                          Color(0xFF0A0E1C),
                          Color(0xFF0F2038),
                          Color(0xFF090C14),
                        ]
                      : const [
                          Color(0xFFE8F2FF),
                          Color(0xFFEFF6FF),
                          Color(0xFFFFFFFF),
                        ],
                ),
              ),
            ),
            Positioned(
              top: -100 + 20 * t,
              left: -80,
              child: _GlowBlob(
                color: _glowBlue,
                size: 280,
                opacity: (dark ? 0.28 : 0.18) + 0.08 * t,
              ),
            ),
            Positioned(
              bottom: -120,
              right: -90 + 20 * t,
              child: _GlowBlob(
                color: _glowWhite,
                size: 320,
                opacity: (dark ? 0.16 : 0.20) + 0.05 * (1 - t),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// A large, soft-edged radial glow used by [_InfoPageBackground] - fades to
/// fully transparent at its own edge, so it reads as diffuse light rather
/// than a hard-edged circle.
class _GlowBlob extends StatelessWidget {
  const _GlowBlob({
    required this.color,
    required this.size,
    required this.opacity,
  });

  final Color color;
  final double size;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [
              color.withValues(alpha: opacity),
              color.withValues(alpha: 0),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.filled = false,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;

  /// True highlights the button (e.g. a reference route overlay is active),
  /// matching the same primary-color convention the map FABs use.
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: filled
          ? scheme.primary
          : scheme.surface.withValues(alpha: 0.92),
      shape: const CircleBorder(),
      elevation: 2,
      child: IconButton(
        icon: Icon(icon),
        color: filled ? scheme.onPrimary : null,
        tooltip: tooltip,
        onPressed: onPressed,
      ),
    );
  }
}

/// Smoothly animates [value] toward each new reading instead of snapping
/// straight to it, so a number fed by GPS fixes that only arrive roughly
/// once a second (the fastest a phone's GPS chip realistically produces
/// them) still reads as continuously live rather than static-then-jump.
/// [duration] is chosen close to that update cadence, so one animation is
/// just finishing as the next fix retargets it - this doesn't make the
/// underlying data any fresher, but it removes the "did it freeze?" feel
/// of a value sitting motionless for the better part of a second.
class _AnimatedNumber extends StatefulWidget {
  const _AnimatedNumber({required this.value, required this.builder});

  final double value;
  final Widget Function(BuildContext context, double value) builder;

  @override
  State<_AnimatedNumber> createState() => _AnimatedNumberState();
}

class _AnimatedNumberState extends State<_AnimatedNumber>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 900);

  late final AnimationController _controller;
  late Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: _duration);
    _animation = AlwaysStoppedAnimation(widget.value);
  }

  @override
  void didUpdateWidget(covariant _AnimatedNumber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      _animation =
          Tween<double>(begin: _animation.value, end: widget.value).animate(
            CurvedAnimation(parent: _controller, curve: Curves.linear),
          );
      _controller
        ..stop()
        ..reset()
        ..forward();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) => widget.builder(context, _animation.value),
    );
  }
}

/// Diagonal red slash across the speed pill (top-right → bottom-left).
class _AutoPauseSlashPainter extends CustomPainter {
  const _AutoPauseSlashPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xE6C62828)
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    // Top-right → bottom-left, inset so it stays inside the rounded pill.
    canvas.drawLine(
      Offset(size.width * 0.88, size.height * 0.18),
      Offset(size.width * 0.12, size.height * 0.82),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
