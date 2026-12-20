import SwiftUI
import AppKit
import CryptoKit
import Security
import ServiceManagement

// MARK: - API model

struct UsageWindow: Decodable {
    let utilization: Double?   // percent, 0–100
    let resets_at: String?

    var percent: Double { min(max(utilization ?? 0, 0), 100) }
    var resetDate: Date? {
        guard let s = resets_at else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

struct UsageResponse: Decodable {
    let five_hour: UsageWindow?
    let seven_day: UsageWindow?
}

enum UsageError: LocalizedError {
    case noLogin, expired, http(Int), bad
    case rateLimited(until: Date)   // HTTP 429: Anthropic asks us to wait (Retry-After)
    var errorDescription: String? {
        switch self {
        case .rateLimited(let until):
            let f = DateFormatter(); f.timeStyle = .short
            return "Anthropic is limiting usage checks. Trying again at \(f.string(from: until))."
        case .noLogin: return "No Claude Code login found. Run `claude` and sign in."
        case .expired: return "Login expired. Open Claude Code with this account once to refresh it."
        case .http(let c): return "Usage request failed (HTTP \(c))."
        case .bad: return "Unexpected response from the usage endpoint."
        }
    }
}

// MARK: - Accounts

/// One Claude Code login. Claude Code stores the default login under the Keychain service
/// "Claude Code-credentials", and logins made with CLAUDE_CONFIG_DIR under
/// "Claude Code-credentials-<first 8 hex of sha256(config dir path)>".
struct Account: Identifiable, Hashable {
    let service: String
    let label: String
    let configDir: String?  // nil = Claude Code's default (~/.claude)
    let known: Bool         // we know its config folder
    let managed: Bool       // added from this app (lives in Application Support)
    var identity: String? = nil  // accountUuid + organizationUuid, when Claude Code saved them
    var org: String? = nil
    var id: String { service }
}

enum AccountFinder {
    static let base = "Claude Code-credentials"
    static let hiddenKey = "hiddenServices"

    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// Folders for accounts added from the app.
    static var managedRoot: String {
        let p = home + "/Library/Application Support/ClaudeUsageBar/accounts"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    static var hidden: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: hiddenKey) }
    }

    static func service(forConfigDir dir: String?) -> String {
        guard let dir else { return base }
        return base + "-" + hash8(dir)
    }

    static func find() -> [Account] {
        let fm = FileManager.default
        let svcs = Set(services())

        // Config folders we can see, keyed by the suffix Claude Code would use for them.
        var dirs: [String: (path: String, managed: Bool)] = [:]
        if let names = try? fm.contentsOfDirectory(atPath: home) {
            for n in names where n.hasPrefix(".claude") {
                let p = home + "/" + n
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue, p != home + "/.claude" {
                    dirs[hash8(p)] = (p, false)
                }
            }
        }
        let root = managedRoot
        for n in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let p = root + "/" + n
            let svc = service(forConfigDir: p)
            if svcs.contains(svc) {
                dirs[hash8(p)] = (p, true)
            } else if let made = (try? fm.attributesOfItem(atPath: p))?[.creationDate] as? Date,
                      made < Date().addingTimeInterval(-15 * 60) {
                try? fm.removeItem(atPath: p)   // a sign-in that was never finished
            }
        }

