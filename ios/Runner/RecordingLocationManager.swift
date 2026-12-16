import CoreLocation
import Foundation

/// Native GPS owner for an in-progress ride on iOS.
///
/// Dart `Geolocator.getPositionStream` freezes with the Flutter engine when
/// the screen is locked — same class of bug Android solved with
/// `RecordingLocationService`. This manager keeps a `CLLocationManager`
/// alive under `UIBackgroundModes: location`, appends every fix to memory +
/// a JSONL file, and pushes live updates to [RecordingNativeBridge] when
/// Flutter is awake. Dart drains the buffer via `getPointsSince` as a
/// safety net (see [GpsRecorder._attachNativeListeners]).
final class RecordingLocationManager: NSObject, CLLocationManagerDelegate {
  static let shared = RecordingLocationManager()

  private let manager = CLLocationManager()
  private let queue = DispatchQueue(label: "com.rideatlas.recording", qos: .userInitiated)
  private var points: [[String: Any]] = []
  private(set) var isRunning = false
  var isPaused = false

  private var sessionStartedAtMs: Int64 = 0
  private var sessionManualPaused = false
  private var sessionTitle = "RideAtlas"
  private var sessionText = "Recording your ride"
  private var sessionBatteryStart: Int?
  private var sessionPauseStartedAtMs: Int64?
  private var sessionCompletedPauses: [[String: Int64]] = []

