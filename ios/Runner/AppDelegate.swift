import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Native GPS buffer for screen-off recording — Android's
    // RecordingLocationService equivalent. Register once the messenger exists.
    RecordingNativeBridge.attach(messenger: engineBridge.applicationRegistrar.messenger())
    BackupFolderBridge.attach(
      messenger: engineBridge.applicationRegistrar.messenger(),
      presenter: window?.rootViewController
    )
  }
}
