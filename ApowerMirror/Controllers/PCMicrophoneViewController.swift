import UIKit

final class PCMicrophoneViewController: UIViewController {
    private let status = UILabel()
    private let toggle = UIButton(type: .system)
    private var timer: Timer?
    private var requesting = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Windows Microphone Test"
        view.backgroundColor = .systemBackground
        let instructions = UILabel()
        instructions.numberOfLines = 0
        instructions.text = "Experimental Free Fire test (iOS 18.2+).\n\n1. Enable Settings > Accessibility > Audio & Visual > Add Audio in Calls.\n2. Enable this test and allow permission.\n3. Connect USB and start InfinityCast-MicTest.exe on Windows.\n4. Open Free Fire and turn on voice chat.\n\nUse headphones. iOS may play the injected voice locally too. Compatible status is not proof teammates hear you; confirm with a friend. Stop the Windows test to mute immediately."
        status.numberOfLines = 0
        toggle.setTitle("Enable microphone test", for: .normal)
        toggle.addTarget(self, action: #selector(toggleTest), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [instructions, status, toggle])
        stack.axis = .vertical; stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])
        refresh()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        timer?.invalidate(); timer = nil
    }
    private func refresh() {
        if #available(iOS 18.2, *) {
            status.text = PCMicrophoneReceiver.shared.message
            toggle.setTitle(PCMicrophoneReceiver.shared.enabled ? "Disable microphone test" : "Enable microphone test", for: .normal)
            toggle.isEnabled = !requesting
        } else {
            status.text = "Requires iOS 18.2 or later."
            toggle.isEnabled = false
        }
    }
    @objc private func toggleTest() {
        guard #available(iOS 18.2, *) else { return }
        if PCMicrophoneReceiver.shared.enabled { PCMicrophoneReceiver.shared.stop(); refresh(); return }
        requesting = true; refresh()
        Task { @MainActor in
            await PCMicrophoneReceiver.shared.enable()
            requesting = false; refresh()
        }
    }
}
