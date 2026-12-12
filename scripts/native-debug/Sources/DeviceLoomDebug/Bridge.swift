import UIKit
import InjectionLite
import Darwin

private func publish(_ stage: String) {
    guard let token = ProcessInfo.processInfo.environment["DEVICELOOM_NATIVE_DEBUG"],
          let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
    let url = folder.appendingPathComponent("DeviceLoomNativeDebug.json")
    let values: [String: Any] = ["session": token, "pid": getpid(), "stage": stage]
    if let json = try? JSONSerialization.data(withJSONObject: values) { try? json.write(to: url, options: .atomic) }
}

@_cdecl("deviceLoomStart")
public func deviceLoomStart() {
    setbuf(stdout, nil)
    _ = InjectionLite.self
    DispatchQueue.main.async {
        _ = NotificationCenter.default.addObserver(forName: Notification.Name("INJECTION_BUNDLE_NOTIFICATION"), object: nil, queue: .main) { _ in
            DispatchQueue.main.async {
                @MainActor func refresh(_ view: UIView) {
                    view.setNeedsLayout()
                    for child in view.subviews { refresh(child) }
                }
                for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                    for window in scene.windows where !window.isHidden {
                        refresh(window)
                        window.layoutIfNeeded()
                    }
                }
                publish("applied")
            }
        }
        publish("ready")
    }
}
