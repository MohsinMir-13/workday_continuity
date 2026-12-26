import Foundation
import PDFKit
#if os(macOS)
import AppKit
import FlutterMacOS
#else
import UIKit
import Flutter
#endif

/// Renders PDF pages to PNG with the system's PDFKit. Documents are opened
/// from bytes already in memory (nothing is written to disk), kept by handle
/// until closed, and only ever drawn as images: no scripts, links or forms
/// are run. All work happens on one serial background queue.
final class PdfPages {
  static let maxBytes = 20 * 1024 * 1024
  static let maxPages = 500
  static let maxWidthPx = 2400
  static let maxOpen = 4

  private let queue = DispatchQueue(label: "workday_continuity.pdf")
  private var documents: [Int: PDFDocument] = [:]
  private var nextHandle = 1

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    queue.async {
      let reply: Any?
      switch call.method {
      case "open": reply = self.open(args)
      case "render": reply = self.render(args)
      case "close":
        if let h = args["handle"] as? Int { self.documents.removeValue(forKey: h) }
        reply = nil
      default: reply = FlutterMethodNotImplemented
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  private func failure(_ code: String, _ message: String) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }

  private func open(_ args: [String: Any]) -> Any {
    guard let typed = args["bytes"] as? FlutterStandardTypedData else {
      return failure("INVALID_ARGUMENT", "PDF bytes are required.")
    }
    let data = typed.data
    if data.count > PdfPages.maxBytes { return failure("TOO_LARGE", "This PDF is too large to preview.") }
    guard let document = PDFDocument(data: data) else {
      return failure("INVALID_PDF", "This file is not a readable PDF.")
    }
    if document.isLocked || document.isEncrypted && !document.unlock(withPassword: "") {
      return failure("LOCKED", "This PDF is protected by a password.")
    }
    if documents.count >= PdfPages.maxOpen, let oldest = documents.keys.min() {
      documents.removeValue(forKey: oldest)
    }
    let handle = nextHandle
    nextHandle += 1
    documents[handle] = document
    let count = min(document.pageCount, PdfPages.maxPages)
    var sizes: [Double] = []
    for index in 0..<count {
      let box = document.page(at: index)?.bounds(for: .cropBox) ?? .zero
      sizes.append(Double(max(box.width, 1)))
      sizes.append(Double(max(box.height, 1)))
    }
    return ["handle": handle, "pageCount": document.pageCount, "sizes": sizes]
  }

  private func render(_ args: [String: Any]) -> Any {
    guard
      let handle = args["handle"] as? Int,
      let index = args["page"] as? Int,
      let requested = args["width"] as? Int,
      let document = documents[handle],
      index >= 0, index < min(document.pageCount, PdfPages.maxPages),
      let page = document.page(at: index)
    else {
      return failure("INVALID_ARGUMENT", "Unknown document or page.")
    }
    let box = page.bounds(for: .cropBox)
    guard box.width > 0, box.height > 0 else { return failure("INVALID_PDF", "This page is empty.") }
    let width = CGFloat(min(max(requested, 64), PdfPages.maxWidthPx))
    // Very tall pages are capped too, so one page cannot need gigabytes.
    let height = min(width * box.height / box.width, CGFloat(PdfPages.maxWidthPx * 3))
    let size = CGSize(width: width, height: height)
    guard let png = PdfPages.png(page: page, size: size) else {
      return failure("RENDER_FAILED", "This page could not be drawn.")
    }
    return FlutterStandardTypedData(bytes: png)
  }

  #if os(macOS)
  private static func png(page: PDFPage, size: CGSize) -> Data? {
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep)
    else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    draw(page: page, in: context.cgContext, size: size)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
  }
  #else
  private static func png(page: PDFPage, size: CGSize) -> Data? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
      // UIKit's origin is top-left; PDF drawing expects bottom-left.
      ctx.cgContext.translateBy(x: 0, y: size.height)
      ctx.cgContext.scaleBy(x: 1, y: -1)
      draw(page: page, in: ctx.cgContext, size: size)
    }
    return image.pngData()
  }
  #endif

  private static func draw(page: PDFPage, in cg: CGContext, size: CGSize) {
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    cg.fill(CGRect(origin: .zero, size: size))
    let box = page.bounds(for: .cropBox)
    cg.scaleBy(x: size.width / box.width, y: size.width / box.width)
    cg.translateBy(x: -box.minX, y: -box.minY)
    page.draw(with: .cropBox, to: cg)
  }
}
