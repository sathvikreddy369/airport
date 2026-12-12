import AppKit
import CoreImage
import Foundation

// MARK: - Models

struct LanAddress: Decodable {
    let name: String
    let address: String
}

struct ActivePair: Decodable {
    let uri: String
    let expiresAt: Double
    let host: String
    let port: Int
}

struct InboxItem: Decodable {
    let id: String
    let type: String
    let filename: String?
    let path: String?
    let savedPath: String?
    let text: String?
    let bytes: Int
    let deviceName: String
    let receivedAt: String
}

struct OutboxItem: Decodable {
    let id: String
    let type: String
    let filename: String?
    let text: String?
    let bytes: Int
    let createdAt: String
    let delivered: Bool
}

struct MacSettings: Decodable {
    let saveBehavior: String
    let unsavedRetentionDays: Int
    let deleteStagingAfterSave: Bool
    let autoCopyText: Bool
}

struct PairedDevice: Decodable {
    let deviceId: String
    let deviceName: String
    let createdAt: String
}

struct ReceiverState: Decodable {
    let revision: Int
    let items: [InboxItem]
    let outbox: [OutboxItem]
    let devices: [PairedDevice]?
    let settings: MacSettings?
    let activePair: ActivePair?
    let port: Int
    let lanUrls: [LanAddress]
    let fingerprint256: String
    let receiveDir: String
    let activeTransfers: Int
    let aoaStatus: String
    let bleStatus: String
    let startupNotice: String?
}

enum ReceiverLifecycleState {
    case starting
    case ready(ReceiverState)
    case unavailable(String)
}

// MARK: - Adaptive Views

final class AdaptiveCardView: NSView {
    private let cornerRadius: CGFloat
    private let bgColor: NSColor
    private let borderColor: NSColor

    init(
        cornerRadius: CGFloat = 10,
        bgColor: NSColor = .controlBackgroundColor,
        borderColor: NSColor = .separatorColor
    ) {
        self.cornerRadius = cornerRadius
        self.bgColor = bgColor
        self.borderColor = borderColor
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = bgColor.cgColor
            layer?.borderColor = borderColor.cgColor
        }
    }
}

final class StatusDotView: NSView {
    var dotColor: NSColor = .systemOrange {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = bounds.width / 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = dotColor.cgColor
        }
    }
}

// MARK: - Helpers

func applyAppTheme(_ mode: String) {
    switch mode {
    case "light":
        NSApp.appearance = NSAppearance(named: .aqua)
    case "dark":
        NSApp.appearance = NSAppearance(named: .darkAqua)
    default:
        NSApp.appearance = nil
    }
}

func formatByteCount(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

func isTcpPortOpen(host: String = "127.0.0.1", port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return false }
    defer { close(fd) }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    inet_pton(AF_INET, host, &addr.sin_addr)

    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return res == 0
}

func makeQrImage(from string: String, size: CGFloat = 180) -> NSImage? {
    guard let data = string.data(using: .utf8),
          let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(data, forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scaleX = size / output.extent.size.width
    let scaleY = size / output.extent.size.height
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
    let rep = NSCIImageRep(ciImage: scaled)
    let img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img
}

func symbolImage(_ name: String, color: NSColor = .secondaryLabelColor, size: CGFloat = 16) -> NSImageView {
    let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    let iv = NSImageView(image: img ?? NSImage())
    iv.contentTintColor = color
    iv.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        iv.widthAnchor.constraint(equalToConstant: size + 6),
        iv.heightAnchor.constraint(equalToConstant: size + 6)
    ])
    return iv
}

// MARK: - Receiver Lifecycle Controller

final class ReceiverController {
    let receiverPort: UInt16 = 8765
    let uiPort: UInt16 = 8766

    private var ownedProcess: Process?
    private var pollTimer: Timer?
    private var sseTask: URLSessionDataTask?
    private var sseSession: URLSession?
    private var uiToken: String = ""
    private(set) var currentState: ReceiverLifecycleState = .starting
    var onStateChanged: ((ReceiverLifecycleState) -> Void)?