        let hidden = self.hidden
        var accounts: [Account] = []
        for svc in svcs where !hidden.contains(svc) {
            if svc == base {
                let info = accountInfo(configFile: home + "/.claude.json")
                accounts.append(Account(service: svc, label: info.name ?? "Default", configDir: nil,
                                        known: true, managed: false, identity: info.identity, org: info.org))
            } else {
                let suffix = String(svc.dropFirst(base.count + 1))
                if let d = dirs[suffix] {
                    let info = accountInfo(configFile: d.path + "/.claude.json")
                    let name = info.name ?? (d.managed ? "New account" : (d.path as NSString).lastPathComponent)
                    accounts.append(Account(service: svc, label: name, configDir: d.path, known: true,
                                            managed: d.managed, identity: info.identity, org: info.org))
                } else {
                    accounts.append(Account(service: svc, label: "Account \(suffix)", configDir: nil, known: false, managed: false))
                }
            }
        }
        // Default first, then your own logins, then ones added here.
        accounts.sort { a, b in
            if a.service == base { return true }
            if b.service == base { return false }
            if a.managed != b.managed { return !a.managed }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
        // Same email in different organizations: add the org so they can be told apart.
        let byLabel = Dictionary(grouping: accounts, by: \.label)
        return accounts.map { a in
            let orgs = Set(byLabel[a.label, default: []].compactMap(\.org))
            guard orgs.count > 1, let org = a.org else { return a }
            return Account(service: a.service, label: "\(a.label) · \(org)", configDir: a.configDir,
                        known: a.known, managed: a.managed, identity: a.identity, org: a.org)
        }
    }

    /// Keychain service names only; reading attributes doesn't touch the secrets.
    static func services() -> [String] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [base] }
        let names = items.compactMap { $0[kSecAttrService as String] as? String }
            .filter { $0 == base || $0.hasPrefix(base + "-") }
        return Array(Set(names))
    }

    static func hash8(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8).description
    }

    static func accountInfo(configFile: String) -> (name: String?, identity: String?, org: String?) {
        guard let data = FileManager.default.contents(atPath: configFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let acct = obj["oauthAccount"] as? [String: Any] else { return (nil, nil, nil) }
        let name = (acct["emailAddress"] as? String) ?? (acct["displayName"] as? String)
        var identity: String?
        if let user = acct["accountUuid"] as? String {
            identity = user + "/" + ((acct["organizationUuid"] as? String) ?? "")
        }
        return (name, identity, acct["organizationName"] as? String)
    }

    /// "~/.claude-b" style name for where a login lives.
    static func place(_ a: Account) -> String {
        guard let dir = a.configDir else { return "Claude Code (~/.claude)" }
        if a.managed { return "added in this app" }
        return dir.replacingOccurrences(of: home, with: "~")
    }
}

// MARK: - Claude Code CLI

enum ClaudeCLI {
    /// GUI apps don't get your shell's PATH, so look in the usual install spots first.
    static let path: String? = {
        let home = AccountFinder.home
        let candidates = [
            home + "/.local/bin/claude", home + "/.claude/local/claude",
            "/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.npm-global/bin/claude",
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        let out = run("/bin/zsh", ["-lc", "command -v claude"], env: [:], timeout: 10)
        let p = out?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return p.hasPrefix("/") ? p : nil
    }()

    @discardableResult
    static func run(_ exe: String, _ args: [String], env: [String: String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        e.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        env.forEach { e[$0.key] = $0.value }
        p.environment = e
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return String(data: data, encoding: .utf8)
    }

    static func env(_ configDir: String?) -> [String: String] {
        configDir.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:]
    }

    /// Asking Claude Code for its auth status lets it renew an expired access token.
    static func nudge(configDir: String?) {
        guard let path else { return }
        run(path, ["auth", "status", "--json"], env: env(configDir), timeout: 30)
    }

    static func logout(configDir: String) {
        guard let path else { return }
        run(path, ["auth", "logout"], env: env(configDir), timeout: 30)
    }

    /// Opens Terminal running Claude Code's own sign-in for `configDir`.
    static func openLogin(configDir: String?) -> Bool {
        guard let path else { return false }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var script = "#!/bin/zsh\nclear\n"
        if let configDir { script += "export CLAUDE_CONFIG_DIR=\(q(configDir))\n" } else { script += "unset CLAUDE_CONFIG_DIR\n" }
        script += """
        echo "ClaudeUsageBar: sign in with the Claude account you want to add."
        echo "Your browser will open. When it says you're signed in, come back here."
        echo
        \(q(path)) auth login --claudeai
        echo
        echo "All set. You can close this window; the menu bar updates in a few seconds."
        rm -f "$0"

        """
        let file = AccountFinder.managedRoot + "/../signin-\(UUID().uuidString.prefix(8)).command"
        guard FileManager.default.createFile(atPath: file, contents: Data(script.utf8),
                                             attributes: [.posixPermissions: 0o700]) else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: file)], withApplicationAt: terminal, configuration: cfg)
        return true
    }
}

