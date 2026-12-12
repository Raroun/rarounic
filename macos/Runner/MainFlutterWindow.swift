import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let desiredFrame = NSRect(x: self.frame.origin.x, y: self.frame.origin.y, width: 1280, height: 820)
    self.contentViewController = flutterViewController
    self.setFrame(desiredFrame, display: true)
    self.minSize = NSSize(width: 880, height: 620)
    self.title = "Rarounic"

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