    var receiveDir: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: "receiveDir"), !saved.isEmpty {
                return saved
            }
            let legacy = NSHomeDirectory() + "/Documents/projects/transfer/mac-receiver/received"
            if FileManager.default.fileExists(atPath: legacy) {
                return legacy
            }
            return (NSHomeDirectory() as NSString).appendingPathComponent("Downloads/Transfer")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "receiveDir")
        }
    }

    func resolveReceiverBinary() -> String? {
        var candidates: [String] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent().path {
            candidates.append("\(execDir)/TransferReceiver")
        }
        candidates.append(Bundle.main.bundlePath + "/Contents/Resources/TransferReceiver")
        candidates.append(NSHomeDirectory() + "/Documents/projects/transfer/swift-receiver/.build/release/TransferReceiver")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func resolveHelperBinary(_ name: String) -> String? {
        var candidates: [String] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent().path {
            candidates.append("\(execDir)/\(name)")
        }
        candidates.append(Bundle.main.bundlePath + "/Contents/Resources/\(name)")
        candidates.append(NSHomeDirectory() + "/Documents/projects/transfer/mac-app/native/\(name)")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start() {
        stopOwnedProcess()
        updateState(.starting)

        guard let receiverPath = resolveReceiverBinary() else {
            updateState(.unavailable("Bundled TransferReceiver binary not found. Rebuild Airport.app."))
            return
        }

        if isTcpPortOpen(port: receiverPort) || isTcpPortOpen(port: uiPort) {
            updateState(.unavailable("Port \(receiverPort) or \(uiPort) is already in use by another process. Quit it and click Retry."))
            return
        }

        var args = [
            "--port", "\(receiverPort)",
            "--ui-port", "\(uiPort)",
            "--dir", receiveDir,
            "--aoa",
            "--ble"
        ]
        if let aoaBin = resolveHelperBinary("aoa-bridge") {
            args.append(contentsOf: ["--aoa-bin", aoaBin])
        }
        if let bleBin = resolveHelperBinary("ble-peripheral") {
            args.append(contentsOf: ["--ble-bin", bleBin])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: receiverPath)
        proc.arguments = args

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()

        proc.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.ownedProcess === terminated {
                    self.ownedProcess = nil
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = errText.isEmpty
                        ? "Receiver exited (code \(terminated.terminationStatus))."
                        : "Receiver stopped: \(errText.prefix(240))"
                    self.updateState(.unavailable(msg))
                }
            }
        }

        do {
            try proc.run()
            ownedProcess = proc
        } catch {
            updateState(.unavailable("Failed to launch Swift receiver: \(error.localizedDescription)"))
            return
        }

        pollUntilReady(attemptsLeft: 25)
    }

    private func pollUntilReady(attemptsLeft: Int) {
        guard ownedProcess != nil else { return }
        fetchState { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let state):
                self.loadUiToken()
                self.updateState(.ready(state))
                self.startSseListener()
                self.startPolling()
            case .failure(let err):
                if attemptsLeft > 0, self.ownedProcess?.isRunning == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        self.pollUntilReady(attemptsLeft: attemptsLeft - 1)
                    }
                } else {
                    self.stopOwnedProcess()
                    self.updateState(.unavailable("Receiver failed health check: \(err.localizedDescription)"))
                }
            }
        }
    }

    private func loadUiToken() {
        let tokenPath = (NSHomeDirectory() as NSString).appendingPathComponent(".transfer-mac/ui-token")
        if let raw = try? String(contentsOfFile: tokenPath, encoding: .utf8) {
            uiToken = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func startSseListener() {
        sseTask?.cancel()
        sseSession?.invalidateAndCancel()
        guard let url = URL(string: "http://127.0.0.1:\(uiPort)/events") else { return }

        final class SseDelegate: NSObject, URLSessionDataDelegate {
            let onEvent: () -> Void
            init(onEvent: @escaping () -> Void) { self.onEvent = onEvent }
            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                if let text = String(data: data, encoding: .utf8), text.contains("data:") {
                    DispatchQueue.main.async { self.onEvent() }
                }
            }
        }

        let delegate = SseDelegate { [weak self] in
            self?.refreshState()
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        sseSession = session
        let task = session.dataTask(with: url)
        sseTask = task
        task.resume()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshState()
        }
    }

    func refreshState() {
        guard ownedProcess != nil else { return }
        fetchState { [weak self] result in
            guard let self else { return }
            if case .success(let state) = result {
                self.updateState(.ready(state))
            }
        }
    }

    private func fetchState(completion: @escaping (Result<ReceiverState, Error>) -> Void) {
        guard let url = URL(string: "http://127.0.0.1:\(uiPort)/api/state") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { data, _, error in
            DispatchQueue.main.async {
                if let error {
                    completion(.failure(error))
                    return
                }
                guard let data else {
                    completion(.failure(NSError(domain: "Transfer", code: -1)))
                    return
                }
                do {
                    let decoded = try JSONDecoder().decode(ReceiverState.self, from: data)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }
            }
        }.resume()
    }

    func postJson(path: String, body: [String: Any], completion: ((Bool) -> Void)? = nil) {
        guard let url = URL(string: "http://127.0.0.1:\(uiPort)\(path)"),
              let data = try? JSONSerialization.data(withJSONObject: body) else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !uiToken.isEmpty {
            req.setValue(uiToken, forHTTPHeaderField: "X-Control-Token")
        }
        req.httpBody = data
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode ?? 500 < 300
            DispatchQueue.main.async {
                self.refreshState()
                completion?(ok)
            }
        }.resume()
    }

    func stopOwnedProcess() {
        pollTimer?.invalidate()
        pollTimer = nil
        sseTask?.cancel()
        sseTask = nil
        sseSession?.invalidateAndCancel()
        sseSession = nil

        guard let proc = ownedProcess else { return }
        ownedProcess = nil
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(2.0)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    private func updateState(_ state: ReceiverLifecycleState) {
        currentState = state
        onStateChanged?(state)
    }
}

