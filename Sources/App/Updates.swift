import AppKit
import CryptoKit

/// Rex Float's own updater. It reads update.json from the latest GitHub release, shows an Update button in the tab
/// bar when that names a newer version, and on click downloads the zip, checks it (SHA-256 and an Ed25519 signature
/// made with the release key, then the unpacked app's bundle id, version and code signature), swaps the app bundle
/// in place and relaunches. The only traffic is these two GitHub requests; no identifiers, no cookies.
@MainActor
final class Updates {
    static let shared = Updates()

    /// Public half of the release signing key (scripts/update-key.sh prints it).
    private static let publicKey = "IaPWQ+cYfK4XE77OuFAevfs84PaUZGPoenjZw+NCfP0="
    private static let feed = URL(string: "https://github.com/wwydmanski/rex-float/releases/latest/download/update.json")!
    private static let interval: TimeInterval = 6 * 3600

    struct Release: Decodable, Equatable {
        let version: String
        let url: String
        let sha256: String
        let signature: String
        let notes: String?
    }

    enum Phase: Equatable {
        case idle
        case available(Release)
        case downloading(Release)
        case installing(Release)
        case failed(Release, String)
    }

    private(set) var phase = Phase.idle { didSet { if phase != oldValue { onChange?() } } }
    var onChange: (() -> Void)?
    private var timer: Timer?
    private var checking = false

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = ["User-Agent": "RexFloat"]
        return URLSession(configuration: config)
    }()

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// What the tab bar's button says, nil to hide it.
    var buttonTitle: String? {
        switch phase {
        case .idle: return nil
        case .available(let r): return "Update to \(r.version)"
        case .downloading: return "Downloading…"
        case .installing: return "Restarting…"
        case .failed: return "Update failed – retry"
        }
    }

    var buttonToolTip: String? {
        switch phase {
        case .available(let r): return r.notes.map { "Rex Float \(r.version)\n\n\($0)" } ?? "Rex Float \(r.version): click to install and restart."
        case .failed(_, let message): return message
        default: return nil
        }
    }

    // MARK: Checking

    static var automaticChecks: Bool { State.load().autoUpdate ?? true }

    /// Checks now and every few hours while automatic checks are on. Debug runs (any flag) never check.
    func start() {
        timer?.invalidate()
        timer = nil
        if CommandLine.arguments.contains("--update-test") {
            // dev: check the feed (REXFLOAT_UPDATE_FEED) and install whatever it offers, as a click would.
            Task { await check(); install() }
            return
        }
        guard CommandLine.arguments.count == 1, Self.automaticChecks else { return }
        Task { _ = await check() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in _ = await Updates.shared.check() }
        }
    }

    /// Fetches update.json. Returns nil when it worked (newer release or not), else an error to show.
    @discardableResult
    func check() async -> String? {
        switch phase {
        case .downloading, .installing: return nil
        default: break
        }
        guard !checking else { return nil }
        checking = true
        defer { checking = false }
        do {
            let (data, response) = try await session.data(from: Self.feedURL)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { return "No update information found." }
            let release = try JSONDecoder().decode(Release.self, from: data)
            if Self.isNewer(release.version, than: currentVersion) {
                if case .available(let shown) = phase, shown == release { return nil }
                phase = .available(release)
                Self.log("update \(release.version) available")
            } else {
                phase = .idle
                Self.log("up to date")
            }
            return nil
        } catch {
            Self.log("check failed: \((error as NSError).domain) \((error as NSError).code)")
            return "Could not check for updates: \(error.localizedDescription)"
        }
    }

    var availableVersion: String? {
        switch phase {
        case .available(let r), .downloading(let r), .installing(let r), .failed(let r, _): return r.version
        case .idle: return nil
        }
    }

    // MARK: Installing

    /// The button: download, verify, swap and relaunch.
    func install() {
        let release: Release
        switch phase {
        case .available(let r), .failed(let r, _): release = r
        default: return
        }
        phase = .downloading(release)
        Task {
            do {
                let app = try await download(release)
                phase = .installing(release)
                try relaunch(replacingWith: app)
            } catch {
                let message = (error as? UpdateError)?.message ?? error.localizedDescription
                Self.log("install failed")
                phase = .failed(release, message)
            }
        }
    }

    struct UpdateError: Error { let message: String }

    /// Downloads and checks the release; returns the unpacked app, next to the installed one (same volume).
    private func download(_ release: Release) async throws -> URL {
        // file: only with a test feed (REXFLOAT_UPDATE_FEED); the checks below apply either way.
        let testFeed = ProcessInfo.processInfo.environment["REXFLOAT_UPDATE_FEED"] != nil
        guard let url = URL(string: release.url), url.scheme == "https" || (testFeed && url.isFileURL) else {
            throw UpdateError(message: "The update's address is not https.")
        }
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError(message: "Rex Float cannot write to \(parent.path). Move it to a folder you can write to, or download the update from GitHub.")
        }
        let (file, response) = try await session.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw UpdateError(message: "The download failed.") }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == release.sha256.lowercased() else { throw UpdateError(message: "The download is damaged (checksum mismatch).") }
        guard let signature = Data(base64Encoded: release.signature),
              let keyData = Data(base64Encoded: Self.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              key.isValidSignature(signature, for: data) else {
            throw UpdateError(message: "The update is not signed with Rex Float's release key, so it was not installed.")
        }

        let stage = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        let zip = stage.appending(path: "update.zip")
        try FileManager.default.moveItem(at: file, to: zip)
        try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, stage.appending(path: "unpacked").path])
        let unpacked = stage.appending(path: "unpacked")
        guard let name = try FileManager.default.contentsOfDirectory(atPath: unpacked.path).first(where: { $0.hasSuffix(".app") }),
              let bundle = Bundle(url: unpacked.appending(path: name)) else { throw UpdateError(message: "The update has no app in it.") }
        guard bundle.bundleIdentifier == Bundle.main.bundleIdentifier else { throw UpdateError(message: "The update is a different app.") }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard version == release.version, Self.isNewer(version, than: currentVersion) else {
            throw UpdateError(message: "The update's version (\(version)) is not newer than \(currentVersion).")
        }
        try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.bundleURL.path])
        _ = try? Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", bundle.bundleURL.path])
        return bundle.bundleURL
    }

    /// Hands over to a small shell script that waits for this process to exit, swaps the bundles (putting the old
    /// one back if the swap fails) and opens the new app; then quits. Paths go in as arguments, not into the script.
    private func relaunch(replacingWith app: URL) throws {
        let target = Bundle.main.bundleURL.path
        let old = app.deletingLastPathComponent().appending(path: "previous.app").path
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        if mv "$2" "$4"; then
            if mv "$3" "$2"; then rm -rf "$4"; else mv "$4" "$2"; fi
        fi
        open "$2"
        [ -d "$2" ] && [ ! -e "$4" ] && rm -rf "$5"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "rexfloat-update", String(ProcessInfo.processInfo.processIdentifier), target, app.path, old,
                             app.deletingLastPathComponent().deletingLastPathComponent().path]
        try process.run()
        Self.log("relaunching")
        NSApp.terminate(nil)
    }

    // MARK: Helpers

    private static var feedURL: URL {
        if let override = ProcessInfo.processInfo.environment["REXFLOAT_UPDATE_FEED"], let url = URL(string: override) { return url }
        return feed
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError(message: "\((tool as NSString).lastPathComponent) rejected the update.")
        }
        return process.terminationStatus
    }

    /// "0.1.10" > "0.1.9": numeric, part by part.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    private static func log(_ message: String) {
        if CommandLine.arguments.contains("--update-test") { print("update-test:", message); fflush(stdout) }
    }
}