  private var pointsURL: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("active_recording_points.jsonl")
  }

  private var sessionURL: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("active_recording_session.json")
  }

  private override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
    manager.distanceFilter = kCLDistanceFilterNone
    manager.activityType = .otherNavigation
    manager.pausesLocationUpdatesAutomatically = false
    manager.allowsBackgroundLocationUpdates = true
    if #available(iOS 11.0, *) {
      manager.showsBackgroundLocationIndicator = true
    }
  }

  // MARK: - Public API (called from bridge)

  func start(
    title: String,
    text: String,
    startedAtMs: Int64?,
    manualPaused: Bool,
    batteryStartPercent: Int?
  ) {
    queue.sync {
      sessionTitle = title
      sessionText = text
      if isRunning {
        return
      }

      let hasPointsFile = FileManager.default.fileExists(atPath: pointsURL.path)
      let existingSession = readSessionUnlocked()
      if hasPointsFile || existingSession != nil {
        reloadPointsFromFileUnlocked()
        isPaused = (existingSession?["nativePaused"] as? Bool) ?? false
        sessionStartedAtMs =
          startedAtMs
          ?? (existingSession?["startedAtMs"] as? Int64)
          ?? Int64(Date().timeIntervalSince1970 * 1000)
        sessionManualPaused =
          (existingSession?["manualPaused"] as? Bool) ?? manualPaused
        sessionBatteryStart =
          batteryStartPercent
          ?? (existingSession?["batteryStartPercent"] as? Int)
        if let pauses = existingSession?["completedPauses"] as? [[String: Int64]] {
          sessionCompletedPauses = pauses
        }
        sessionPauseStartedAtMs = existingSession?["pauseStartedAtMs"] as? Int64
      } else {
        points.removeAll()
        isPaused = false
        sessionStartedAtMs =
          startedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        sessionManualPaused = manualPaused
        sessionBatteryStart = batteryStartPercent
        sessionCompletedPauses = []
        sessionPauseStartedAtMs = nil
        try? FileManager.default.removeItem(at: pointsURL)
      }

      writeSessionUnlocked(
        startedAtMs: sessionStartedAtMs,
        manualPaused: sessionManualPaused,
        nativePaused: isPaused,
        title: sessionTitle,
        text: sessionText,
        batteryStartPercent: sessionBatteryStart,
        pauseStartedAtMs: sessionPauseStartedAtMs,
        completedPauses: sessionCompletedPauses
      )

      isRunning = true
    }

    DispatchQueue.main.async {
      self.manager.requestAlwaysAuthorization()
      self.manager.startUpdatingLocation()
    }
  }

  func stop() -> [[String: Any]] {
    let snapshot = queue.sync { () -> [[String: Any]] in
      let copy = points
      isRunning = false
      isPaused = false
      return copy
    }
    DispatchQueue.main.async {
      self.manager.stopUpdatingLocation()
    }
    clearFiles()
    return snapshot
  }

  func discard() {
    _ = stop()
  }

  func setPaused(_ paused: Bool, manualPaused: Bool?) {
    queue.sync {
      isPaused = paused
      if let manualPaused {
        sessionManualPaused = manualPaused
      }
      if paused {
        if sessionPauseStartedAtMs == nil {
          sessionPauseStartedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }
      } else {
        sessionPauseStartedAtMs = nil
      }
      writeSessionUnlocked(
        startedAtMs: sessionStartedAtMs,
        manualPaused: sessionManualPaused,
        nativePaused: isPaused,
        title: sessionTitle,
        text: sessionText,
        batteryStartPercent: sessionBatteryStart,
        pauseStartedAtMs: sessionPauseStartedAtMs,
        completedPauses: sessionCompletedPauses
      )
    }
  }

  func snapshotPoints() -> [[String: Any]] {
    queue.sync { Array(points) }
  }

  func pointsSince(_ index: Int) -> [[String: Any]] {
    queue.sync {
      if index <= 0 { return Array(points) }
      if index >= points.count { return [] }
      return Array(points[index...])
    }
  }

  func replaceAllPoints(_ newPoints: [[String: Any]]) -> Int {
    queue.sync {
      points = newPoints
      rewritePointsFileUnlocked(newPoints)
      return newPoints.count
    }
  }

  func readSession() -> [String: Any]? {
    queue.sync { readSessionUnlocked() }
  }

  func writeSession(
    startedAtMs: Int64,
    manualPaused: Bool,
    nativePaused: Bool,
    title: String,
    text: String,
    batteryStartPercent: Int?,
    pauseStartedAtMs: Int64?,
    completedPauses: [[String: Int64]]
  ) {
    queue.sync {
      sessionStartedAtMs = startedAtMs
      sessionManualPaused = manualPaused
      isPaused = nativePaused
      sessionTitle = title
      sessionText = text
      sessionBatteryStart = batteryStartPercent
      sessionPauseStartedAtMs = pauseStartedAtMs
      sessionCompletedPauses = completedPauses
      writeSessionUnlocked(
        startedAtMs: startedAtMs,
        manualPaused: manualPaused,
        nativePaused: nativePaused,
        title: title,
        text: text,
        batteryStartPercent: batteryStartPercent,
        pauseStartedAtMs: pauseStartedAtMs,
        completedPauses: completedPauses
      )
    }
  }

  func hasInterruptedSession() -> Bool {
    queue.sync {
      isRunning
        || FileManager.default.fileExists(atPath: sessionURL.path)
        || FileManager.default.fileExists(atPath: pointsURL.path)
    }
  }

  func orphanedPoints() -> [[String: Any]] {
    queue.sync {
      if isRunning { return [] }
      return readPointsFromFileUnlocked()
    }
  }

  func clearOrphanedPoints() {
    clearFiles()
    queue.sync { points.removeAll() }
  }

  // MARK: - CLLocationManagerDelegate

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    for location in locations {
      let timeMs = Int64(location.timestamp.timeIntervalSince1970 * 1000)
      let point: [String: Any] = [
        "latitude": location.coordinate.latitude,
        "longitude": location.coordinate.longitude,
        "altitude": location.altitude,
        "speed": max(0, location.speed),
        "bearing": location.course >= 0 ? location.course : 0.0,
        "timeMs": timeMs,
        "accuracy": location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : 0.0,
      ]

      queue.async {
        // Keep paused fixes out of the persisted track (same as Android),
        // but still emit so Dart auto-pause / HUD can see motion.
        if !self.isPaused {
          self.points.append(point)
          self.appendPointToFileUnlocked(point)
        }
        RecordingNativeBridge.emitPoint(point)
      }
    }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    NSLog("RideAtlas recording location error: \(error.localizedDescription)")
  }

  // MARK: - Persistence

  private func clearFiles() {
    try? FileManager.default.removeItem(at: pointsURL)
    try? FileManager.default.removeItem(at: sessionURL)
  }

  private func appendPointToFileUnlocked(_ point: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(point),
          let data = try? JSONSerialization.data(withJSONObject: point),
          var line = String(data: data, encoding: .utf8)
    else { return }
    line.append("\n")
    guard let payload = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: pointsURL.path) {
      if let handle = try? FileHandle(forWritingTo: pointsURL) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: payload)
      }
    } else {
      try? payload.write(to: pointsURL, options: .atomic)
    }
  }

  private func rewritePointsFileUnlocked(_ newPoints: [[String: Any]]) {
    var body = ""
    for point in newPoints {
      guard JSONSerialization.isValidJSONObject(point),
            let data = try? JSONSerialization.data(withJSONObject: point),
            let line = String(data: data, encoding: .utf8)
      else { continue }
      body.append(line)
      body.append("\n")
    }
    try? body.data(using: .utf8)?.write(to: pointsURL, options: .atomic)
  }

  private func reloadPointsFromFileUnlocked() {
    points = readPointsFromFileUnlocked()
  }

  private func readPointsFromFileUnlocked() -> [[String: Any]] {
    guard let raw = try? String(contentsOf: pointsURL, encoding: .utf8) else {
      return []
    }
    var restored: [[String: Any]] = []
    for line in raw.split(whereSeparator: \.isNewline) {
      guard let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { continue }
      restored.append(obj)
    }
    return restored
  }

  private func writeSessionUnlocked(
    startedAtMs: Int64,
    manualPaused: Bool,
    nativePaused: Bool,
    title: String,
    text: String,
    batteryStartPercent: Int?,
    pauseStartedAtMs: Int64?,
    completedPauses: [[String: Int64]]
  ) {
    var json: [String: Any] = [
      "startedAtMs": startedAtMs,
      "manualPaused": manualPaused,
      "nativePaused": nativePaused,
      "title": title,
      "text": text,
      "completedPauses": completedPauses.map { pause -> [String: Any] in
        [
          "durationMs": pause["durationMs"] ?? 0,
          "endMs": pause["endMs"] ?? 0,
        ]
      },
    ]
    if let batteryStartPercent {
      json["batteryStartPercent"] = batteryStartPercent
    }
    if let pauseStartedAtMs {
      json["pauseStartedAtMs"] = pauseStartedAtMs
    }
    guard JSONSerialization.isValidJSONObject(json),
          let data = try? JSONSerialization.data(withJSONObject: json)
    else { return }
    try? data.write(to: sessionURL, options: .atomic)
  }

  private func readSessionUnlocked() -> [String: Any]? {
    guard let data = try? Data(contentsOf: sessionURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }

    var normalized = obj
    if let started = obj["startedAtMs"] as? NSNumber {
      normalized["startedAtMs"] = started.int64Value
    }
    if let pauseStart = obj["pauseStartedAtMs"] as? NSNumber {
      normalized["pauseStartedAtMs"] = pauseStart.int64Value
    }
    if let pauses = obj["completedPauses"] as? [[String: Any]] {
      normalized["completedPauses"] = pauses.map { pause -> [String: Int64] in
        [
          "durationMs": (pause["durationMs"] as? NSNumber)?.int64Value ?? 0,
          "endMs": (pause["endMs"] as? NSNumber)?.int64Value ?? 0,
        ]
      }
    }
    return normalized
  }
}