// MARK: - Fetching

enum UsageClient {
    /// Reads the OAuth token via /usr/bin/security, which Claude Code itself uses,
    /// so macOS doesn't prompt again after every rebuild.
    static func token(service: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let tok = oauth["accessToken"] as? String else { throw UsageError.noLogin }
        if let exp = oauth["expiresAt"] as? Double, Date(timeIntervalSince1970: exp / 1000) < Date() {
            throw UsageError.expired
        }
        return tok
    }

    static func fetch(service: String) async throws -> UsageResponse {
        let tok = try await Task.detached { try token(service: service) }.value
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw UsageError.expired }
        if code == 429 {
            // Honour Retry-After: asking again sooner only extends the block.
            let wait = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 300
            throw UsageError.rateLimited(until: Date().addingTimeInterval(max(wait, 60)))
        }
        guard code == 200 else { throw UsageError.http(code) }
        guard let r = try? JSONDecoder().decode(UsageResponse.self, from: data) else { throw UsageError.bad }
        return r
    }

    /// Fetch; if the token has expired, let Claude Code renew it and try once more.
    static func fetch(account: Account) async throws -> UsageResponse {
        do {
            return try await fetch(service: account.service)
        } catch UsageError.expired where account.known {
            await Task.detached { ClaudeCLI.nudge(configDir: account.configDir) }.value
            return try await fetch(service: account.service)
        }
    }
}

// MARK: - State

struct AccountUsage: Identifiable {
    let account: Account
    var five: UsageWindow?
    var seven: UsageWindow?
    var error: String?
    var expired = false
    var retryAt: Date? = nil          // set on a 429
    var note: String? = nil           // soft warning under numbers kept from the last check
    var duplicateOf: Account? = nil   // same Claude account as an earlier entry
    var id: String { account.id }
}

