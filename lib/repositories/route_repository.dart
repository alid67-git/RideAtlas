import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:uuid/uuid.dart';

import '../models/gpx_route.dart';
import '../services/cloud_backup_service.dart';
import '../services/gpx_parser.dart';
import '../services/route_dedup.dart';
import '../services/track_io.dart';

const _boxName = 'rideatlas_routes';
const _indexKey = 'index';
const _cloudHandledIdsKey = 'cloud_handled_ids';
const _uuid = Uuid();

String _contentKey(String id) => 'content_$id';

/// Owns the set of imported GPX routes: persists their raw GPX text and
/// cached summary stats in a [Hive] box so the list screen can render
/// instantly without re-parsing GPX on every launch. Hive is backed by
/// IndexedDB on web (a much larger quota than SharedPreferences/localStorage)
/// and by a local file on mobile/desktop, so imports work uniformly across
/// platforms regardless of GPX file size.
class RouteRepository extends ChangeNotifier {
  final List<GpxRoute> _routes = [];
  bool _loading = true;
  Box<String>? _box;

  List<GpxRoute> get routes => List.unmodifiable(
    _routes.toList()..sort((a, b) => b.importedAt.compareTo(a.importedAt)),
  );

  bool get isLoading => _loading;

  Future<Box<String>> _openBox() async {
    return _box ??= await Hive.openBox<String>(_boxName);
  }

  Future<void> load() async {
    _loading = true;
    notifyListeners();

    final box = await _openBox();
    final raw = box.get(_indexKey);
    final list = raw == null ? const [] : jsonDecode(raw) as List<dynamic>;
    _routes
      ..clear()
      ..addAll(list.map((e) => GpxRoute.fromJson(e as Map<String, dynamic>)));

    _loading = false;
    notifyListeners();
  }

  /// Imports a GPX, KML or KMZ file from raw bytes, parses it, stores its
  /// text content and adds it to the route index. Returns the new route's
  /// metadata.
  Future<GpxRoute> importFromBytes({
    required Uint8List bytes,
    required String suggestedFileName,
    int? batteryStartPercent,
    int? batteryEndPercent,
  }) async {
    final xml = decodeTrackBytes(bytes, fileName: suggestedFileName);
    final parsed = parseTrackXml(xml);
    if (parsed.points.isEmpty) {
      throw const FormatException('Dosyada rota/track noktası bulunamadı.');
    }

    final id = _uuid.v4();
    // Prefer the file name the user actually gave it: many GPS tracker apps
    // (Garmin, "GPX Tracker", etc.) embed a generic auto-generated name like
    // "Track 219" inside the file's own metadata, which isn't what the user
    // meant when they renamed the file to something meaningful before import.
    final baseName = cleanRouteName(stripTrackExtension(suggestedFileName));
    final name = baseName.isNotEmpty
        ? baseName
        : (parsed.suggestedName?.isNotEmpty == true
              ? cleanRouteName(parsed.suggestedName!)
              : 'Adsız rota');

    final route = buildRouteMetadata(
      id: id,
      name: name,
      importedAt: DateTime.now(),
      parsed: parsed,
      batteryStartPercent: batteryStartPercent,
      batteryEndPercent: batteryEndPercent,
    );

    final box = await _openBox();
    await box.put(_contentKey(id), xml);

    _routes.add(route);
    await _persistIndex(box);
    notifyListeners();
    return route;
  }

  Future<void> rename(String id, String newName) async {
    final index = _routes.indexWhere((r) => r.id == id);
    if (index == -1) return;
    _routes[index] = _routes[index].copyWith(name: newName);
    await _persistIndex();
    notifyListeners();
  }

  /// Replaces a route's stored track text and cached stats in place - used
  /// by the route anomaly editor after removing GPS glitch points, so the
  /// edit is actually persisted (not just filtered for display) and the
  /// route's distance/duration/elevation/bounds reflect the cleaned track.
  /// Keeps the same id; [metadata] should otherwise match [id] (same id,
  /// caller's choice of name/importedAt/battery fields).
  Future<void> updateContent({
    required String id,
    required String xml,
    required GpxRoute metadata,
  }) async {
    final index = _routes.indexWhere((r) => r.id == id);
    if (index == -1) return;
    _routes[index] = metadata;
    final box = await _openBox();
    await box.put(_contentKey(id), xml);
    await _persistIndex(box);
    notifyListeners();
  }

  Future<void> delete(String id) async {
    final index = _routes.indexWhere((r) => r.id == id);
    if (index == -1) return;
    _routes.removeAt(index);
    final box = await _openBox();
    await box.delete(_contentKey(id));
    await _persistIndex(box);
    notifyListeners();
  }

