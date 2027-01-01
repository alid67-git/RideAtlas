import Flutter
import Foundation

/// Native half of lib/services/cloud_backup_service.dart: backs up a
/// route's metadata JSON + GPX text into the app's iCloud "ubiquity
/// container" (Documents/routes/), which iOS itself syncs to every device
/// signed into the same iCloud account - this class only reads/writes files
/// there, it doesn't implement the cross-device syncing itself. Requires
/// the iCloud Documents capability + a matching container identifier set up
/// for this app's bundle id in the Apple Developer portal (see
/// Runner.entitlements) - without that, every call below simply fails with
/// "iCloud container unavailable", which the Dart side already treats as
/// "nothing to sync yet" rather than a crash.
final class CloudBackupBridge: NSObject {
  static let shared = CloudBackupBridge()

  private static let containerId = "iCloud.com.rideatlas.rideatlas"
  private static let routesFolder = "routes"

  private let fileManager = FileManager.default

  func attach(binaryMessenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "com.rideatlas.app/icloud",
      binaryMessenger: binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // Ubiquity container lookups and file I/O are documented as
    // potentially slow/blocking - never run them on the main thread.
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        switch call.method {
        case "isAvailable":
          let available =
            self.fileManager.ubiquityIdentityToken != nil
            && self.fileManager.url(forUbiquityContainerIdentifier: Self.containerId) != nil
          self.respond(result, value: available)

        case "listRoutes":
          let jsons = try self.listRouteMetadataJson()
          self.respond(result, value: jsons)

        case "uploadRoute":
          guard let args = call.arguments as? [String: Any],
            let id = args["id"] as? String,
            let metadataJson = args["metadataJson"] as? String,
            let gpxText = args["gpxText"] as? String
          else {
            throw Self.missingArgsError()
          }
          try self.upload(id: id, metadataJson: metadataJson, gpxText: gpxText)
          self.respond(result, value: nil)

        case "downloadGpx":
          guard let args = call.arguments as? [String: Any], let id = args["id"] as? String
          else {
            throw Self.missingArgsError()
          }
          let text = try self.downloadGpx(id: id)
          self.respond(result, value: text)

        case "deleteRoute":
          guard let args = call.arguments as? [String: Any], let id = args["id"] as? String
          else {
            throw Self.missingArgsError()
          }
          try self.delete(id: id)
          self.respond(result, value: nil)

        default:
          DispatchQueue.main.async { result(FlutterMethodNotImplemented) }
        }
      } catch {
        let nsError = error as NSError
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "icloud_error",
              message: nsError.localizedDescription,
              details: nil
            ))
        }
      }
    }
  }

  private func respond(_ result: @escaping FlutterResult, value: Any?) {
    DispatchQueue.main.async { result(value) }
  }

  private static func missingArgsError() -> NSError {
    NSError(
      domain: "CloudBackup", code: 2,
      userInfo: [NSLocalizedDescriptionKey: "Missing arguments"])
  }

  private func routesDirectory() throws -> URL {
    guard let containerUrl = fileManager.url(forUbiquityContainerIdentifier: Self.containerId)
    else {
      throw NSError(
        domain: "CloudBackup", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "iCloud container unavailable"])
    }
    let dir =
      containerUrl
      .appendingPathComponent("Documents")
      .appendingPathComponent(Self.routesFolder)
    if !fileManager.fileExists(atPath: dir.path) {
      try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }

  private func metadataUrl(for id: String, in dir: URL) -> URL {
    dir.appendingPathComponent("\(id).json")
  }

  private func gpxUrl(for id: String, in dir: URL) -> URL {
    dir.appendingPathComponent("\(id).gpx")
  }

  /// Blocks (on the background queue we're already called on) until [url]
  /// is fully downloaded from iCloud, up to [timeout] - iCloud Drive files
  /// can exist locally only as not-yet-downloaded placeholders, and reading
  /// one before it's downloaded would return empty/partial data rather than
  /// the real content.
  private func waitForDownload(_ url: URL, timeout: TimeInterval = 10) {
    try? fileManager.startDownloadingUbiquitousItem(at: url)
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
        values.ubiquitousItemDownloadingStatus == .current
      {
        return
      }
      Thread.sleep(forTimeInterval: 0.2)
    }
  }

  private func listRouteMetadataJson() throws -> [String] {
    let dir = try routesDirectory()
    let files = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    var result: [String] = []
    for file in files where file.pathExtension == "json" {
      waitForDownload(file, timeout: 5)
      if let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) {
        result.append(text)
      }
    }
    return result
  }

  private func upload(id: String, metadataJson: String, gpxText: String) throws {
    let dir = try routesDirectory()
    guard let metadataData = metadataJson.data(using: .utf8),
      let gpxData = gpxText.data(using: .utf8)
    else {
      throw NSError(
        domain: "CloudBackup", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Could not encode route as UTF-8"])
    }
    try metadataData.write(to: metadataUrl(for: id, in: dir), options: .atomic)
    try gpxData.write(to: gpxUrl(for: id, in: dir), options: .atomic)
  }

  private func downloadGpx(id: String) throws -> String {
    let dir = try routesDirectory()
    let url = gpxUrl(for: id, in: dir)
    waitForDownload(url)
    let data = try Data(contentsOf: url)
    guard let text = String(data: data, encoding: .utf8) else {
      throw NSError(
        domain: "CloudBackup", code: 4,
        userInfo: [NSLocalizedDescriptionKey: "Invalid GPX encoding"])
    }
    return text
  }

  private func delete(id: String) throws {
    let dir = try routesDirectory()
    for url in [metadataUrl(for: id, in: dir), gpxUrl(for: id, in: dir)] {
      if fileManager.fileExists(atPath: url.path) {
        try fileManager.removeItem(at: url)
      }
    }
  }
}