@MainActor
final class UsageModel: ObservableObject {
    @Published var accounts: [AccountUsage] = []
    @Published var updated: Date?
    @Published var now = Date()
    @Published var loading = false
    @Published var waitingForSignIn = false
    @Published var notice: String? {
        didSet {
            noticeTimer?.invalidate()
            guard notice != nil else { return }
            noticeTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.notice = nil }
            }
        }
    }
    private var noticeTimer: Timer?
    @Published var hiddenCount = AccountFinder.hidden.count

    private var timers: [Timer] = []
    private var signInPoll: Timer?
    /// From a 429's Retry-After: no request goes out before it.
    private var blockedUntil: Date?
    private var retryTimer: Timer?
    private var lastResetRefresh: Date?

    init() {
        Task { await refresh() }
        timers.append(Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.now = Date()
                // Past a 5-hour reset? Fetch fresh numbers.
                let passed = self.accounts.contains { ($0.five?.resetDate).map { $0 < self.now } ?? false }
                // At most once per 5 minutes: if the API keeps a stale reset time, this would
                // otherwise fire every 30 seconds and get us rate limited.
                let recent = self.lastResetRefresh.map { self.now.timeIntervalSince($0) < 300 } ?? false
                if passed, !recent, !self.loading {
                    self.lastResetRefresh = self.now
                    await self.refresh()
                }
            }
        })
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { await self?.refresh() } }
    }

    func refresh() async {
        if loading { return }
        if let until = blockedUntil, until > Date() { return }
        loading = true
        defer { loading = false }
        let found = await Task.detached { AccountFinder.find() }.value

        var results = await withTaskGroup(of: (Int, AccountUsage).self) { group in
            for (i, acct) in found.enumerated() {
                group.addTask {
                    do {
                        let r = try await UsageClient.fetch(account: acct)
                        return (i, AccountUsage(account: acct, five: r.five_hour, seven: r.seven_day))
                    } catch {
                        var u = AccountUsage(account: acct, error: error.localizedDescription)
                        if case UsageError.expired = error { u.expired = true }
                        if case let UsageError.rateLimited(until) = error { u.retryAt = until }
                        return (i, u)
                    }
                }
            }
            var out: [(Int, AccountUsage)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }

        // Rate limited: keep the last good numbers, mark them, and retry when Anthropic says.
        var retryAt: Date?
        for i in results.indices {
            guard let until = results[i].retryAt else { continue }
            retryAt = max(retryAt ?? until, until)
            if let old = accounts.first(where: { $0.id == results[i].id }), old.five != nil || old.seven != nil {
                results[i].five = old.five
                results[i].seven = old.seven
                results[i].note = results[i].error
                results[i].error = nil
            }
        }
        blockedUntil = retryAt
        retryTimer?.invalidate()
        if let at = retryAt {
            retryTimer = Timer.scheduledTimer(withTimeInterval: at.timeIntervalSinceNow + 1, repeats: false) { [weak self] _ in
                Task { await self?.refresh() }
            }
        }

        // Leftover logins whose config folder is gone only show up if they still work.
        var kept = results.filter { $0.account.known || $0.error == nil }
        var firstByIdentity: [String: Account] = [:]
        for i in kept.indices {
            guard let id = kept[i].account.identity else { continue }
            if let first = firstByIdentity[id] { kept[i].duplicateOf = first } else { firstByIdentity[id] = kept[i].account }
        }
        accounts = kept
        hiddenCount = AccountFinder.hidden.count
        updated = Date()
        now = Date()
    }

    /// Starts Claude Code's sign-in into a fresh folder, then watches for the new login.
    func addAccount() {
        let dir = AccountFinder.managedRoot + "/" + UUID().uuidString.prefix(8).lowercased()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        signIn(configDir: dir)
    }

    func signIn(configDir: String?) {
        guard ClaudeCLI.openLogin(configDir: configDir) else {
            notice = "Couldn't find Claude Code. Install it first: claude.ai/download"
            return
        }
        notice = nil
        let svc = AccountFinder.service(forConfigDir: configDir)
        var hidden = AccountFinder.hidden
        hidden.remove(svc)
        AccountFinder.hidden = hidden
        waitingForSignIn = true
        let started = Date()
        signInPoll?.invalidate()
        signInPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { return t.invalidate() }
                let done = AccountFinder.services().contains(svc)
                    && self.accounts.first(where: { $0.account.service == svc })?.expired != true
                if done { await self.refresh() }
                let ok = self.accounts.contains { $0.account.service == svc && $0.error == nil }
                if ok || Date().timeIntervalSince(started) > 600 {
                    t.invalidate()
                    self.waitingForSignIn = false
                    if let u = self.accounts.first(where: { $0.account.service == svc }), let dup = u.duplicateOf {
                        self.notice = "You already have \(dup.label) here (\(AccountFinder.place(dup))). "
                            + "The copy you just added is marked Duplicate; you can remove it."
                    }
                }
            }
        }
    }

    func remove(_ a: Account) {
        notice = nil
        guard a.managed, let dir = a.configDir else { return hide(a) }
        Task {
            await Task.detached {
                ClaudeCLI.logout(configDir: dir)
                try? FileManager.default.removeItem(atPath: dir)
            }.value
            await refresh()
        }
    }

    func hide(_ a: Account) {
        notice = nil
        AccountFinder.hidden.insert(a.service)
        accounts.removeAll { $0.id == a.id }
        hiddenCount = AccountFinder.hidden.count
    }

    func showHidden() {
        AccountFinder.hidden = []
        hiddenCount = 0
        Task { await refresh() }
    }
}

