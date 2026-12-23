// 型別檢查用的 FlutterMacOS 替身：只宣告 app/macos/Runner 的 Swift 檔用到的型別與方法，
// 讓沒有 FlutterMacOS 框架的環境也能檢查 AppDelegate、LocalService、MainFlutterWindow、SelfUpdater 能否編譯。
// 在 Mac 上：把這個檔與 Runner 的 Swift 檔（拿掉 import FlutterMacOS）放在同一個暫存目錄，執行
//   xcrun swiftc -typecheck [-D DEBUG] -target arm64-apple-macos12.0 stub.swift AppDelegate.swift LocalService.swift MainFlutterWindow.swift SelfUpdater.swift SelfUpdatePubkeys.swift
// Runner 用到新的 Flutter 介面時照實補上宣告。
import Cocoa

protocol FlutterBinaryMessenger: AnyObject {}
final class FakeMessenger: FlutterBinaryMessenger {}

class FlutterMethodCall: NSObject {
  var method: String = ""
  var arguments: Any?
}
typealias FlutterResult = (Any?) -> Void
let FlutterMethodNotImplemented: NSObject = NSObject()
class FlutterError: NSObject {
  init(code: String, message: String?, details: Any?) {}
}
class FlutterStandardTypedData: NSObject {
  init(bytes: Data) {}
}
class FlutterMethodChannel: NSObject {
  init(name: String, binaryMessenger: FlutterBinaryMessenger) {}
  func setMethodCallHandler(_ handler: ((FlutterMethodCall, @escaping FlutterResult) -> Void)?) {}
  func invokeMethod(_ method: String, arguments: Any?) {}
  func invokeMethod(_ method: String, arguments: Any?, result: FlutterResult?) {}
}

@objc protocol FlutterAppLifecycleDelegate: NSObjectProtocol {
  @objc optional func handleOpen(_ urls: [URL]) -> Bool
}
class FlutterPluginRegistrar: NSObject {
  var messenger: FlutterBinaryMessenger { FakeMessenger() }
  func addApplicationDelegate(_ delegate: FlutterAppLifecycleDelegate) {}
}
class FlutterEngine: NSObject {
  var binaryMessenger: FlutterBinaryMessenger { FakeMessenger() }
}
class FlutterView: NSView {}
class FlutterViewController: NSViewController {
  var engine: FlutterEngine { FlutterEngine() }
  func registrar(forPlugin: String) -> FlutterPluginRegistrar { FlutterPluginRegistrar() }
}
class FlutterAppDelegate: NSObject, NSApplicationDelegate {
  var mainFlutterWindow: NSWindow?
  func applicationWillFinishLaunching(_ notification: Notification) {}
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }
}
func RegisterGeneratedPlugins(registry: FlutterViewController) {}
