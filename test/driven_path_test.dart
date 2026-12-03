import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:rideatlas/models/track_point.dart';
import 'package:rideatlas/services/driven_path.dart';

TrackPoint _pt(double lat, double lon, DateTime time) =>
    TrackPoint(latLng: LatLng(lat, lon), time: time);

void main() {
  group('drivenDistanceMeters', () {
    test('counts a clear driving hop', () {
      final t0 = DateTime.utc(2026, 11, 16, 10);
      // ~1.1 km in 90 s ≈ 44 km/h
      final points = [
        _pt(7.9, 98.3, t0),
        _pt(7.91, 98.3, t0.add(const Duration(seconds: 90))),
      ];
      final m = drivenDistanceMeters(points);
      expect(m, greaterThan(900));
      expect(m, lessThan(1400));
    });

    test('ignores near-stationary GPS crawl', () {
      final t0 = DateTime.utc(2026, 11, 16, 10);
      // ~80 m in 5 min ≈ 1 km/h — below stationary floor
      final points = [
        _pt(7.9, 98.3, t0),
        _pt(7.9007, 98.3, t0.add(const Duration(minutes: 5))),
        _pt(7.9014, 98.3, t0.add(const Duration(minutes: 10))),
      ];
      expect(drivenDistanceMeters(points), 0);
    });

    test('ignores teleport jumps', () {
      final t0 = DateTime.utc(2026, 11, 16, 10);
      final points = [
        _pt(7.9, 98.3, t0),
        // ~50 km in 1 min → jump
        _pt(8.35, 98.3, t0.add(const Duration(minutes: 1))),
      ];
      expect(drivenDistanceMeters(points), 0);
    });

    test('counts sparse myTracks-style 5-minute touring hops', () {
      // Mirrors the Dec 2026 Phuket export: ~5 min interval, multi-km legs
      // at touring speed. Old 2 km / 5:00 caps kept only ~11 km of ~300.
      final t0 = DateTime.utc(2026, 12, 2, 0, 36, 38);
      final points = <TrackPoint>[
        _pt(7.92265, 98.27969, t0),
        // ~2.9 km in 5:00 ≈ 35 km/h
        _pt(7.90546, 98.29962, t0.add(const Duration(minutes: 5))),
        // ~2.7 km in 5:01 — previously rejected as gap > 5:00
        _pt(7.90578, 98.32382, t0.add(const Duration(minutes: 10, seconds: 1))),
        // ~5.5 km in 5:00 ≈ 66 km/h — previously rejected as ≥2 km hop
        _pt(7.88000, 98.37000, t0.add(const Duration(minutes: 15, seconds: 1))),
      ];
      final km = drivenDistanceMeters(points) / 1000.0;
      expect(km, greaterThan(10));
      expect(km, lessThan(15));
    });

    test('still drops an overnight GPS-off gap', () {
      final t0 = DateTime.utc(2026, 12, 2, 13, 54);
      final points = [
        _pt(8.95, 98.84, t0),
        _pt(8.95, 98.84, t0.add(const Duration(hours: 12))),
      ];
      expect(drivenDistanceMeters(points), 0);
    });
  });
}
