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

    super.awakeFromNib()
  }

  func window(
    _ window: NSWindow,
    willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
  ) -> NSApplication.PresentationOptions {
    return [.fullScreen, .autoHideDock, .autoHideMenuBar]
  }
}