// MARK: - Helpers

func levelColor(_ pct: Double) -> NSColor {
    pct >= 90 ? .systemRed : pct >= 70 ? .systemOrange : .systemGreen
}

func countdown(to date: Date?, from now: Date) -> String {
    guard let date else { return "—" }
    let s = Int(date.timeIntervalSince(now))
    if s <= 0 { return "now" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(max(m, 1))m"
}

func clock(_ date: Date?, withDay: Bool) -> String {
    guard let date else { return "" }
    let f = DateFormatter()
    f.dateFormat = withDay ? "EEE h:mm a" : "h:mm a"
    return f.string(from: date)
}

/// Draws a double ring (outer = 5-hour, inner = 7-day) centered at `c`.
func drawRings(center c: NSPoint, five: Double?, seven: Double?) {
    func ring(radius: CGFloat, width: CGFloat, pct: Double?) {
        let track = NSBezierPath()
        track.appendArc(withCenter: c, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = width
        NSColor.labelColor.withAlphaComponent(0.22).setStroke()
        track.stroke()
        guard let pct, pct > 0 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: c, radius: radius, startAngle: 90,
                      endAngle: 90 - CGFloat(pct / 100) * 360, clockwise: true)
        arc.lineWidth = width
        arc.lineCapStyle = .round
        levelColor(pct).setStroke()
        arc.stroke()
    }
    ring(radius: 7.5, width: 2.4, pct: five)
    ring(radius: 3.6, width: 2.0, pct: seven)
}

/// The whole menu bar item as one image: a gauge and a percentage per account.
/// (MenuBarExtra labels drop extra images, so it's drawn by hand.) Redrawn per appearance.
func menuBarImage(_ accounts: [AccountUsage]) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    let items: [(Double?, Double?, String)] = accounts.isEmpty
        ? [(nil, nil, "")]
        : accounts.map { a in
            let text = a.error != nil ? "!" : a.five.map { "\(Int($0.percent.rounded()))%" } ?? "–"
            return (a.five?.percent, a.seven?.percent, text)
        }

    let ringW: CGFloat = 18, gap: CGFloat = 3, between: CGFloat = 9, height: CGFloat = 18
    let attrs: [NSAttributedString.Key: Any] = [.font: font]
    let widths = items.map { ringW + ($0.2.isEmpty ? 0 : gap + ($0.2 as NSString).size(withAttributes: attrs).width) }
    let total = widths.reduce(0, +) + between * CGFloat(max(items.count - 1, 0))

    let img = NSImage(size: NSSize(width: ceil(total), height: height), flipped: false) { rect in
        var x: CGFloat = 0
        let textAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        for (i, item) in items.enumerated() {
            drawRings(center: NSPoint(x: x + ringW / 2, y: rect.midY), five: item.0, seven: item.1)
            if !item.2.isEmpty {
                let s = item.2 as NSString
                let sz = s.size(withAttributes: textAttrs)
                s.draw(at: NSPoint(x: x + ringW + gap, y: rect.midY - sz.height / 2), withAttributes: textAttrs)
            }
            x += widths[i] + between
        }
        return true
    }
    img.isTemplate = false
    return img
}

// MARK: - Views

