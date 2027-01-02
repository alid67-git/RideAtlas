import Flutter
import Foundation

/// Latest recording snapshot from Dart's `GpsRecorder` and the way back for
/// CarPlay button taps. Same channel as Android Auto; see
/// `lib/services/car_bridge.dart`. Dart stays the source of truth.
final class CarPlayBridge {
  static let shared = CarPlayBridge()
  static let channelName = "com.rideatlas.app/car"

  /// Set in Info.plist by `ios/enable_carplay.py`.
  static var isEnabled: Bool {
    Bundle.main.object(forInfoDictionaryKey: "RideAtlasCarPlayEnabled") as? Bool ?? false
  }

  enum State: String {
    case idle, recording, paused
  }

  struct Snapshot {
    var state: State = .idle
    var distanceKm: Double = 0
    var durationSeconds: Int = 0
    var altitudeMeters: Double?
    var isAutoPaused = false
    var languageCode = CarPlayBridge.deviceLanguage
  }

  private var channel: FlutterMethodChannel?
  private(set) var snapshot = Snapshot()
  private(set) var isReady = false
  var onChange: (() -> Void)?

  private static var deviceLanguage: String {
    let code = String((Locale.preferredLanguages.first ?? "tr").prefix(2))
    return ["tr", "en", "de"].contains(code) ? code : "tr"
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "updateState" else {
        result(FlutterMethodNotImplemented)
        return
      }
      if let args = call.arguments as? [String: Any] {
        self?.apply(args)
      }
      result(nil)
    }
    self.channel = channel
  }

  private func apply(_ args: [String: Any]) {
    var next = Snapshot()
    next.state = State(rawValue: args["state"] as? String ?? "") ?? .idle
    next.distanceKm = (args["distanceKm"] as? NSNumber)?.doubleValue ?? 0
    next.durationSeconds = (args["durationSeconds"] as? NSNumber)?.intValue ?? 0
    next.altitudeMeters = (args["altitudeMeters"] as? NSNumber)?.doubleValue
    next.isAutoPaused = args["isAutoPaused"] as? Bool ?? false
    next.languageCode = args["languageCode"] as? String ?? next.languageCode
    snapshot = next
    let wasReady = isReady
    isReady = true
    if !wasReady && onChange != nil {
      // First contact after a cold CarPlay launch: pick up an open ride.
      send("sync")
    }
    onChange?()
  }

  /// Called when the car screen appears.
  func connect(onChange: @escaping () -> Void) {
    self.onChange = onChange
    if isReady { send("sync") }
  }

  func disconnect() {
    onChange = nil
  }

  /// Sends a command to Dart. `completion` gets a result code such as
  /// "ok", "saved", "permission" or "error".
  func send(_ command: String, completion: ((String) -> Void)? = nil) {
    guard let channel, isReady else {
      completion?("error")
      return
    }
    channel.invokeMethod(command, arguments: nil) { result in
      completion?(result as? String ?? "error")
    }
  }
}
