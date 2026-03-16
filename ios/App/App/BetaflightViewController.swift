import UIKit
import Capacitor

class BetaflightViewController: CAPBridgeViewController {
    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(BetaflightBlePlugin())
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Extend web content behind the status bar so env(safe-area-inset-*) returns real values
        webView?.scrollView.contentInsetAdjustmentBehavior = .never
        additionalSafeAreaInsets = .zero
    }

    override var prefersStatusBarHidden: Bool {
        return false
    }
}
