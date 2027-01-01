import Flutter
import UIKit
import UniformTypeIdentifiers

/// iOS folder backup: pick a Files folder (iCloud Drive or Google Drive)
/// and write GPX bytes into the security-scoped bookmark.
final class BackupFolderBridge: NSObject, UIDocumentPickerDelegate {
  static let channelName = "com.rideatlas.app/backup_folder"

  private static var associatedBridge: BackupFolderBridge?
  private var pendingPick: FlutterResult?
  private weak var presenter: UIViewController?

  static func attach(messenger: FlutterBinaryMessenger, presenter: UIViewController?) {
    let bridge = BackupFolderBridge()
    bridge.presenter = presenter
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      bridge.handle(call, result: result)
    }
    // Keep the bridge alive for the engine lifetime.
    associatedBridge = bridge
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "pickFolder":
      pickFolder(result)
    case "writeFile":
      let args = call.arguments as? [String: Any]
      let uri = args?["uri"] as? String
      let fileName = args?["fileName"] as? String
      let bytes = (args?["bytes"] as? FlutterStandardTypedData)?.data
      guard let uri, let fileName, let bytes else {
        result(false)
        return
      }
      result(writeFile(uri: uri, fileName: fileName, bytes: bytes))
    case "folderDisplayName":
      let uri = (call.arguments as? [String: Any])?["uri"] as? String
      result(uri.flatMap { displayName($0) })
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func pickFolder(_ result: @escaping FlutterResult) {
    if pendingPick != nil {
      result(FlutterError(code: "busy", message: "Folder picker already open", details: nil))
      return
    }
    guard let presenter = presenter ?? UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow })?
      .rootViewController else {
      result(nil)
      return
    }
    pendingPick = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let result = pendingPick
    pendingPick = nil
    guard let url = urls.first else {
      result?(nil)
      return
    }
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    do {
      let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
      result?([
        "uri": data.base64EncodedString(),
        "name": url.lastPathComponent,
      ])
    } catch {
      result?(FlutterError(code: "bookmark", message: error.localizedDescription, details: nil))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPick?(nil)
    pendingPick = nil
  }

  private func resolve(_ uri: String) -> URL? {
    guard let data = Data(base64Encoded: uri) else { return nil }
    var stale = false
    return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
  }

  private func displayName(_ uri: String) -> String? {
    guard let url = resolve(uri) else { return nil }
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    return url.lastPathComponent
  }

  private func writeFile(uri: String, fileName: String, bytes: Data) -> Bool {
    guard let folder = resolve(uri) else { return false }
    let accessed = folder.startAccessingSecurityScopedResource()
    defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
    let dest = folder.appendingPathComponent(fileName)
    do {
      try bytes.write(to: dest, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}
