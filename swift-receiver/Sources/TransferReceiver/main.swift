import Foundation
import Hummingbird
import HummingbirdTLS
import ServiceLifecycle
import TransferReceiverCore

struct CliOptions {
    var bind: String = "0.0.0.0"
    var port: Int = 8765
    var uiPort: Int = 8766
    var dir: String = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent("received")
    var stateDir: String = (NSHomeDirectory() as NSString).appendingPathComponent(".transfer-mac")
    var maxBytes: Int64 = defaultMaxBytes
    var aoa: Bool = false
    var ble: Bool = false
    var aoaBin: String?
    var bleBin: String?
}

func parseArgs() -> CliOptions {
    var opts = CliOptions()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--bind", i + 1 < args.count {
            opts.bind = args[i + 1]; i += 2
        } else if arg == "--port", i + 1 < args.count, let p = Int(args[i + 1]) {
            opts.port = p; i += 2
        } else if arg == "--ui-port", i + 1 < args.count, let p = Int(args[i + 1]) {
            opts.uiPort = p; i += 2
        } else if arg == "--dir", i + 1 < args.count {
            opts.dir = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path; i += 2
        } else if arg == "--state-dir", i + 1 < args.count {
            opts.stateDir = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path; i += 2
        } else if arg == "--max-bytes", i + 1 < args.count, let m = Int64(args[i + 1]) {
            opts.maxBytes = m; i += 2
        } else if arg == "--aoa" {
            opts.aoa = true; i += 1
        } else if arg == "--ble" {
            opts.ble = true; i += 1
        } else if arg == "--aoa-bin", i + 1 < args.count {
            opts.aoaBin = args[i + 1]; i += 2
        } else if arg == "--ble-bin", i + 1 < args.count {
            opts.bleBin = args[i + 1]; i += 2
        } else {
            i += 1
        }
    }
    return opts
}

@main
struct TransferReceiverMain {
    static func main() async throws {
        let opts = parseArgs()
        let identity = try ensureMacIdentity(stateDir: opts.stateDir)
        let authStore = AuthStore(stateDir: opts.stateDir)
        let inboxStore = InboxStore(stateDir: opts.stateDir)
        let outboxStore = OutboxStore(stateDir: opts.stateDir)
        let settingsStore = SettingsStore(stateDir: opts.stateDir)

        let cleanedPartials = reconcileStalePartials(receiveDir: opts.dir)
        let expiredUnsaved = inboxStore.reconcileExpiredUnsaved(retentionDays: settingsStore.get().unsavedRetentionDays)
        var notices: [String] = []
        if cleanedPartials > 0 { notices.append("Cleaned up \(cleanedPartials) interrupted partial(s)") }
        if expiredUnsaved > 0 { notices.append("Removed \(expiredUnsaved) expired unsaved file(s)") }
        let startupNotice = notices.isEmpty ? nil : notices.joined(separator: " · ")

        var tokenBytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, 24, &tokenBytes)
        let uiToken = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let uiTokenPath = (opts.stateDir as NSString).appendingPathComponent("ui-token")
        FileManager.default.createFile(atPath: uiTokenPath, contents: Data(uiToken.utf8), attributes: [.posixPermissions: 0o600])

        let helpers = HelperSubprocessManager()
        let hub = ReceiverHub(
            receiveDir: opts.dir,
            authStore: authStore,
            inboxStore: inboxStore,
            outboxStore: outboxStore,
            settingsStore: settingsStore,
            identity: identity,
            maxBytes: opts.maxBytes,
            uiToken: uiToken,
            helpers: helpers,
            startupNotice: startupNotice,
            httpsPort: opts.port
        )

        let execDir = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
        if opts.aoa {
            let aoaBin = opts.aoaBin ?? (execDir as NSString).appendingPathComponent("aoa-bridge")
            helpers.startAoa(binPath: aoaBin, receiveDir: opts.dir, authStore: authStore, inboxStore: inboxStore, outboxStore: outboxStore, maxBytes: opts.maxBytes)
        }
        if opts.ble {
            let bleBin = opts.bleBin ?? (execDir as NSString).appendingPathComponent("ble-peripheral")
            helpers.startBle(binPath: bleBin, receiveDir: opts.dir, authStore: authStore, inboxStore: inboxStore)
        }

        let httpsApp = try Application(
            router: buildHttpsRouter(hub: hub),
            server: .tls(tlsConfiguration: identity.tlsConfiguration),
            configuration: .init(address: .hostname(opts.bind, port: opts.port))
        )
        let uiApp = Application(
            router: buildUiRouter(hub: hub),
            configuration: .init(address: .hostname("127.0.0.1", port: opts.uiPort))
        )

        print("TransferReceiver (Swift) listening: HTTPS \(opts.bind):\(opts.port), UI 127.0.0.1:\(opts.uiPort)")

        let serviceGroup = ServiceGroup(
            services: [httpsApp, uiApp],
            gracefulShutdownSignals: [.sigint, .sigterm],
            logger: httpsApp.logger
        )
        defer { helpers.stopAll() }
        try await serviceGroup.run()
    }
}