// MARK: - Drop Zone View

final class FileDropView: NSView {
    var onFilesDropped: (([URL]) -> Void)?
    private var isHighlighted = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg = isHighlighted ? NSColor.controlAccentColor.withAlphaComponent(0.08) : NSColor.controlBackgroundColor
            bg.setFill()
            let fillPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
            fillPath.fill()

            let borderPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12)
            let dash: [CGFloat] = [6, 4]
            borderPath.setLineDash(dash, count: 2, phase: 0)
            borderPath.lineWidth = isHighlighted ? 2.0 : 1.2
            (isHighlighted ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
            borderPath.stroke()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isHighlighted = false
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !urls.isEmpty else {
            return false
        }
        onFilesDropped?(urls)
        return true
    }
}

// MARK: - Settings Sheet

final class SettingsViewController: NSViewController {
    private let receiver: ReceiverController
    private let qrImageView = NSImageView()
    private let qrUriField = NSTextField(labelWithString: "")
    private let receiveDirField = NSTextField(labelWithString: "")
    private let autoCopyCheckbox = NSButton(checkboxWithTitle: "Auto-copy incoming text to Mac clipboard", target: nil, action: nil)
    private let deleteStagingCheckbox = NSButton(checkboxWithTitle: "Remove staging copy after saving to Downloads / Save As…", target: nil, action: nil)
    private let saveBehaviorPopup = NSPopUpButton()
    private let retentionPopup = NSPopUpButton()
    private let themeControl = NSSegmentedControl(labels: ["System", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private let devicesLabel = NSTextField(labelWithString: "")
    private let revokeBtn = NSButton(title: "Revoke All Paired", target: nil, action: nil)
    private let transportLabel = NSTextField(labelWithString: "")
    private var latestPairUri: String?
    private var pairedDevices: [PairedDevice] = []

    init(receiver: ReceiverController) {
        self.receiver = receiver
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 490, height: 620))
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let title = NSTextField(labelWithString: "Settings & Pairing")
        title.font = .boldSystemFont(ofSize: 16)

        autoCopyCheckbox.target = self
        autoCopyCheckbox.action = #selector(toggleAutoCopy)

        deleteStagingCheckbox.target = self
        deleteStagingCheckbox.action = #selector(toggleDeleteStaging)

        saveBehaviorPopup.addItems(withTitles: [
            "Ask where to save",
            "Save directly to Downloads",
            "Stage only (decide later)"
        ])
        saveBehaviorPopup.target = self
        saveBehaviorPopup.action = #selector(changeSaveBehavior)
        let saveRow = NSStackView(views: [NSTextField(labelWithString: "Incoming files:"), saveBehaviorPopup])
        saveRow.alignment = .centerY
        saveRow.spacing = 8

        retentionPopup.addItems(withTitles: [
            "Never (keep forever)",
            "After 1 day",
            "After 7 days",
            "After 30 days"
        ])
        retentionPopup.target = self
        retentionPopup.action = #selector(changeRetention)
        let retRow = NSStackView(views: [NSTextField(labelWithString: "Delete unsaved staging:"), retentionPopup])
        retRow.alignment = .centerY
        retRow.spacing = 8

        let savedTheme = UserDefaults.standard.string(forKey: "themeMode") ?? "system"
        themeControl.selectedSegment = savedTheme == "light" ? 1 : (savedTheme == "dark" ? 2 : 0)
        themeControl.target = self
        themeControl.action = #selector(changeTheme)
        let themeRow = NSStackView(views: [NSTextField(labelWithString: "Appearance:"), themeControl])
        themeRow.alignment = .centerY
        themeRow.spacing = 8

        receiveDirField.stringValue = receiver.receiveDir
        receiveDirField.lineBreakMode = .byTruncatingMiddle

        let chooseDirBtn = NSButton(title: "Choose Folder…", target: self, action: #selector(chooseFolder))
        let openDirBtn = NSButton(title: "Open in Finder", target: self, action: #selector(openFolder))
        let dirRow = NSStackView(views: [chooseDirBtn, openDirBtn])
        dirRow.spacing = 8

        let newQrBtn = NSButton(title: "New Pairing QR", target: self, action: #selector(generateQr))
        newQrBtn.bezelStyle = .rounded
        let copyUriBtn = NSButton(title: "Copy Pairing URI", target: self, action: #selector(copyUri))
        let qrBtnRow = NSStackView(views: [newQrBtn, copyUriBtn])
        qrBtnRow.spacing = 8

        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.wantsLayer = true
        qrImageView.layer?.backgroundColor = NSColor.white.cgColor
        qrImageView.layer?.cornerRadius = 8
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            qrImageView.widthAnchor.constraint(equalToConstant: 150),
            qrImageView.heightAnchor.constraint(equalToConstant: 150)
        ])

        qrUriField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        qrUriField.textColor = .secondaryLabelColor
        qrUriField.lineBreakMode = .byTruncatingMiddle

        devicesLabel.font = .systemFont(ofSize: 12)
        devicesLabel.textColor = .secondaryLabelColor
        revokeBtn.target = self
        revokeBtn.action = #selector(revokeAllDevices)
        revokeBtn.bezelStyle = .rounded
        let devRow = NSStackView(views: [devicesLabel, revokeBtn])
        devRow.alignment = .centerY
        devRow.spacing = 8

        transportLabel.font = .systemFont(ofSize: 12)
        transportLabel.textColor = .secondaryLabelColor

        let doneBtn = NSButton(title: "Done", target: self, action: #selector(closeSheet))
        doneBtn.keyEquivalent = "\r"

        let stack = NSStackView(views: [
            title,
            themeRow,
            saveRow,
            retRow,
            deleteStagingCheckbox,
            autoCopyCheckbox,
            NSTextField(labelWithString: "Staging Receive Folder:"),
            receiveDirField,
            dirRow,
            NSTextField(labelWithString: "Pair Android Phone:"),
            qrBtnRow,
            qrImageView,
            qrUriField,
            devRow,
            transportLabel,
            doneBtn
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -18)
        ])

        refreshFromState()
    }

    func refreshFromState() {
        guard case .ready(let state) = receiver.currentState else {
            transportLabel.stringValue = "Receiver not ready."
            return
        }
        if let s = state.settings {
            autoCopyCheckbox.state = s.autoCopyText ? .on : .off
            deleteStagingCheckbox.state = s.deleteStagingAfterSave ? .on : .off
            switch s.saveBehavior {
            case "downloads": saveBehaviorPopup.selectItem(at: 1)
            case "stage": saveBehaviorPopup.selectItem(at: 2)
            default: saveBehaviorPopup.selectItem(at: 0)
            }
            switch s.unsavedRetentionDays {
            case 0: retentionPopup.selectItem(at: 0)
            case 1: retentionPopup.selectItem(at: 1)
            case 30: retentionPopup.selectItem(at: 3)
            default: retentionPopup.selectItem(at: 2)
            }
        }
        pairedDevices = state.devices ?? []
        if pairedDevices.isEmpty {
            devicesLabel.stringValue = "Paired devices: None"
            revokeBtn.isHidden = true
        } else {
            let names = pairedDevices.map { $0.deviceName }.joined(separator: ", ")
            devicesLabel.stringValue = "Paired: \(names)"
            revokeBtn.isHidden = false
        }

        transportLabel.stringValue = "USB AOA: \(state.aoaStatus)  ·  Bluetooth LE: \(state.bleStatus)"
        if let pair = state.activePair {
            latestPairUri = pair.uri
            qrImageView.image = makeQrImage(from: pair.uri)
            qrUriField.stringValue = pair.uri
        } else {
            qrUriField.stringValue = "Click New Pairing QR to generate a 5-minute code."
        }
    }

    @objc private func toggleAutoCopy() {
        receiver.postJson(path: "/api/settings", body: ["autoCopyText": autoCopyCheckbox.state == .on])
    }

    @objc private func toggleDeleteStaging() {
        receiver.postJson(path: "/api/settings", body: ["deleteStagingAfterSave": deleteStagingCheckbox.state == .on])
    }

    @objc private func changeSaveBehavior() {
        let idx = saveBehaviorPopup.indexOfSelectedItem
        let value = idx == 1 ? "downloads" : (idx == 2 ? "stage" : "ask")
        receiver.postJson(path: "/api/settings", body: ["saveBehavior": value])
    }

    @objc private func changeRetention() {
        let idx = retentionPopup.indexOfSelectedItem
        let days = idx == 0 ? 0 : (idx == 1 ? 1 : (idx == 3 ? 30 : 7))
        receiver.postJson(path: "/api/settings", body: ["unsavedRetentionDays": days])
    }

    @objc private func changeTheme() {
        let mode: String
        switch themeControl.selectedSegment {
        case 1: mode = "light"
        case 2: mode = "dark"
        default: mode = "system"
        }
        UserDefaults.standard.set(mode, forKey: "themeMode")
        applyAppTheme(mode)
    }

    @objc private func revokeAllDevices() {
        for dev in pairedDevices {
            receiver.postJson(path: "/api/devices/revoke", body: ["deviceId": dev.deviceId])
        }
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            receiver.receiveDir = url.path
            receiveDirField.stringValue = url.path
            receiver.start()
        }
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: receiver.receiveDir))
    }

    @objc private func generateQr() {
        receiver.postJson(path: "/api/pair/start", body: [:]) { [weak self] _ in
            self?.refreshFromState()
        }
    }

    @objc private func copyUri() {
        guard let uri = latestPairUri else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(uri, forType: .string)
    }

    @objc private func closeSheet() {
        dismiss(nil)
    }
}

