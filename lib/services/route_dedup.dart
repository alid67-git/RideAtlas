import '../models/gpx_route.dart';

/// Whether [a] and [b] look like the same real-world ride recorded on two
/// separate devices (e.g. a rider's old and new iPhone, both signed into the
/// same iCloud account, that both happened to record the same ride) rather
/// than two unrelated routes. Used by iCloud backup to avoid keeping two
/// separate backups of what's actually one ride.
///
/// Deliberately works from each route's already-cached [GpxRoute] metadata
/// (start time + bounding box) rather than the full GPX content, so iCloud
/// backup can compare routes cheaply (one small metadata file per route)
/// without downloading and parsing every point first.
///
/// Two signals, both required:
/// - Started within [startTolerance] of each other - the strongest signal,
///   since two unrelated rides essentially never start at the same moment.
/// - Their bounding boxes overlap at all - a sanity check so, say, two
///   separate commutes that both happen to start at 9am on different days
///   don't get merged just because they share a start time of day. Overlap
///   (not "centers are close") specifically handles one device recording
///   only part of the ride (e.g. its battery died early) - its bounding box
///   is then smaller than, but still contained within, the other's.
bool isSameRide(
  GpxRoute a,
  GpxRoute b, {
  Duration startTolerance = const Duration(minutes: 5),
}) {
  final aStart = a.startedAt;
  final bStart = b.startedAt;
  if (aStart == null || bStart == null) return false;
  if (aStart.difference(bStart).abs() > startTolerance) return false;
  return _boundsOverlap(a, b);
}

bool _boundsOverlap(GpxRoute a, GpxRoute b) {
  final latOverlap = a.south <= b.north && b.south <= a.north;
  final lonOverlap = a.west <= b.east && b.west <= a.east;
  return latOverlap && lonOverlap;
}

/// Picks which of two same-ride recordings (see [isSameRide]) to keep as the
/// single iCloud backup - the rider's own "daha detaylı ve düzgün ve uzun
/// kayıt" (more detailed, proper and long recording) request, made concrete:
/// prefer the longer recording (it captured more of the actual ride), unless
/// the two are close enough in length (within 5%) that "longer" isn't a
/// meaningful difference - then prefer the one with more points, since a
/// denser track draws smoother and more accurately. Never deletes anything
/// itself; the caller decides what to do with the one not picked.
GpxRoute pickBetterRide(GpxRoute a, GpxRoute b) {
  final aDuration = a.durationSeconds ?? 0;
  final bDuration = b.durationSeconds ?? 0;
  if (aDuration == 0 && bDuration == 0) {
    return a.pointCount >= b.pointCount ? a : b;
  }
  final aIsLonger = aDuration >= bDuration;
  final longer = aIsLonger ? a : b;
  final longerDuration = aIsLonger ? aDuration : bDuration;
  final shorterDuration = aIsLonger ? bDuration : aDuration;
  if (longerDuration > 0 &&
      (longerDuration - shorterDuration) / longerDuration < 0.05) {
    return a.pointCount >= b.pointCount ? a : b;
  }
  return longer;
}
