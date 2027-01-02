import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    if let windowScene = scene as? UIWindowScene,
      let engine = (UIApplication.shared.delegate as? AppDelegate)?.sharedEngine
    {
      // The phone scene can reconnect while CarPlay kept the engine alive.
      engine.viewController = nil
      let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
      _ = controller.loadDefaultSplashScreenView()
      let phoneWindow = UIWindow(windowScene: windowScene)
      phoneWindow.rootViewController = controller
      window = phoneWindow
      phoneWindow.makeKeyAndVisible()
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }
}
