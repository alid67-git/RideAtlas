import Flutter
import Foundation

/// Dart ↔ native bridge for [RecordingLocationManager].
///
/// Channel names and method shapes match Android `RecordingNativeBridge` so
/// `lib/services/native_recording.dart` can treat both platforms the same.
enum RecordingNativeBridge {
  static let methodChannelName = "com.rideatlas.app/recording"
  static let eventChannelName = "com.rideatlas.app/recording_events"

  private static var eventSink: FlutterEventSink?

  static func attach(messenger: FlutterBinaryMessenger) {
    let methods = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: messenger
    )
    methods.setMethodCallHandler { call, result in
      handle(call: call, result: result)
    }

    let events = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: messenger
    )
    events.setStreamHandler(RecordingEventStreamHandler())
  }

  static func emitPoint(_ point: [String: Any]) {
    DispatchQueue.main.async {
      eventSink?(point)
    }
  }

  private static func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let recorder = RecordingLocationManager.shared
    let args = call.arguments as? [String: Any]

    switch call.method {
    case "start":
      let title = args?["title"] as? String ?? "RideAtlas"
      let text = args?["text"] as? String ?? "Recording your ride"
      let startedAtMs = (args?["startedAtMs"] as? NSNumber)?.int64Value
      let manualPaused = args?["manualPaused"] as? Bool ?? false
      let battery = (args?["batteryStartPercent"] as? NSNumber)?.intValue
      recorder.start(
        title: title,
        text: text,
        startedAtMs: startedAtMs,
        manualPaused: manualPaused,
        batteryStartPercent: battery
      )
      result(true)

    case "stop":
      result(recorder.stop())

    case "discard":
      recorder.discard()
      result(nil)

    case "setPaused":
      let paused = args?["paused"] as? Bool ?? false
      let manualPaused = args?["manualPaused"] as? Bool
      recorder.setPaused(paused, manualPaused: manualPaused)
      result(nil)

    case "getPoints":
      result(recorder.snapshotPoints())

    case "getPointsSince":
      let index = (args?["index"] as? NSNumber)?.intValue ?? 0
      result(recorder.pointsSince(index))

    case "isRunning":
      result(recorder.isRunning)

    case "getSession":
      result(recorder.readSession())

    case "saveSession":
      let startedAtMs =
        (args?["startedAtMs"] as? NSNumber)?.int64Value
        ?? Int64(Date().timeIntervalSince1970 * 1000)
      let manualPaused = args?["manualPaused"] as? Bool ?? false
      let nativePaused = args?["nativePaused"] as? Bool ?? false
      let title = args?["title"] as? String ?? "RideAtlas"
      let text = args?["text"] as? String ?? "Recording your ride"
      let battery = (args?["batteryStartPercent"] as? NSNumber)?.intValue
      let pauseStartedAtMs = (args?["pauseStartedAtMs"] as? NSNumber)?.int64Value
      var pauses: [[String: Int64]] = []
      if let raw = args?["completedPauses"] as? [[String: Any]] {
        for item in raw {
          pauses.append([
            "durationMs": (item["durationMs"] as? NSNumber)?.int64Value ?? 0,
            "endMs": (item["endMs"] as? NSNumber)?.int64Value ?? 0,
          ])
        }
      }
      recorder.writeSession(
        startedAtMs: startedAtMs,
        manualPaused: manualPaused,
        nativePaused: nativePaused,
        title: title,
        text: text,
        batteryStartPercent: battery,
        pauseStartedAtMs: pauseStartedAtMs,
        completedPauses: pauses
      )
      result(nil)

    case "hasInterruptedSession":
      result(recorder.hasInterruptedSession())

    case "getOrphanedPoints":
      result(recorder.orphanedPoints())

    case "clearOrphanedPoints":
      recorder.clearOrphanedPoints()
      result(nil)

    case "replaceAllPoints":
      let raw = args?["points"] as? [[String: Any]] ?? []
      var mapped: [[String: Any]] = []
      for item in raw {
        guard let lat = item["latitude"] as? NSNumber,
              let lng = item["longitude"] as? NSNumber
        else { continue }
        mapped.append([
          "latitude": lat.doubleValue,
          "longitude": lng.doubleValue,
          "altitude": (item["altitude"] as? NSNumber)?.doubleValue ?? 0,
          "speed": (item["speed"] as? NSNumber)?.doubleValue ?? 0,
          "bearing": (item["bearing"] as? NSNumber)?.doubleValue ?? 0,
          "timeMs": (item["timeMs"] as? NSNumber)?.int64Value ?? 0,
          "accuracy": (item["accuracy"] as? NSNumber)?.doubleValue ?? 0,
        ])
      }
      result(recorder.replaceAllPoints(mapped))

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private final class RecordingEventStreamHandler: NSObject, FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
      -> FlutterError?
    {
      RecordingNativeBridge.eventSink = events
      return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
      RecordingNativeBridge.eventSink = nil
      return nil
    }
  }
}
