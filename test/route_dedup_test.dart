import 'package:flutter_test/flutter_test.dart';
import 'package:rideatlas/models/gpx_route.dart';
import 'package:rideatlas/services/route_dedup.dart';

GpxRoute _route({
  required String id,
  required DateTime startedAt,
  required int durationSeconds,
  required int pointCount,
  double north = 41.1,
  double south = 41.0,
  double east = 29.1,
  double west = 29.0,
}) {
  return GpxRoute(
    id: id,
    name: id,
    importedAt: startedAt,
    distanceMeters: 10000,
    elevationGainMeters: 0,
    elevationLossMeters: 0,
    minElevation: null,
    maxElevation: null,
    durationSeconds: durationSeconds,
    pointCount: pointCount,
    north: north,
    south: south,
    east: east,
    west: west,
    startedAt: startedAt,
  );
}

void main() {
  final start = DateTime(2026, 8, 13, 9, 0, 0);

  group('isSameRide', () {
    test('matches two overlapping recordings starting close together', () {
      final a = _route(
        id: 'a',
        startedAt: start,
        durationSeconds: 3600,
        pointCount: 3600,
      );
      final b = _route(
        id: 'b',
        startedAt: start.add(const Duration(seconds: 90)),
        durationSeconds: 3500,
        pointCount: 1200,
      );
      expect(isSameRide(a, b), isTrue);
    });

    test('does not match rides starting far apart in time', () {
      final a = _route(
        id: 'a',
        startedAt: start,
        durationSeconds: 3600,
        pointCount: 3600,
      );
      final b = _route(
        id: 'b',
        startedAt: start.add(const Duration(days: 1)),
        durationSeconds: 3600,
        pointCount: 3600,
      );
      expect(isSameRide(a, b), isFalse);
    });

    test(
      'does not match same start time but disjoint geography (two unrelated daily commutes)',
      () {
        final a = _route(
          id: 'a',
          startedAt: start,
          durationSeconds: 1800,
          pointCount: 1800,
          north: 41.1,
          south: 41.0,
          east: 29.1,
          west: 29.0,
        );
        final b = _route(
          id: 'b',
          startedAt: start,
          durationSeconds: 1800,
          pointCount: 1800,
          north: 39.1,
          south: 39.0,
          east: 27.1,
          west: 27.0,
        );
        expect(isSameRide(a, b), isFalse);
      },
    );

    test('matches when one device only captured part of the ride', () {
      final full = _route(
        id: 'full',
        startedAt: start,
        durationSeconds: 7200,
        pointCount: 7200,
        north: 41.5,
        south: 41.0,
        east: 29.5,
        west: 29.0,
      );
      final partial = _route(
        id: 'partial',
        startedAt: start.add(const Duration(seconds: 30)),
        durationSeconds: 1800,
        pointCount: 1800,
        north: 41.2,
        south: 41.0,
        east: 29.2,
        west: 29.0,
      );
      expect(isSameRide(full, partial), isTrue);
    });

    test('never matches when either route has no start timestamp', () {
      final a = _route(
        id: 'a',
        startedAt: start,
        durationSeconds: 3600,
        pointCount: 3600,
      );
      final untimed = GpxRoute(
        id: 'b',
        name: 'b',
        importedAt: start,
        distanceMeters: 5000,
        elevationGainMeters: 0,
        elevationLossMeters: 0,
        minElevation: null,
        maxElevation: null,
        durationSeconds: null,
        pointCount: 500,
        north: 41.1,
        south: 41.0,
        east: 29.1,
        west: 29.0,
      );
      expect(isSameRide(a, untimed), isFalse);
    });
  });

  group('pickBetterRide', () {
    test('prefers the meaningfully longer recording', () {
      final longer = _route(
        id: 'longer',
        startedAt: start,
        durationSeconds: 7200,
        pointCount: 1000,
      );
      final shorter = _route(
        id: 'shorter',
        startedAt: start,
        durationSeconds: 1800,
        pointCount: 5000,
      );
      expect(pickBetterRide(longer, shorter).id, 'longer');
      expect(pickBetterRide(shorter, longer).id, 'longer');
    });

    test(
      'prefers the denser recording when durations are within 5% of each other',
      () {
        final sparse = _route(
          id: 'sparse',
          startedAt: start,
          durationSeconds: 3600,
          pointCount: 500,
        );
        final dense = _route(
          id: 'dense',
          startedAt: start,
          durationSeconds: 3620,
          pointCount: 3600,
        );
        expect(pickBetterRide(sparse, dense).id, 'dense');
        expect(pickBetterRide(dense, sparse).id, 'dense');
      },
    );

    test('falls back to point count when neither has a duration', () {
      final a = _route(
        id: 'a',
        startedAt: start,
        durationSeconds: 0,
        pointCount: 10,
      );
      final b = _route(
        id: 'b',
        startedAt: start,
        durationSeconds: 0,
        pointCount: 20,
      );
      expect(pickBetterRide(a, b).id, 'b');
    });
  });
}