  Future<String> readTrackContent(GpxRoute route) async {
    final box = await _openBox();
    final content = box.get(_contentKey(route.id));
    if (content == null) {
      throw StateError('Rota içeriği bulunamadı: ${route.name}');
    }
    return content;
  }

  Future<void> _persistIndex([Box<String>? openBox]) async {
    final box = openBox ?? await _openBox();
    await box.put(
      _indexKey,
      jsonEncode(_routes.map((r) => r.toJson()).toList()),
    );
  }

  /// Backs up local routes to iCloud and pulls down any this device doesn't
  /// have yet (iOS only, no-op elsewhere) - see CloudBackupService. Safe to
  /// call opportunistically (app start, right after saving a new recording):
  /// every step is wrapped so a network hiccup or iCloud being signed out
  /// just leaves things as they were, never surfaces an error to the caller.
  ///
  /// An id is only ever uploaded or downloaded automatically once - tracked
  /// in [_cloudHandledIdsKey] - so a route this device already decided not
  /// to keep a cloud copy of (it lost a same-ride comparison below) doesn't
  /// get silently re-uploaded on the next sync, and a route just pulled down
  /// from iCloud doesn't get immediately "uploaded" back as if it were new.
  Future<void> syncWithCloud() async {
    if (!CloudBackupService.isSupported) return;
    try {
      if (!await CloudBackupService.isAvailable()) return;

      final box = await _openBox();
      final handled = await _loadCloudHandledIds(box);

      final remote = await CloudBackupService.listRemoteRoutes();
      final inCloud = {for (final r in remote) r.id: r};

      for (final local in List<GpxRoute>.from(_routes)) {
        if (handled.contains(local.id) || inCloud.containsKey(local.id)) {
          continue;
        }
        try {
          final xml = await readTrackContent(local);
          await CloudBackupService.uploadRoute(local, xml);
          inCloud[local.id] = local;
          handled.add(local.id);
        } catch (_) {}
      }

      final localIds = _routes.map((r) => r.id).toSet();
      for (final remoteRoute in remote) {
        if (localIds.contains(remoteRoute.id) ||
            handled.contains(remoteRoute.id)) {
          continue;
        }
        try {
          final xml = await CloudBackupService.downloadGpx(remoteRoute.id);
          await _importFromCloud(remoteRoute, xml);
          handled.add(remoteRoute.id);
        } catch (_) {}
      }

      // Same-ride reconciliation: for every pair of cloud-backed routes that
      // look like the same real ride (see isSameRide), keep only the better
      // one's cloud copy. Neither device's own local library is touched -
      // only what's stored in iCloud.
      final cloudRouteIds = inCloud.keys.toList();
      for (var i = 0; i < cloudRouteIds.length; i++) {
        final aId = cloudRouteIds[i];
        final a = inCloud[aId];
        if (a == null) continue;
        for (var j = i + 1; j < cloudRouteIds.length; j++) {
          final bId = cloudRouteIds[j];
          final b = inCloud[bId];
          if (b == null) continue;
          if (!isSameRide(a, b)) continue;
          final better = pickBetterRide(a, b);
          final loserId = better.id == a.id ? b.id : a.id;
          try {
            await CloudBackupService.deleteRoute(loserId);
            inCloud.remove(loserId);
          } catch (_) {}
        }
      }

      await _persistCloudHandledIds(box, handled);
    } catch (_) {
      // iCloud unreachable, permission denied, etc. - try again next time.
    }
  }

  /// Adds a route downloaded from iCloud to this device's own library,
  /// trusting the metadata iCloud already has (computed by whichever device
  /// originally recorded/uploaded it) rather than re-deriving it, so a
  /// restore doesn't have to re-parse every point.
  Future<void> _importFromCloud(GpxRoute metadata, String xml) async {
    final box = await _openBox();
    await box.put(_contentKey(metadata.id), xml);
    _routes.add(metadata);
    await _persistIndex(box);
    notifyListeners();
  }

  Future<Set<String>> _loadCloudHandledIds(Box<String> box) async {
    final raw = box.get(_cloudHandledIdsKey);
    if (raw == null) return {};
    return (jsonDecode(raw) as List<dynamic>).cast<String>().toSet();
  }

  Future<void> _persistCloudHandledIds(Box<String> box, Set<String> ids) async {
    await box.put(_cloudHandledIdsKey, jsonEncode(ids.toList()));
  }
}
