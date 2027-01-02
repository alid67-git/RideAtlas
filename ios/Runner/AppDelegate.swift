import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// Engine shared by the phone window and CarPlay. Only created in builds
  /// where `ios/enable_carplay.py` turned CarPlay on; every other build
  /// keeps Flutter's default storyboard engine.
  private(set) var sharedEngine: FlutterEngine?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if CarPlayBridge.isEnabled {
      // CarPlay may launch the app with no phone scene, so Dart has to run
      // headless.
      let engine = FlutterEngine(
        name: "rideatlas.shared", project: nil, allowHeadlessExecution: true)
      engine.run()
      GeneratedPluginRegistrant.register(with: engine)
      attachBridges(messenger: engine.binaryMessenger, presenter: nil)
      sharedEngine = engine
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    attachBridges(
      messenger: engineBridge.applicationRegistrar.messenger(),
      presenter: window?.rootViewController
    )
  }

  private func attachBridges(messenger: FlutterBinaryMessenger, presenter: UIViewController?) {
    // Native GPS buffer for screen-off recording — Android's
    // RecordingLocationService equivalent. Register once the messenger exists.
    RecordingNativeBridge.attach(messenger: messenger)
    BackupFolderBridge.attach(messenger: messenger, presenter: presenter)
    CarPlayBridge.shared.attach(messenger: messenger)
  }
}
