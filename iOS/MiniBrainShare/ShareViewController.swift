import MiniBrainCore
import UIKit

/// Share › MiniBrain. Copies what was shared into the App Group inbox and
/// closes; the app saves it (right away if running, else on next open).
final class ShareViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Saving to MiniBrain…"
        label.font = .preferredFont(forTextStyle: .headline)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { @MainActor in
            var saved = 0
            if let inbox = ShareInbox.shared() {
                saved = await SharedItemLoader.collect(providers, into: inbox)
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(ShareInbox.didShareNotification as CFString), nil, nil, true)
            }
            label.text = saved > 0 ? (saved == 1 ? "Saved to MiniBrain" : "Saved \(saved) items to MiniBrain") : "Nothing MiniBrain can save"
            try? await Task.sleep(for: .milliseconds(saved > 0 ? 700 : 1400))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