// MARK: - Main Window View Controller

final class MainViewController: NSViewController {
    private let receiver: ReceiverController
    private let appLaunchIso: String
    private var handledTextIds = Set<String>()
    private var promptedFileIds = Set<String>()
    private var isPromptingSave = false
    private var textStatusById: [String: String] = [:]
    private var lastItems: [InboxItem] = []
    private var lastRenderedRevision: Int = -1

    private let statusPill = AdaptiveCardView(cornerRadius: 10)
    private let statusDot = StatusDotView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    private let statusTitle = NSTextField(labelWithString: "Starting…")
    private let statusSubtitle = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let settingsButton = NSButton(title: "Settings…", target: nil, action: nil)

    private let dropView = FileDropView()
    private let scrollView = NSScrollView()
    private let listStack = NSStackView()
    private weak var activeSettingsVC: SettingsViewController?

    init(receiver: ReceiverController) {
        self.receiver = receiver
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.appLaunchIso = fmt.string(from: Date())
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 660))
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // Status header card
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10)
        ])

        statusTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        statusSubtitle.font = .systemFont(ofSize: 12)
        statusSubtitle.textColor = .secondaryLabelColor
        statusSubtitle.lineBreakMode = .byTruncatingMiddle

        retryButton.target = self
        retryButton.action = #selector(retryReceiver)
        retryButton.isHidden = true

        settingsButton.target = self
        settingsButton.action = #selector(openSettings)
        settingsButton.bezelStyle = .rounded

        let titleCol = NSStackView(views: [statusTitle, statusSubtitle])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2

        let headerRow = NSStackView(views: [statusDot, titleCol, retryButton, settingsButton])
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        statusPill.addSubview(headerRow)
        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: statusPill.topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: statusPill.leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: statusPill.trailingAnchor),
            headerRow.bottomAnchor.constraint(equalTo: statusPill.bottomAnchor)
        ])

        // Drop zone & Send actions
        dropView.translatesAutoresizingMaskIntoConstraints = false
        dropView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        dropView.onFilesDropped = { [weak self] urls in
            self?.sendLocalFiles(urls)
        }

        let dropIcon = symbolImage("arrow.up.doc", color: .controlAccentColor, size: 18)
        let dropLabel = NSTextField(labelWithString: "Drop files or folders here to send to your Android device")
        dropLabel.font = .systemFont(ofSize: 13, weight: .medium)
        dropLabel.textColor = .secondaryLabelColor

        let dropTitleRow = NSStackView(views: [dropIcon, dropLabel])
        dropTitleRow.alignment = .centerY
        dropTitleRow.spacing = 6

        let chooseBtn = NSButton(title: "Choose Files…", target: self, action: #selector(chooseFiles))
        chooseBtn.bezelStyle = .rounded
        chooseBtn.controlSize = .regular

        let chooseFolderBtn = NSButton(title: "Choose Folder…", target: self, action: #selector(chooseFolder))
        chooseFolderBtn.bezelStyle = .rounded
        chooseFolderBtn.controlSize = .regular

        let clipBtn = NSButton(title: "Send Clipboard", target: self, action: #selector(sendClipboard))
        clipBtn.bezelStyle = .rounded
        clipBtn.controlSize = .regular

        let sendBtns = NSStackView(views: [chooseBtn, chooseFolderBtn, clipBtn])
        sendBtns.spacing = 10

        let dropInner = NSStackView(views: [dropTitleRow, sendBtns])
        dropInner.orientation = .vertical
        dropInner.alignment = .centerX
        dropInner.spacing = 10
        dropInner.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(dropInner)
        NSLayoutConstraint.activate([
            dropInner.centerXAnchor.constraint(equalTo: dropView.centerXAnchor),
            dropInner.centerYAnchor.constraint(equalTo: dropView.centerYAnchor)
        ])

        // Transfers list
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        listStack.translatesAutoresizingMaskIntoConstraints = false

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = listStack
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let root = NSStackView(views: [statusPill, dropView, scrollView])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            statusPill.widthAnchor.constraint(equalTo: root.widthAnchor),
            dropView.widthAnchor.constraint(equalTo: root.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: root.widthAnchor),
            listStack.widthAnchor.constraint(equalTo: scrollView.widthAnchor, constant: -14)
        ])

        receiver.onStateChanged = { [weak self] state in
            self?.renderState(state)
            self?.activeSettingsVC?.refreshFromState()
        }
        renderState(receiver.currentState)
    }

    private func renderState(_ state: ReceiverLifecycleState) {
        switch state {
        case .starting:
            statusDot.dotColor = .systemOrange
            statusTitle.stringValue = "Starting"
            statusSubtitle.stringValue = "Starting receiver and verifying health…"
            retryButton.isHidden = true
        case .unavailable(let reason):
            statusDot.dotColor = .systemRed
            statusTitle.stringValue = "Unavailable"
            statusSubtitle.stringValue = reason
            retryButton.isHidden = false
        case .ready(let data):
            let helperStopped = data.aoaStatus == "stopped" || data.bleStatus == "stopped"
            statusDot.dotColor = helperStopped ? .systemOrange : .systemGreen
            statusTitle.stringValue = helperStopped ? "Ready (helper stopped)" : "Ready to receive"
            let ips = data.lanUrls.map { "\($0.address):\(data.port)" }.joined(separator: ", ")
            var sub = ips.isEmpty ? "Loopback only" : "HTTPS \(ips)  ·  USB: \(data.aoaStatus)  ·  BLE: \(data.bleStatus)"
            if let notice = data.startupNotice {
                sub = "\(notice) · \(sub)"
            }
            statusSubtitle.stringValue = sub
            retryButton.isHidden = !helperStopped
            lastItems = data.items
            processAutoCopy(items: data.items, autoCopy: data.settings?.autoCopyText ?? true)
            handleIncomingFileBehavior(items: data.items, saveBehavior: data.settings?.saveBehavior ?? "ask")
            if data.revision != lastRenderedRevision {
                lastRenderedRevision = data.revision
                renderTransfers(data)
            }
        }
    }

    private func processAutoCopy(items: [InboxItem], autoCopy: Bool) {
        for item in items where item.type == "text" {
            if handledTextIds.contains(item.id) { continue }
            handledTextIds.insert(item.id)

            if item.receivedAt >= appLaunchIso, autoCopy, let text = item.text {
                let pb = NSPasteboard.general
                pb.clearContents()
                if pb.setString(text, forType: .string) {
                    textStatusById[item.id] = "Copied to Mac clipboard"
                } else {
                    textStatusById[item.id] = "Received"
                }
            } else {
                textStatusById[item.id] = "Received"
            }
        }
    }

    private func handleIncomingFileBehavior(items: [InboxItem], saveBehavior: String) {
        guard saveBehavior != "stage", !isPromptingSave else { return }

        for item in items where item.type == "file" {
            if promptedFileIds.contains(item.id) { continue }
            promptedFileIds.insert(item.id)
            if item.receivedAt >= appLaunchIso && item.savedPath == nil {
                if saveBehavior == "downloads" {
                    receiver.postJson(path: "/api/inbox/save-to-downloads", body: ["id": item.id])
                } else {
                    promptSaveAs(for: item)
                    break
                }
            }
        }
    }

    private func promptSaveAs(for item: InboxItem) {
        guard let window = view.window else { return }
        isPromptingSave = true
        let panel = NSSavePanel()
        panel.title = "Save Received File"
        panel.message = "Choose where to save \"\(item.filename ?? "file")\" from \(item.deviceName)"
        panel.nameFieldStringValue = item.filename ?? "received-file"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true

        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.isPromptingSave = false
            if response == .OK, let destUrl = panel.url {
                self.receiver.postJson(path: "/api/inbox/save-as", body: [
                    "id": item.id,
                    "destPath": destUrl.path
                ])
            }
        }
    }

    private func renderTransfers(_ data: ReceiverState) {
        let savedOrigin = scrollView.contentView.bounds.origin
        listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if !data.outbox.isEmpty {
            let hdr = NSTextField(labelWithString: "Outgoing (Mac → Phone)")
            hdr.font = .systemFont(ofSize: 12, weight: .semibold)
            hdr.textColor = .secondaryLabelColor
            let clearDeliveredBtn = NSButton(title: "Clear Delivered", target: self, action: #selector(clearDeliveredClicked))
            clearDeliveredBtn.bezelStyle = .rounded
            clearDeliveredBtn.controlSize = .small
            let outHdrRow = NSStackView(views: [hdr, clearDeliveredBtn])
            outHdrRow.alignment = .centerY
            outHdrRow.spacing = 8
            listStack.addArrangedSubview(outHdrRow)

            for item in data.outbox {
                let icon = symbolImage(item.type == "file" ? "arrow.up.circle.fill" : "text.bubble.fill", color: .systemBlue)
                let title = item.type == "file"
                    ? "\(item.filename ?? "file") (\(formatByteCount(item.bytes)))"
                    : (item.text ?? "")
                let status = item.delivered ? "Delivered" : "Waiting for phone"
                let btn = NSButton(title: "Remove", target: self, action: #selector(removeOutboxClicked(_:)))
                btn.identifier = NSUserInterfaceItemIdentifier(item.id)
                btn.bezelStyle = .rounded
                listStack.addArrangedSubview(makeRow(icon: icon, title: title, subtitle: status, buttons: [btn]))
            }
        }

        let inHdr = NSTextField(labelWithString: "Incoming (Phone → Mac)")
        inHdr.font = .systemFont(ofSize: 12, weight: .semibold)
        inHdr.textColor = .secondaryLabelColor
        let clearHistBtn = NSButton(title: "Clear History", target: self, action: #selector(clearHistoryClicked))
        clearHistBtn.bezelStyle = .rounded
        clearHistBtn.controlSize = .small
        let inHdrRow = NSStackView(views: [inHdr, clearHistBtn])
        inHdrRow.alignment = .centerY
        inHdrRow.spacing = 8
        listStack.addArrangedSubview(inHdrRow)

        if data.items.isEmpty {
            let empty = NSTextField(labelWithString: "No incoming transfers yet.")
            empty.textColor = .secondaryLabelColor
            listStack.addArrangedSubview(empty)
        } else {
            for item in data.items.prefix(40) {
                if item.type == "file" {
                    let icon = symbolImage("doc.fill", color: .systemIndigo)
                    let title = "\(item.filename ?? "file") (\(formatByteCount(item.bytes)))"
                    let savedInfo = item.savedPath.map { "Saved to \(($0 as NSString).deletingLastPathComponent)" } ?? "Not saved yet"
                    let sub = "\(savedInfo) · \(item.deviceName)"

                    let dlBtn = NSButton(title: "Downloads", target: self, action: #selector(saveToDownloadsClicked(_:)))
                    dlBtn.identifier = NSUserInterfaceItemIdentifier(item.id)
                    dlBtn.bezelStyle = .rounded

                    let saveAsBtn = NSButton(title: "Save As…", target: self, action: #selector(saveAsClicked(_:)))
                    saveAsBtn.identifier = NSUserInterfaceItemIdentifier(item.id)
                    saveAsBtn.bezelStyle = .rounded

                    var btns: [NSButton] = [dlBtn, saveAsBtn]
                    if item.savedPath != nil {
                        let revBtn = NSButton(title: "Reveal in Finder", target: self, action: #selector(revealClicked(_:)))
                        revBtn.identifier = NSUserInterfaceItemIdentifier(item.id)
                        revBtn.bezelStyle = .rounded
                        btns = [revBtn, dlBtn, saveAsBtn]
                    }

                    listStack.addArrangedSubview(makeRow(icon: icon, title: title, subtitle: sub, buttons: btns))
                } else {
                    let icon = symbolImage("text.quote", color: .systemTeal)
                    let title = item.text ?? ""
                    let stateText = textStatusById[item.id] ?? "Received"
                    let sub = "\(stateText) · \(item.deviceName)"
                    let btn = NSButton(title: "Copy", target: self, action: #selector(copyTextClicked(_:)))
                    btn.identifier = NSUserInterfaceItemIdentifier(item.text ?? "")
                    btn.bezelStyle = .rounded
                    listStack.addArrangedSubview(makeRow(icon: icon, title: title, subtitle: sub, buttons: [btn]))
                }
            }
        }

        listStack.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: savedOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func makeRow(icon: NSImageView, title: String, subtitle: String, buttons: [NSButton]) -> NSView {
        let card = AdaptiveCardView(cornerRadius: 8)
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 13, weight: .medium)
        t.lineBreakMode = .byTruncatingMiddle

        let s = NSTextField(labelWithString: subtitle)
        s.font = .systemFont(ofSize: 11)
        s.textColor = .secondaryLabelColor
        s.lineBreakMode = .byTruncatingMiddle

        let col = NSStackView(views: [t, s])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 2

        let btnStack = NSStackView(views: buttons)
        btnStack.spacing = 6

        let row = NSStackView(views: [icon, col, btnStack])
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            card.widthAnchor.constraint(equalToConstant: 626)
        ])
        return card
    }

    private func sendLocalFiles(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let rootName = url.lastPathComponent
                let baseLen = url.standardizedFileURL.path.count + 1
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let fileURL as URL in enumerator {
                        let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                        if vals?.isDirectory == true || vals?.isRegularFile != true { continue }
                        let fullPath = fileURL.standardizedFileURL.path
                        let relSub = fullPath.count > baseLen ? String(fullPath.dropFirst(baseLen)) : fileURL.lastPathComponent
                        receiver.postJson(
                            path: "/api/outbox/local-file",
                            body: ["filePath": fullPath, "relativePath": "\(rootName)/\(relSub)"]
                        )
                    }
                }
            } else {
                receiver.postJson(path: "/api/outbox/local-file", body: ["filePath": url.path])
            }
        }
    }

    @objc private func retryReceiver() {
        receiver.start()
    }

    @objc private func openSettings() {
        let vc = SettingsViewController(receiver: receiver)
        activeSettingsVC = vc
        presentAsSheet(vc)
    }

    @objc private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            sendLocalFiles(panel.urls)
        }
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK {
            sendLocalFiles(panel.urls)
        }
    }

    @objc private func sendClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let alert = NSAlert()
            alert.messageText = "Clipboard is empty"
            alert.informativeText = "Copy text or a link first, then click Send Clipboard."
            alert.runModal()
            return
        }
        receiver.postJson(path: "/api/outbox/text", body: ["text": text])
    }

    @objc private func saveToDownloadsClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        receiver.postJson(path: "/api/inbox/save-to-downloads", body: ["id": id])
    }

    @objc private func saveAsClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let item = lastItems.first(where: { $0.id == id }) else { return }
        promptSaveAs(for: item)
    }

    @objc private func revealClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, !id.isEmpty else { return }
        receiver.postJson(path: "/api/reveal", body: ["id": id])
    }

    @objc private func copyTextClicked(_ sender: NSButton) {
        guard let text = sender.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func removeOutboxClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        receiver.postJson(path: "/api/outbox/remove", body: ["id": id])
    }

    @objc private func clearDeliveredClicked() {
        receiver.postJson(path: "/api/outbox/clear-delivered", body: [:])
    }

    @objc private func clearHistoryClicked() {
        receiver.postJson(path: "/api/inbox/clear-history", body: [:])
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    let receiver = ReceiverController()
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyAppTheme(UserDefaults.standard.string(forKey: "themeMode") ?? "system")
        let vc = MainViewController(receiver: receiver)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 540, height: 480)
        win.title = "Airport"
        if let icon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = icon
        }
        win.contentViewController = vc
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        receiver.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .ready(let state) = receiver.currentState, state.activeTransfers > 0 {
            let alert = NSAlert()
            alert.messageText = "Transfer in progress"
            alert.informativeText = "A file transfer is currently active. Quitting will cancel it."
            alert.addButton(withTitle: "Keep Open")
            alert.addButton(withTitle: "Quit and Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                return .terminateCancel
            }
        }
        receiver.stopOwnedProcess()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        receiver.stopOwnedProcess()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
