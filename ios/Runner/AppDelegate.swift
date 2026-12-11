import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var photoBridge: PhotoBridge?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    let didLaunch = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    if let flutterController = window?.rootViewController as? FlutterViewController {
      photoBridge = PhotoBridge(controller: flutterController)
    }
    return didLaunch
  }
}