struct WindowRow: View {
    let title: String
    let window: UsageWindow?
    let now: Date
    let withDay: Bool

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Gauge(value: (window?.percent ?? 0), in: 0...100) { EmptyView() }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(Color(levelColor(window?.percent ?? 0)))
                    .scaleEffect(0.95)
                Text(window == nil ? "–" : "\(Int(window!.percent.rounded()))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let w = window, w.resetDate != nil {
                    Text("Resets in \(countdown(to: w.resetDate, from: now))")
                        .font(.subheadline).monospacedDigit()
                    Text(clock(w.resetDate, withDay: withDay))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(window == nil ? "No data" : "Not started")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct AccountSection: View {
    @ObservedObject var model: UsageModel
    let usage: AccountUsage
    let showHeader: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showHeader {
                HStack(spacing: 6) {
                    Text(usage.account.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if usage.duplicateOf != nil {
                        Text("Duplicate")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Menu {
                        Button("Sign in again…") { model.signIn(configDir: usage.account.configDir) }
                            .disabled(!usage.account.known)
                        if usage.account.managed {
                            Button("Remove account", role: .destructive) { model.remove(usage.account) }
                        } else {
                            Button("Hide from menu bar") { model.hide(usage.account) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            if let dup = usage.duplicateOf {
                Text("Same Claude account as \(AccountFinder.place(dup)), so it's left out of the menu bar.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(usage.account.managed ? "Remove duplicate" : "Hide duplicate") { model.remove(usage.account) }
                    .controlSize(.small)
            } else if let e = usage.error {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                if usage.expired && usage.account.known {
                    Button("Sign in again…") { model.signIn(configDir: usage.account.configDir) }
                        .controlSize(.small)
                }
            } else {
                WindowRow(title: "5-hour session", window: usage.five, now: model.now, withDay: false)
                WindowRow(title: "7-day limit", window: usage.seven, now: model.now, withDay: true)
                if let n = usage.note {
                    Text(n).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Deep night gradient with a warm glow up top and a violet one down low.
struct PanelBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.11, green: 0.08, blue: 0.17),
                                    Color(red: 0.03, green: 0.03, blue: 0.07)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 0.93, green: 0.48, blue: 0.33).opacity(0.30), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 230)
            RadialGradient(colors: [Color(red: 0.45, green: 0.30, blue: 0.85).opacity(0.22), .clear],
                           center: .bottomLeading, startRadius: 0, endRadius: 260)
        }
        .ignoresSafeArea()
    }
}

struct PanelView: View {
    @ObservedObject var model: UsageModel
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Claude usage")
                .font(.title3.weight(.semibold))
                .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.98, green: 0.72, blue: 0.58)],
                                                startPoint: .leading, endPoint: .trailing))

            if model.accounts.isEmpty {
                Text(model.loading ? "Loading…" : "No Claude accounts yet. Add one below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(model.accounts.enumerated()), id: \.element.id) { i, usage in
                if i > 0 { Divider() }
                AccountSection(model: model, usage: usage, showHeader: true)
            }

            if let n = model.notice {
                HStack(alignment: .top, spacing: 6) {
                    Text(n).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { model.notice = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Dismiss")
                }
            }

            Divider()
            HStack {
                Button {
                    model.addAccount()
                } label: {
                    Label(model.waitingForSignIn ? "Waiting for sign-in…" : "Add account", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(model.waitingForSignIn)
                Spacer()
                if let u = model.updated {
                    Text(clock(u, withDay: false)).font(.caption).foregroundStyle(.secondary)
                        .help("Last updated")
                }
                Button {
                    Task { await model.refresh() }
                } label: {
                    if model.loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
            HStack {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox).font(.caption)
                    .onChange(of: launchAtLogin) { _, on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
                Spacer()
                if model.hiddenCount > 0 {
                    Button("Show \(model.hiddenCount) hidden") { model.showHidden() }
                        .buttonStyle(.borderless).font(.caption)
                }
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderless).font(.caption)
            }
        }
        .padding(16)
        .frame(width: 300)
        .background { PanelBackground() }
        .environment(\.colorScheme, .dark)
    }
}

@main
struct ClaudeUsageBarApp: App {
    @StateObject private var model = UsageModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            Image(nsImage: menuBarImage(model.accounts.filter { $0.duplicateOf == nil }))
        }
        .menuBarExtraStyle(.window)
    }
}
