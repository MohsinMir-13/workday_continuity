import Foundation
import FlutterMacOS

public class WorkdayLocalStoragePlugin: NSObject, FlutterPlugin {
  var pdf: PdfPages?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "workday_continuity/native_storage",
      binaryMessenger: registrar.messenger
    )
    let instance = WorkdayLocalStoragePlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)

    let pdfChannel = FlutterMethodChannel(
      name: "workday_continuity/pdf",
      binaryMessenger: registrar.messenger
    )
    let pdf = PdfPages()
    pdfChannel.setMethodCallHandler { call, result in pdf.handle(call, result: result) }
    instance.pdf = pdf // keep it alive with the plugin
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "excludeDirectoryFromBackup" else {
      result(FlutterMethodNotImplemented)
      return
    }

    guard
      let arguments = call.arguments as? [String: Any],
      let rawPath = arguments["path"] as? String,
      !rawPath.isEmpty
    else {
      result(FlutterError(
        code: "INVALID_ARGUMENT",
        message: "A non-empty directory path is required.",
        details: nil
      ))
      return
    }

    let url = URL(fileURLWithPath: rawPath, isDirectory: true)
    do {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutableURL = url
      try mutableURL.setResourceValues(values)
      result(nil)
    } catch {
      result(FlutterError(
        code: "BACKUP_EXCLUSION_FAILED",
        message: "Could not exclude local application data from device backup.",
        details: String(describing: error)
      ))
    }
  }
}
