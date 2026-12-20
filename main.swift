import SwiftUI
import AppKit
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
    var errorDescription: String? {
        switch self {
        case .noLogin: return "No Claude Code login found. Run `claude` and sign in."
        case .expired: return "Login expired. Open Claude Code with this account once to refresh it."
        case .http(let c): return "Usage request failed (HTTP \(c))."
        case .bad: return "Unexpected response from the usage endpoint."
        }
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

    static func fetch(service: String = "Claude Code-credentials") async throws -> UsageResponse {
        let tok = try await Task.detached { try token(service: service) }.value
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw UsageError.expired }
        guard code == 200 else { throw UsageError.http(code) }
        guard let r = try? JSONDecoder().decode(UsageResponse.self, from: data) else { throw UsageError.bad }
        return r
    }
}

// MARK: - State

@MainActor
final class UsageModel: ObservableObject {
    @Published var five: UsageWindow?
    @Published var seven: UsageWindow?
    @Published var error: String?
    @Published var updated: Date?
    @Published var now = Date()
    @Published var loading = false

    private var timers: [Timer] = []

    init() {
        Task { await refresh() }
        timers.append(Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.now = Date()
                // Past a reset time? Fetch fresh numbers.
                if let d = self.five?.resetDate, d < self.now, !self.loading { await self.refresh() }
            }
        })
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { await self?.refresh() } }
    }

    func refresh() async {
        loading = true
        defer { loading = false }
        do {
            let r = try await UsageClient.fetch()
            five = r.five_hour
            seven = r.seven_day
            error = nil
            updated = Date()
        } catch {
            self.error = error.localizedDescription
        }
        now = Date()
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

/// Menu bar icon: outer ring = 5-hour, inner ring = 7-day. Redrawn per appearance.
func gaugeIcon(five: Double?, seven: Double?) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let img = NSImage(size: size, flipped: false) { rect in
        let c = NSPoint(x: rect.midX, y: rect.midY)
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

struct PanelView: View {
    @ObservedObject var model: UsageModel
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Claude usage").font(.title3.weight(.semibold))

            WindowRow(title: "5-hour session", window: model.five, now: model.now, withDay: false)
            Divider()
            WindowRow(title: "7-day limit", window: model.seven, now: model.now, withDay: true)

            if let e = model.error {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                if let u = model.updated {
                    Text("Updated \(clock(u, withDay: false))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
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
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderless).font(.caption)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

@main
struct ClaudeUsageBarApp: App {
    @StateObject private var model = UsageModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: gaugeIcon(five: model.five?.percent, seven: model.seven?.percent))
                if let f = model.five {
                    Text("\(Int(f.percent.rounded()))%").monospacedDigit()
                } else if model.error != nil {
                    Text("!")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
