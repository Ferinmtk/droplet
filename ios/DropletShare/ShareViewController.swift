import SwiftUI
import UIKit
import ObjectiveC

/// "droplet" in the Share sheet. It only copies what's shared into the App Group and leaves a
/// job for the app (extensions get little memory and a short life): the app sends it.
final class ShareViewController: UIViewController {
    private lazy var model = ShareModel(context: extensionContext, open: { [weak self] url in
        self?.openApp(url) ?? false
    })

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView().environmentObject(model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        model.load()
    }

    /// Extensions can't open apps through the normal API. The extension's own UIApplication
    /// is on the responder chain, though, and answers `openURL:options:completionHandler:`.
    /// If iOS ever refuses, the job still waits for the next time droplet opens.
    private func openApp(_ url: URL) -> Bool {
        let sel = NSSelectorFromString("openURL:options:completionHandler:")
        var r: UIResponder? = self
        while let cur = r {
            if cur.responds(to: sel), !(cur is UIViewController), !(cur is UIView),
               let m = class_getInstanceMethod(type(of: cur), sel) {
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let f = unsafeBitCast(method_getImplementation(m), to: Open.self)
                f(cur, sel, url as NSURL, NSDictionary(), nil)
                return true
            }
            r = cur.next
        }
        return false
    }
}
