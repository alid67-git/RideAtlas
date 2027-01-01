import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/gpx_route.dart';

/// iOS-only bridge to a native iCloud Drive backup of the user's routes
/// (route metadata + GPX text only - no photos/videos, per the rider's own
/// request). Backs onto the app's iCloud "ubiquity container", which the OS
/// itself syncs across every device signed into the same iCloud account -
/// this class only reads/writes files there and lists what's present; it
/// doesn't implement the syncing itself. No-op/no-data on every other
/// platform - callers must gate on [isSupported].
class CloudBackupService {
  static const _methods = MethodChannel('com.rideatlas.app/icloud');

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  /// Whether iCloud is actually reachable right now (signed in, container
  /// available) - distinct from [isSupported] (which is just "this is iOS"):
  /// a user who isn't signed into iCloud, or has iCloud Drive turned off for
  /// this app, is still on iOS but has nothing to sync with.
  static Future<bool> isAvailable() async {
    if (!isSupported) return false;
    final result = await _methods.invokeMethod<bool>('isAvailable');
    return result ?? false;
  }

  /// Every route currently backed up to iCloud, as lightweight [GpxRoute]
  /// metadata (parsed from each route's small JSON sidecar) - deliberately
  /// not the full GPX text, so listing stays cheap even with many routes.
  static Future<List<GpxRoute>> listRemoteRoutes() async {
    if (!isSupported) return const [];
    final raw = await _methods.invokeMethod<List<dynamic>>('listRoutes');
    if (raw == null) return const [];
    return raw
        .map(
          (e) => GpxRoute.fromJson(
            jsonDecode(e as String) as Map<String, dynamic>,
          ),
        )
        .toList();
  }

  /// Writes a route's metadata + GPX text to iCloud, creating or replacing
  /// whatever was there before for this id.
  static Future<void> uploadRoute(GpxRoute route, String gpxText) async {
    if (!isSupported) return;
    await _methods.invokeMethod<void>('uploadRoute', {
      'id': route.id,
      'metadataJson': jsonEncode(route.toJson()),
      'gpxText': gpxText,
    });
  }

  /// Full GPX text for a route already seen via [listRemoteRoutes].
  static Future<String> downloadGpx(String id) async {
    final result = await _methods.invokeMethod<String>('downloadGpx', {
      'id': id,
    });
    if (result == null) {
      throw StateError('iCloud rota içeriği indirilemedi: $id');
    }
    return result;
  }

  /// Removes a route's backup from iCloud - used when two devices backed up
  /// the same ride and one copy is kept over the other (see route_dedup.dart)
  /// - never touches either device's own local route library.
  static Future<void> deleteRoute(String id) async {
    if (!isSupported) return;
    await _methods.invokeMethod<void>('deleteRoute', {'id': id});
  }
}
