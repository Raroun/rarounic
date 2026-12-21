import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let desiredFrame = NSRect(x: self.frame.origin.x, y: self.frame.origin.y, width: 1280, height: 820)
    self.contentViewController = flutterViewController
    self.setFrame(desiredFrame, display: true)
    self.minSize = NSSize(width: 880, height: 620)
    self.title = "Rarounic"
    self.collectionBehavior.insert(.fullScreenPrimary)
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerSpellCheckChannel(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  /// Native offline macOS spell-check channel backed by NSSpellChecker.shared.
  private func registerSpellCheckChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "rarounic/spell_check",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "checkText",
            let args = call.arguments as? [String: Any],
            let text = args["text"] as? String,
            !text.isEmpty else {
        result([])
        return
      }
      let requestedLocale = (args["locale"] as? String ?? "").lowercased()
      let checker = NSSpellChecker.shared
      var lang: String? = nil
      if requestedLocale.hasPrefix("de") {
        lang = checker.availableLanguages.first(where: { $0.lowercased().hasPrefix("de") })
      } else if requestedLocale.hasPrefix("en") {
        lang = checker.availableLanguages.first(where: { $0.lowercased().hasPrefix("en") })
      }

      let nsText = text as NSString
      let totalLen = nsText.length
      var offset = 0
      var spans: [[String: Any]] = []

      while offset < totalLen {
        let range = checker.checkSpelling(
          of: text,
          startingAt: offset,
          language: lang,
          wrap: false,
          inSpellDocumentWithTag: 0,
          wordCount: nil
        )
        if range.location == NSNotFound || range.length == 0 {
          break
        }
        let end = range.location + range.length
        if end > totalLen {
          break
        }
        let guesses = checker.guesses(
          forWordRange: range,
          in: text,
          language: lang,
          inSpellDocumentWithTag: 0
        ) ?? []
        spans.append([
          "start": range.location,
          "end": end,
          "suggestions": Array(guesses.prefix(5)),
        ])
        offset = max(end, offset + 1)
      }
      result(spans)
    }
  }

  func window(
    _ window: NSWindow,
    willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
  ) -> NSApplication.PresentationOptions {
    return [.fullScreen, .autoHideDock, .autoHideMenuBar]
  }
}
