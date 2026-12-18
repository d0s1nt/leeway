// Leeway — a macOS menu bar app showing rate-limit usage for the LLM
// accounts signed in on this Mac (Claude Code, Codex, Gemini CLI, Grok).
// Build: ./build.sh   (single file, no Xcode project needed)

import AppKit
import Network
import UserNotifications

// MARK: - Model

struct UsageWindow {
    /// What a window measures. Only allowances drive a tool's headline figure.
    enum Kind: String {
        case allowance   // the weekly or included allowance
        case short       // a rolling window such as 5 hours: doesn't drive the headline, but blocks the tool while full
        case spend       // pay-as-you-go or on-demand money against a cap
    }
    /// An amount spent against a cap, in whole currency units (dollars, pounds). Most vendors bill in USD; Claude's
    /// extra usage is in the account's own currency.
    struct Money {
        let used: Double; let cap: Double; var currency: String = "USD"
        var symbol: String { ["USD": "$", "GBP": "£", "EUR": "€", "AUD": "A$", "CAD": "C$", "JPY": "¥", "INR": "₹"][currency.uppercased()] ?? currency.uppercased() + " " }
    }

    let label: String
    var usedPercent: Double      // 0...100
    var resetsAt: Date?
    var kind: Kind = .allowance
    var windowSeconds: TimeInterval? = nil   // the window's length, when known; drives the pace marker
    var money: Money? = nil
    var assumedReset = false     // an old reading whose reset time has passed: shown as reset, not as its old figure
    /// A limit on one model only (Claude's "Weekly Opus", each Gemini model's quota). When it fills, other models
    /// still work, so it neither drives the headline nor blocks the tool while a tool-wide allowance exists.
    var scoped = false
    /// Limits that apply to one group of models (Antigravity's Gemini models, or its Claude and GPT ones): the tool
    /// can take work while any group has nothing full.
    var group: String? = nil

    var headline: Bool { kind == .allowance }
    var isFull: Bool { usedPercent >= 99.5 }

    /// How much of the window's time has gone, 0...1, when its length and end are known.
    func elapsed(at now: Date = Date()) -> Double? {
        guard let len = windowSeconds, len > 0, let r = resetsAt, !assumedReset else { return nil }
        return min(1, max(0, 1 - r.timeIntervalSince(now) / len))
    }
    /// When the allowance runs out at the current rate, if that's before it resets. Needs 10% of the window gone,
    /// or the guess is noise.
    func projectedRunOut(at now: Date = Date()) -> Date? {
        guard kind != .spend, let e = elapsed(at: now), e >= 0.1, usedPercent > 0, usedPercent < 99.5,
              let len = windowSeconds, let r = resetsAt else { return nil }
        let start = r.addingTimeInterval(-len)
        let rate = usedPercent / now.timeIntervalSince(start)          // percent per second
        let out = now.addingTimeInterval((100 - usedPercent) / rate)
        return out < r ? out : nil
    }
    /// A run-out worth a line in the menu: a quarter of the window gone (earlier, a busy first day reads as a trend)
    /// and well before the reset (at least 3 hours, and a tenth of the window), so a tool that only just reaches its
    /// limit as the window ends doesn't get a warning.
    func runOutWarning(at now: Date = Date()) -> Date? {
        guard (elapsed(at: now) ?? 0) >= 0.25, let out = projectedRunOut(at: now), let r = resetsAt, let len = windowSeconds,
              r.timeIntervalSince(out) >= max(3 * 3600, len / 10) else { return nil }
        return out
    }
}

/// Whether a tool can take work right now, which isn't the same as its weekly figure: a full 5-hour window
/// blocks it, and an exhausted allowance with on-demand money left means every request now costs.
enum Availability: Equatable {
    case available
    case paidOnly
    case blocked(until: Date?)
}

struct ProviderStatus {
    let name: String
    let short: String            // menu-bar abbreviation
    var plan: String? = nil
    var windows: [UsageWindow] = []
    var error: String? = nil
    var account: String? = nil        // e.g. the signed-in email; shown in the menu, never in JSON or MCP output
    var missing: String? = nil        // the tool isn't installed or signed in on this Mac: left out of the menu, listed in Setup Check
    var link: URL? = nil
    var note: String? = nil
    var fetchedAt: Date = Date()
    var staleSince: Date? = nil       // set when we're showing an older result because the latest refresh failed
    var needsSetup = false            // signed in, but figures need a step only the user can take (Gemini on Workspace)
    /// The vendor answered but sent no figures this time (Muse between windows, Grok Bot mid-update). Not an
    /// error, but the last figures are kept, marked as old, rather than replaced by nothing.
    var keepsLast = false
    /// Another tool that draws on this same allowance (Grok Bot shares Grok's since Grok's tools were unified), so
    /// summaries count it once. Set on the second of the pair only.
    var sharedWith: String? = nil
    /// On-demand use is switched on with no cap: once the allowance is used up, work goes on at a cost.
    var onDemandUncapped = false
    /// Usage bought ahead that work can go on with once the allowance is used up: Codex credits, a Grok prepaid
    /// balance. Shown as said ("120 credits", "$5 prepaid").
    var paidBalance: String? = nil
    /// The models that share each group's limits, by group name, as the vendor lists them (Antigravity's
    /// "Gemini Models": Gemini 4 Neon, Gemini 4 Carbon, …). Shown under the group's bars.
    var groupModels: [String: [String]] = [:]

    /// Headline figure for the menu bar: the most-used window.
    var displayPlan: String? { [plan, account].compactMap { $0 }.joined(separator: " · ").nilIfEmpty }
    var headline: Double? { headlineWindows.map(\.usedPercent).max() }
    /// The allowances that speak for the whole tool: the tool-wide ones, or the per-model ones when that's all
    /// the vendor reports (Gemini).
    var headlineWindows: [UsageWindow] {
        let all = windows.filter(\.headline), wide = all.filter { !$0.scoped }
        return wide.isEmpty ? all : wide
    }

    var availability: Availability {
        // The latest of some reset dates, or nil (unknown) if any of them is unknown.
        func latest(_ ds: [Date?]) -> Date? { ds.contains(where: { $0 == nil }) ? nil : ds.compactMap { $0 }.max() }
        // Grouped limits: usable while some group has no full limit; otherwise back when the first group is.
        let grouped = Dictionary(grouping: windows.filter { $0.group != nil && $0.kind != .spend }, by: { $0.group! })
        if !grouped.isEmpty {
            var backs: [Date?] = []
            for ws in grouped.values {
                let full = ws.filter(\.isFull)
                if full.isEmpty { return .available }
                backs.append(latest(full.map(\.resetsAt)))
            }
            return .blocked(until: backs.contains(where: { $0 == nil }) ? nil : backs.compactMap { $0 }.min())
        }
        // A full short window blocks whatever the allowance says, even when on-demand money is left.
        let fullShort = windows.filter { $0.kind == .short && $0.isFull }
        let shortBack: Date?? = fullShort.isEmpty ? .none : .some(latest(fullShort.map(\.resetsAt)))
        // A full per-model limit only blocks when there's no tool-wide allowance and every model is full.
        let allowances = headlineWindows
        let fullAllowances = allowances.contains(where: \.scoped) ? (allowances.allSatisfy(\.isFull) ? allowances : []) : allowances.filter(\.isFull)
        if !fullAllowances.isEmpty {
            if onDemandUncapped || paidBalance != nil || windows.contains(where: { $0.kind == .spend && !$0.isFull }) {
                // Paying once the short window resets; blocked until then.
                if let s = shortBack { return .blocked(until: s) }
                return .paidOnly
            }
            // Every full tool-wide allowance has to reset before the tool is back; with only per-model limits, the
            // first model to reset brings it back. A full short window has to reset too.
            let dates = fullAllowances.map(\.resetsAt)
            let back = fullAllowances.contains(where: \.scoped) ? dates.compactMap { $0 }.min() : latest(dates)
            if let s = shortBack { return .blocked(until: back == nil || s == nil ? nil : max(back!, s!)) }
            return .blocked(until: back)
        }
        if let s = shortBack { return .blocked(until: s) }
        return .available
    }

    /// Figures that can't be relied on to pick a tool: a failed refresh, a reading over six hours old, or a reset
    /// that was assumed (its time passed) rather than seen.
    func uncertain(at now: Date = Date()) -> Bool {
        staleSince != nil || now.timeIntervalSince(fetchedAt) > 6 * 3600
            || (!headlineWindows.isEmpty && headlineWindows.allSatisfy(\.assumedReset))
    }

    /// What to show after a refresh: the fresh result, or, when it brought no figures (a failure, or a vendor
    /// with nothing to report), the last figures marked as old. Shared by the app and by agents' own fetches.
    static func merged(_ fresh: ProviderStatus, over previous: ProviderStatus?) -> ProviderStatus {
        guard fresh.error != nil || (fresh.keepsLast && fresh.windows.isEmpty),
              let old = previous, !old.windows.isEmpty else { return fresh }
        var kept = old.rolledOver()
        let since = old.staleSince ?? old.fetchedAt
        kept.staleSince = since
        if let err = fresh.error, AppDelegate.needsUser(err) {
            // Something only the user can fix (an expired sign-in): keep the figures, but keep the error and the
            // menu bar's "!" too, so it doesn't hide behind old numbers.
            kept.error = err
            kept.note = "Showing figures from \(agoText(since))"
        } else if let err = fresh.error {
            kept.error = nil
            kept.note = "Refresh failed (\(err.prefix(60))) — showing figures from \(agoText(since))"
        } else {
            kept.error = nil
            kept.note = "No new figures this time; showing the last ones, from \(agoText(since))"
        }
        return kept
    }
    /// Not blocked. A paid-only tool still takes work, at a cost.
    var usableNow: Bool { if case .blocked = availability { return false }; return true }
    var blockedUntil: Date? { if case .blocked(let d) = availability { return d }; return nil }

    /// An old reading (a restart, a failed refresh, a cached file) whose windows have since reset is shown as
    /// reset, not at its pre-reset figure. Five minutes' grace so clock skew on a fresh reading changes nothing.
    func rolledOver(at now: Date = Date()) -> ProviderStatus {
        var s = self
        s.windows = windows.map { w in
            guard let r = w.resetsAt, r < now.addingTimeInterval(-300) else { return w }
            var x = w; x.usedPercent = 0; x.resetsAt = nil; x.assumedReset = true; x.money = w.money.map { .init(used: 0, cap: $0.cap, currency: $0.currency) }
            return x
        }
        return s
    }

    /// Tools that draw on one allowance: Grok and Grok Bot have shared one since Grok's tools were unified. When
    /// both report the same reset, the newer reading is shown on both rows and Grok Bot is marked as sharing
    /// Grok's, so the average and fullest figures count it once. A tool with an error is never the source.
    static func linkShared(_ statuses: [ProviderStatus]) -> [ProviderStatus] {
        guard let gi = statuses.firstIndex(where: { $0.name == "Grok" }), let bi = statuses.firstIndex(where: { $0.name == "Grok Bot" }) else { return statuses }
        var out = statuses
        var g = out[gi], b = out[bi]
        guard g.missing == nil, b.missing == nil, g.error == nil || b.error == nil,
              let gw = g.windows.firstIndex(where: { $0.headline && !$0.assumedReset && $0.resetsAt != nil }),
              let bw = b.windows.firstIndex(where: { $0.headline && !$0.assumedReset && $0.resetsAt != nil }),
              abs(g.windows[gw].resetsAt!.timeIntervalSince(b.windows[bw].resetsAt!)) <= 120 else { return statuses }
        let sharedNote = "Same allowance as Grok"
        // Which reading is newer: Grok's comes from the CLI on every refresh, Grok Bot's from the app's own last check.
        let grokNewer = b.error != nil || (g.error == nil && g.fetchedAt >= b.fetchedAt)
        if grokNewer {
            b.windows[bw].usedPercent = g.windows[gw].usedPercent
            b.windows[bw].resetsAt = g.windows[gw].resetsAt
            b.fetchedAt = g.fetchedAt; b.staleSince = g.staleSince; b.error = nil
            b.note = sharedNote + "; figures from the Grok CLI"
            b.link = URL(string: "https://cursor.com/dashboard")
        } else {
            g.windows[gw].usedPercent = b.windows[bw].usedPercent
            g.windows[gw].resetsAt = b.windows[bw].resetsAt
            g.fetchedAt = b.fetchedAt; g.staleSince = b.staleSince
            if g.error == nil { g.note = "Same allowance as Grok Bot; figures from Grok Bot's latest reading" }
            b.note = sharedNote
        }
        b.sharedWith = "Grok"
        // Either one knowing on-demand use is uncapped holds for both.
        if g.onDemandUncapped || b.onDemandUncapped { g.onDemandUncapped = true; b.onDemandUncapped = true }
        if let bal = g.paidBalance ?? b.paidBalance {
            g.paidBalance = bal; b.paidBalance = bal
            // The shared section shows Grok's note, so a balance only Grok Bot reports is said there too.
            if g.error == nil, !(g.note ?? "").contains("Prepaid") { g.note = [g.note, "\(bal) balance"].compactMap { $0 }.joined(separator: " · ") }
        }
        out[gi] = g; out[bi] = b
        return out
    }
}

/// Whether the app may renew another tool's expired sign-in. Off by default: renewing means using that tool's
/// own OAuth client and writing the new tokens back into its store, and where refresh tokens are single-use
/// (Claude Code, Codex) a race with the tool itself can sign the user out of it. With this off the app is
/// strictly read-only and asks the user to open the tool, which renews its own sign-in.
/// Never in an agent's process: it would race the app (or another agent) for the same single-use refresh token.
var allowTokenRefresh: Bool { !agentRun && UserDefaults.standard.bool(forKey: "refreshTokens") }
/// "Show Remaining": display what's left instead of what's used, the way the vendors' own screens count down.
/// Only the wording, numbers and bar direction change; colours still warn as the allowance runs out.
var showRemaining: Bool { UserDefaults.standard.bool(forKey: "showRemaining") }
func shownPercent(_ used: Double) -> Double { showRemaining ? max(0, 100 - used) : used }
var percentWord: String { showRemaining ? "left" : "used" }
let refreshHint = "or turn on \u{201C}Renew Expired Sign-ins\u{201D} under Settings"

/// Finds a command-line tool wherever it was installed. A menu bar app started by launchd gets a bare PATH,
/// so this also asks the user's login shell for theirs and checks the usual per-user install locations.
enum Tools {
    static let searchPath: [String] = {
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        // Ask the user's own login shell, since that's where installers add their PATH entries. Bounded, and the
        // value is fenced by markers so anything a profile prints doesn't get mistaken for it.
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
        let script = shell.hasSuffix("fish") ? "printf '@@P@@%s@@P@@' (string join : $PATH)" : "printf '@@P@@%s@@P@@' \"$PATH\""
        let (_, out) = run(shell, ["-l", "-c", script], timeout: 5)
        if let a = out.range(of: "@@P@@"), let b = out.range(of: "@@P@@", range: a.upperBound..<out.endIndex) {
            dirs += out[a.upperBound..<b.lowerBound].split(separator: ":").map(String.init)
        }
        dirs += [".local/bin", "bin", ".npm-global/bin", ".bun/bin", ".volta/bin", ".cargo/bin", ".deno/bin"].map(home)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
        // Node version managers put global installs under a per-version folder; newest first.
        for root in [home(".nvm/versions/node"), home(".local/share/fnm/node-versions"), home(".asdf/installs/nodejs")] {
            let versions = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            dirs += versions.flatMap { ["\(root)/\($0)/bin", "\(root)/\($0)/installation/bin"] }
        }
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }()
    static func find(_ name: String, extra: [String] = []) -> String? {
        (extra + searchPath).map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

protocol Provider {
    var name: String { get }
    var short: String { get }
    func fetch() -> ProviderStatus
}

// MARK: - Helpers

enum HTTPError: Error, CustomStringConvertible {
    case status(Int, String)
    case transport(String)
    case badJSON
    var description: String {
        switch self {
        case .status(let c, let body): return "HTTP \(c): \(redacted(String(body.prefix(400))).prefix(140))"
        case .transport(let m): return m
        case .badJSON: return "unexpected response"
        }
    }
}

/// Vendor error bodies can echo an email or a token back; neither belongs in the menu or in what agents read.
func redacted(_ s: String) -> String {
    var t = s
    for pattern in [#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, #"[A-Za-z0-9_\-]{24,}(\.[A-Za-z0-9_\-]{8,}){0,2}"#] {
        t = t.replacingOccurrences(of: pattern, with: "…", options: .regularExpression)
    }
    return t.replacingOccurrences(of: "\n", with: " ")
}

func http(_ urlString: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) throws -> (Int, Data) {
    guard let url = URL(string: urlString) else { throw HTTPError.transport("bad URL") }
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.httpMethod = method
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
    req.httpBody = body
    let sem = DispatchSemaphore(value: 0)
    var out: (Int, Data)?
    var err: Error?
    URLSession.shared.dataTask(with: req) { data, resp, e in
        if let e = e { err = e } else { out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()) }
        sem.signal()
    }.resume()
    sem.wait()
    if let err = err { throw HTTPError.transport(err.localizedDescription) }
    return out!
}

func httpFull(_ urlString: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) throws -> (Int, Data, [String: String]) {
    guard let url = URL(string: urlString) else { throw HTTPError.transport("bad URL") }
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.httpMethod = method
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
    req.httpBody = body
    let sem = DispatchSemaphore(value: 0)
    var out: (Int, Data, [String: String])?
    var err: Error?
    URLSession.shared.dataTask(with: req) { data, resp, e in
        if let e = e { err = e } else {
            let h = (resp as? HTTPURLResponse)?.allHeaderFields ?? [:]
            var hs: [String: String] = [:]
            for (k, v) in h { hs["\(k)".lowercased()] = "\(v)" }
            out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data(), hs)
        }
        sem.signal()
    }.resume()
    sem.wait()
    if let err = err { throw HTTPError.transport(err.localizedDescription) }
    return out!
}

func json(_ data: Data) throws -> [String: Any] {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HTTPError.badJSON }
    if ProcessInfo.processInfo.environment["LEEWAY_DEBUG"] != nil { debugShape(o) }
    return o
}

let debugShowKeys: Set<String> = ["used_percent", "limit_window_seconds", "reset_at", "reset_after_seconds", "allowed", "limit_reached", "balance", "has_credits", "unlimited", "available_count", "error", "subscriptionType", "rateLimitTier", "plan_type", "subscription_tier", "subscription_tier_display", "tier", "requestKind", "modelName", "windowSizeSeconds", "remainingQueries", "totalQueries", "remainingTokens", "totalTokens", "waitTimeSeconds", "cost", "limit", "remaining", "resetAt", "resetsAt", "window", "auth_mode", "plan", "kind", "group", "severity", "is_active", "percent", "key", "limit_index",
    "allowance_percent_of_weekly", "used_percent_of_weekly", "tierId", "tierName", "reasonCode",
    "isDefault", "utilization", "resets_at", "as_of", "window_started_at", "scope"]
/// Prints key names and value types only (plus values for a whitelist of descriptive keys) — never values — so responses can be inspected safely.
/// Identifiers (account and user ids, names, emails, project ids) and free text (error descriptions, messages) are
/// never on the whitelist, and what is printed is masked anyway. Goes to standard error, so
/// `LEEWAY_DEBUG=1 Leeway --json` still prints valid JSON.
func debugShape(_ o: [String: Any], indent: String = "  ") {
    func print(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
    for k in o.keys.sorted() {
        let v = o[k]
        if let d = v as? [String: Any] { print("\(indent)\(k): {"); debugShape(d, indent: indent + "  "); print("\(indent)}") }
        else if let a = v as? [Any] { print("\(indent)\(k): [\(a.count)]"); for (i, e) in a.enumerated() { if let d = e as? [String: Any] { print("\(indent)  -[\(i)]"); debugShape(d, indent: indent + "    ") } } }
        else if v is NSNull { print("\(indent)\(k): null") }
        else if debugShowKeys.contains(k) { print("\(indent)\(k) = \(redacted(String(describing: v!).prefix(80).description))") }
        else { print("\(indent)\(k): \(type(of: v!))") }
    }
}

func jsonData(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }

func iso(_ s: String?) -> Date? {
    guard let s = s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

@discardableResult
/// Runs a program and returns (exit status, combined output). A program still running after `timeout` seconds is
/// terminated, then killed, and reported as exit status -2, so a hung tool can never wedge a refresh.
func run(_ cmd: String, _ args: [String], timeout: TimeInterval = 30, input: Data? = nil, cwd: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: cmd)
    p.arguments = args
    if let c = cwd { p.currentDirectoryURL = URL(fileURLWithPath: c) }
    let inPipe = input.map { _ in Pipe() }
    p.standardInput = inPipe ?? FileHandle.nullDevice
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    if let inPipe = inPipe, let input = input {
        // Written off the calling thread so a program that doesn't read its input can't block us past the timeout.
        DispatchQueue.global(qos: .utility).async {
            try? inPipe.fileHandleForWriting.write(contentsOf: input)
            try? inPipe.fileHandleForWriting.close()
        }
    }
    var data = Data()
    let lock = NSLock()
    let reader = DispatchGroup()
    reader.enter()
    DispatchQueue.global(qos: .utility).async {
        let d = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        lock.lock(); data = d; lock.unlock()
        reader.leave()
    }
    var timedOut = false
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        p.terminate()
        if exited.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL); _ = exited.wait(timeout: .now() + 2) }
    }
    // Something the program started may still hold the pipe open; don't wait on it forever.
    if reader.wait(timeout: .now() + 2) == .timedOut { try? pipe.fileHandleForReading.close() }
    lock.lock(); let out = String(decoding: data, as: UTF8.self); lock.unlock()
    return (timedOut ? -2 : p.terminationStatus, out)
}

func home(_ rel: String) -> String { NSHomeDirectory() + "/" + rel }
/// Set in Info.plist by build.sh (BUNDLE_ID); also the launchd label, defaults domain and snapshot folder.
/// Defined up here on purpose: this file runs top to bottom, and a global used before its line has run crashes.
let bundleID = Bundle.main.bundleIdentifier ?? "leeway"

// Every other top-level constant that a command-line handler can reach lives here too. Top-level code in this file
// runs in order, so a handler that touches a constant declared further down reads it uninitialised and crashes.
let productName = "Leeway"
let mcpServerName = "leeway"
let projectRepo = "d0s1nt/leeway"
let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
/// Display order in the menu bar and the dropdown.
let allProviders: [Provider] = [ClaudeProvider(), CodexProvider(), GeminiProvider(), AntigravityProvider(), GrokProvider(), GrokBotProvider(), MuseProvider()]

/// Set for a refresh the user asked for, so checks that are otherwise spaced out (Antigravity's) run now.
var forceSlowChecks = false

/// Which tools Leeway checks, from Settings › Tools. An unticked tool isn't touched at all: its sign-in isn't read,
/// nothing is asked of its service, it isn't shown, and agents are told it's turned off. All are on at first.
enum ToolChoice {
    static let key = "toolsOff"
    /// Provider ids (as agents see them) that are turned off.
    static var off: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func isOn(_ name: String) -> Bool { !off.contains(UsageExport.id(name)) }
    static func set(_ name: String, on: Bool) {
        var o = off
        if on { o.remove(UsageExport.id(name)) } else { o.insert(UsageExport.id(name)) }
        UserDefaults.standard.set(o.sorted(), forKey: key)
    }
    static var onProviders: [Provider] { allProviders.filter { isOn($0.name) } }
}
let menuWidth: CGFloat = 380
/// Window lengths, typed: older Swift compilers won't infer TimeInterval from integer literals in ternaries.
let fiveHours: TimeInterval = 5 * 3600, oneDay: TimeInterval = 86400, oneWeek: TimeInterval = 7 * 86400
let rowInset: CGFloat = 14
/// Run by an agent (`--mcp`) or a script (`--json`): unattended, and possibly alongside the menu bar app.
let agentRun = CommandLine.arguments.contains("--mcp") || CommandLine.arguments.contains("--json")
/// How long to wait for the keychain, which may be showing macOS's prompt. Agents never wait long for a prompt nobody
/// is there to answer; the app waits up to five minutes on its first and manual refreshes, and 20 seconds on the
/// timer, so one unanswered prompt can't hold every row for minutes at a time.
var keychainTimeout: TimeInterval = agentRun ? 15 : 300

/// Writes a file that holds credentials or account details atomically, readable by this user only: the owner's
/// own bits of the old file's mode are kept (0600 for a new file), and anything that let others read it is dropped.
func writeKeepingPermissions(_ data: Data, to path: String) throws {
    let perms = (((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600) & 0o600
    // The new copy is created with the final permissions before any data goes in, then renamed over the old file,
    // so there's never a moment (or a crash) where the credentials sit in a file others can read.
    let tmp = path + ".leeway-\(getpid()).tmp"
    unlink(tmp)
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, mode_t(perms))
    guard fd >= 0 else { throw HTTPError.transport("couldn't write \((path as NSString).lastPathComponent)") }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        try h.write(contentsOf: data); try h.synchronize(); try h.close()
        chmod(tmp, mode_t(perms))   // in case a umask took bits away
        guard rename(tmp, path) == 0 else { throw HTTPError.transport("couldn't replace \((path as NSString).lastPathComponent)") }
    } catch { unlink(tmp); throw error }
}

/// Standard output for `--mcp` and `--json`. The throwing API, because the legacy write raises an Objective-C
/// exception Swift can't catch if the reading side has gone away.
func writeStdout(_ data: Data) {
    do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(0) }
}

/// application/x-www-form-urlencoded, with every reserved character escaped.
func formBody(_ fields: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
    return Data(fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $1)" }.joined(separator: "&").utf8)
}
extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// One argument for `security -i`, which reads commands from standard input: double-quoted, with backslashes and
/// quotes escaped. A command is one line; serialised JSON never contains a raw newline.
func securityQuoted(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func jwtExpiry(_ token: String) -> Date? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let d = Data(base64Encoded: b64), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let exp = o["exp"] as? Double else { return nil }
    return Date(timeIntervalSince1970: exp)
}

func windowLabel(seconds: Int) -> String {
    switch seconds {
    case 604800: return "Weekly"
    case 18000: return "5-hour"
    case 3600: return "Hourly"
    case 86400: return "Daily"
    default:
        if seconds % 86400 == 0 { return "\(seconds / 86400)-day" }
        if seconds % 3600 == 0 { return "\(seconds / 3600)-hour" }
        return "\(seconds / 60)-min"
    }
}

// MARK: - Claude Code (Anthropic OAuth)

struct ClaudeProvider: Provider {
    let name = "Claude"
    let short = "C"
    static let service = "Claude Code-credentials"
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    /// The sign-in read from the keychain, kept in memory for up to an hour while its token is valid, so the
    /// keychain (and its prompt, if there is one) isn't asked every five minutes. Dropped on a 401.
    private static var cached: (root: [String: Any], at: Date)?
    private static let cacheLock = NSLock()
    static func forgetCredentials() { cacheLock.lock(); cached = nil; cacheLock.unlock() }
    private static func remembered() -> [String: Any]? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let c = cached, Date().timeIntervalSince(c.at) < 3600,
              let exp = ((c.root["claudeAiOauth"] as? [String: Any])?["expiresAt"] as? NSNumber)?.doubleValue,
              exp / 1000 > Date().timeIntervalSince1970 + 300 else { return nil }
        return c.root
    }
    private static func remember(_ root: [String: Any]) { cacheLock.lock(); cached = (root, Date()); cacheLock.unlock() }
    /// Whether Claude Code's keychain item exists. Reads its attributes only, never the secret, so macOS doesn't ask.
    static var hasKeychainItem: Bool { run("/usr/bin/security", ["find-generic-password", "-s", service], timeout: 10).0 == 0 }

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://claude.ai/settings/usage"))
        var saveWarning: String? = nil
        var root: [String: Any]
        if let r = Self.remembered() { root = r } else {
            // Read the credential blob Claude Code keeps in the login keychain.
            let (code, blob) = run("/usr/bin/security", ["find-generic-password", "-s", Self.service, "-w"], timeout: keychainTimeout)
            // 44 is errSecItemNotFound. Anything else (denied, cancelled, no GUI yet at login, a timeout) is a failed read,
            // not a missing tool, so the last figures stay on screen.
            if code != 0 && code != 44 {
                st.error = code == -2 ? "Reading Claude Code's sign-in from the keychain timed out; macOS may be waiting for you to allow it. Choose Refresh Now to ask again."
                                      : "Couldn't read Claude Code's sign-in from the keychain (it was denied or cancelled). Allow Leeway when macOS asks."
                return st
            }
            guard code == 0, let data = blob.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8), let r = try? json(data) else {
                st.missing = "No Claude Code sign-in in the keychain. Install Claude Code and run `claude`, and allow keychain access when macOS asks."
                return st
            }
            root = r
            Self.remember(r)
        }
        guard var oauth = root["claudeAiOauth"] as? [String: Any], var access = oauth["accessToken"] as? String else {
            st.missing = "No Claude Code sign-in in the keychain. Install Claude Code and run `claude`, and allow keychain access when macOS asks."
            return st
        }
        st.plan = (oauth["subscriptionType"] as? String)?.capitalized
        // No expiry in the blob: try the token, and let a 401 say if it's expired.
        let expiresAt = (oauth["expiresAt"] as? NSNumber).map { $0.doubleValue / 1000 } ?? .greatestFiniteMagnitude
        if expiresAt < Date().timeIntervalSince1970 + 120, !allowTokenRefresh {
            st.error = "Claude Code's sign-in has expired. Run `claude` once to renew it, \(refreshHint)."
            return st
        }
        if expiresAt < Date().timeIntervalSince1970 + 120, let refresh = oauth["refreshToken"] as? String {
            // Expired and the user opted in: refresh the same way Claude Code does and write the blob back.
            do {
                let (c, d) = try http("https://console.anthropic.com/v1/oauth/token", method: "POST",
                                      headers: ["Content-Type": "application/json"],
                                      body: jsonData(["grant_type": "refresh_token", "refresh_token": refresh, "client_id": Self.clientID]))
                let o = (try? json(d)) ?? [:]
                guard c == 200, let newAccess = o["access_token"] as? String else {
                    let why = redacted((o["error_description"] as? String) ?? (o["error"] as? String) ?? "HTTP \(c)")
                    st.error = "Claude Code's saved sign-in can't be refreshed (\(why)). Run `claude` in a terminal and sign in again; the desktop app's own session doesn't update this."
                    return st
                }
                access = newAccess
                oauth["accessToken"] = newAccess
                if let r = o["refresh_token"] as? String { oauth["refreshToken"] = r }
                if let e = o["expires_in"] as? Double { oauth["expiresAt"] = Int((Date().timeIntervalSince1970 + e) * 1000) }
                root["claudeAiOauth"] = oauth
                Self.remember(root)
                let acct = keychainAccount() ?? NSUserName()
                let newBlob = String(decoding: jsonData(root), as: UTF8.self)
                // Sent on standard input, not as an argument, so the new sign-in never shows in the process list.
                let (saved, out) = run("/usr/bin/security", ["-i"], timeout: keychainTimeout,
                                       input: Data(("add-generic-password -U -a \(securityQuoted(acct)) -s \(securityQuoted(Self.service)) -w \(securityQuoted(newBlob))\n").utf8))
                if saved != 0 || !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { saveWarning = "Renewed the sign-in but couldn't save it to the keychain; if Claude Code asks you to sign in, do so once." }
            } catch {
                st.error = "Refresh failed: \(error)"
                return st
            }
        }
        do {
            let (c, d) = try http("https://api.anthropic.com/api/oauth/usage",
                                  headers: ["Authorization": "Bearer \(access)", "anthropic-beta": "oauth-2025-04-20"])
            // The status first: a rate limit or outage can come back as plain text, and it must still count as a 429.
            guard c == 200 else {
                if c == 401 { Self.forgetCredentials() }
                let msg = (((try? json(d))?["error"] as? [String: Any])?["message"] as? String) ?? String(decoding: d, as: UTF8.self)
                throw HTTPError.status(c, msg)
            }
            Self.parse(try json(d), into: &st)
        } catch { st.error = "\(error)" }
        // Kept apart from the parser's breakdown note, which would otherwise replace it.
        if let w = saveWarning { st.note = [w, st.note].compactMap { $0 }.joined(separator: " · ") }
        return st
    }

    private func keychainAccount() -> String? {
        let (_, out) = run("/usr/bin/security", ["find-generic-password", "-s", Self.service], timeout: keychainTimeout)
        guard let r = out.range(of: "\"acct\"<blob>=\"") else { return nil }
        let rest = out[r.upperBound...]
        return rest.split(separator: "\"").first.map(String.init)
    }
}

// MARK: - Codex (ChatGPT account)

struct CodexProvider: Provider {
    let name = "Codex"
    let short = "X"
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    let path = home(".codex/auth.json")

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://chatgpt.com/codex/settings/usage"))
        guard let data = FileManager.default.contents(atPath: path), var root = try? json(data),
              var tokens = root["tokens"] as? [String: Any], var access = tokens["access_token"] as? String else {
            st.missing = "No Codex sign-in found. Install the Codex CLI and run `codex` to sign in with ChatGPT."
            return st
        }
        let acct = tokens["account_id"] as? String ?? ""
        if let exp = jwtExpiry(access), exp < Date().addingTimeInterval(120), !allowTokenRefresh {
            st.error = "Codex's sign-in has expired. Run `codex` once to renew it, \(refreshHint)."
            return st
        }
        if let exp = jwtExpiry(access), exp < Date().addingTimeInterval(120), let refresh = tokens["refresh_token"] as? String {
            do {
                let (c, d) = try http("https://auth.openai.com/oauth/token", method: "POST",
                                      headers: ["Content-Type": "application/json"],
                                      body: jsonData(["client_id": Self.clientID, "grant_type": "refresh_token",
                                                      "refresh_token": refresh, "scope": "openid profile email"]))
                let o = (try? json(d)) ?? [:]
                guard c == 200, let a = o["access_token"] as? String else {
                    st.error = "Codex's sign-in has expired and couldn't be renewed (HTTP \(c)). Run `codex` once to sign in again."
                    return st
                }
                access = a
                tokens["access_token"] = a
                if let r = o["refresh_token"] as? String { tokens["refresh_token"] = r }
                if let i = o["id_token"] as? String { tokens["id_token"] = i }
                root["tokens"] = tokens
                root["last_refresh"] = ISO8601DateFormatter().string(from: Date())
                try writeKeepingPermissions(jsonData(root), to: path)
            } catch { st.error = "Refresh failed: \(error)"; return st }
        }
        do {
            let (c, d) = try http("https://chatgpt.com/backend-api/wham/usage",
                                  headers: ["Authorization": "Bearer \(access)", "ChatGPT-Account-Id": acct, "User-Agent": "codex-cli"])
            guard c == 200 else { throw HTTPError.status(c, String(decoding: d, as: UTF8.self)) }
            let o = try json(d)
            Self.parse(o, into: &st)
        } catch { st.error = "\(error)" }
        return st
    }
}

// MARK: - Gemini CLI (Code Assist)

struct GeminiProvider: Provider {
    let name = "Gemini"
    let short = "G"
    /// The Gemini CLI is an "installed app" in Google's OAuth terms, so its client id and secret ship inside the CLI
    /// itself. They are read from the user's own install at runtime rather than copied into this source.
    /// Looked up again on each renewal until found, so installing the CLI after Leeway started still works.
    private static var foundClient: (id: String, secret: String)?
    private static let clientLock = NSLock()
    static var cliOAuthClient: (id: String, secret: String)? {
        clientLock.lock(); defer { clientLock.unlock() }
        if foundClient == nil { foundClient = findCLIOAuthClient() }
        return foundClient
    }
    static func findCLIOAuthClient() -> (id: String, secret: String)? {
        guard let bin = Tools.find("gemini") else { return nil }
        var dir = URL(fileURLWithPath: bin).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<4 where !FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path) { dir.deleteLastPathComponent() }
        // Only search the CLI's own package; without one we'd be grepping something like /opt/homebrew.
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path) else { return nil }
        let (_, out) = run("/usr/bin/grep", ["-rhoE", "--include=*.js", #"OAUTH_CLIENT_(ID|SECRET) ?= ?["'][^"']+["']"#, dir.path])
        func value(_ key: String) -> String? {
            guard let line = out.split(separator: "\n").first(where: { $0.hasPrefix("OAUTH_CLIENT_\(key)") }) else { return nil }
            let parts = line.split(whereSeparator: { $0 == "\"" || $0 == "'" })
            return parts.count >= 2 ? String(parts[1]) : nil
        }
        guard let id = value("ID"), let secret = value("SECRET") else { return nil }
        return (id, secret)
    }
    private static var memo: (refresh: String, access: String, until: Date)?
    static func renewed(for refresh: String) -> String? {
        clientLock.lock(); defer { clientLock.unlock() }
        guard let m = memo, m.refresh == refresh, m.until > Date().addingTimeInterval(120) else { return nil }
        return m.access
    }
    static func keep(access: String, for refresh: String, until: Date) { clientLock.lock(); memo = (refresh, access, until); clientLock.unlock() }
    let path = home(".gemini/oauth_creds.json")
    let endpoint = "https://cloudcode-pa.googleapis.com/v1internal"

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://gemini.google.com"))
        guard let data = FileManager.default.contents(atPath: path), var creds = try? json(data),
              var access = creds["access_token"] as? String else {
            st.missing = "No Gemini CLI sign-in found. Install the Gemini CLI and run `gemini` to sign in."
            return st
        }
        let expiry = (creds["expiry_date"] as? Double ?? 0) / 1000
        // With writing off, a token renewed earlier lives only in memory; reuse it rather than renewing every refresh.
        if expiry < Date().timeIntervalSince1970 + 120, let refresh = creds["refresh_token"] as? String,
           let m = Self.renewed(for: refresh) {
            access = m
        } else if expiry < Date().timeIntervalSince1970 + 120, let refresh = creds["refresh_token"] as? String {
            guard let client = Self.cliOAuthClient else {
                st.error = "Gemini's sign-in has expired. Run `gemini` once to renew it."
                return st
            }
            do {
                let form = formBody([("client_id", client.id), ("client_secret", client.secret), ("refresh_token", refresh), ("grant_type", "refresh_token")])
                let (c, d) = try http("https://oauth2.googleapis.com/token", method: "POST",
                                      headers: ["Content-Type": "application/x-www-form-urlencoded"], body: form)
                let o = (try? json(d)) ?? [:]
                guard c == 200, let a = o["access_token"] as? String else {
                    st.error = "Gemini's sign-in has expired and couldn't be renewed (HTTP \(c)). Run `gemini` once to sign in again."
                    return st
                }
                access = a
                creds["access_token"] = a
                if let e = o["expires_in"] as? Double {
                    creds["expiry_date"] = Int((Date().timeIntervalSince1970 + e) * 1000)
                    Self.keep(access: a, for: refresh, until: Date().addingTimeInterval(e))
                }
                if let i = o["id_token"] as? String { creds["id_token"] = i }
                // Google doesn't rotate refresh tokens, so a short-lived access token held in memory disturbs nothing.
                // The Gemini CLI's own file is only updated when the user has opted in.
                if allowTokenRefresh { try writeKeepingPermissions(jsonData(creds), to: path) }
            } catch { st.error = "Refresh failed: \(error)"; return st }
        }
        let headers = ["Authorization": "Bearer \(access)", "Content-Type": "application/json"]
        do {
            var meta: [String: Any] = ["ideType": "IDE_UNSPECIFIED", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"]
            var body: [String: Any] = [:]
            let configured = configuredProject()
            if let p = configured { meta["duetProject"] = p; body["cloudaicompanionProject"] = p }
            body["metadata"] = meta
            let (c1, d1) = try http("\(endpoint):loadCodeAssist", method: "POST", headers: headers, body: jsonData(body))
            guard c1 == 200 else { throw HTTPError.status(c1, String(decoding: d1, as: UTF8.self)) }
            let load = try json(d1)
            let tier = (load["paidTier"] as? [String: Any]) ?? (load["currentTier"] as? [String: Any])
            st.plan = tier?["name"] as? String
            guard let project = (load["cloudaicompanionProject"] as? String) ?? configured else {
                if let inel = (load["ineligibleTiers"] as? [[String: Any]])?.first, let code = inel["reasonCode"] as? String {
                    if code == "RESTRICTED_DASHER_USER" {
                        st.plan = "Workspace account"
                        st.needsSetup = true
                        st.note = "Needs a Google Cloud project: add GOOGLE_CLOUD_PROJECT=<id> to ~/.gemini/.env (Leeway reads it there, not from your shell profile). Click for setup docs."
                        st.link = URL(string: "https://github.com/google-gemini/gemini-cli/blob/main/docs/get-started/authentication.md")
                    } else if code == "UNSUPPORTED_CLIENT" {
                        // The Antigravity CLI keeps its Google sign-in in the same file; whichever signed in last owns it.
                        st.note = "Google won't give Gemini CLI quota for this sign-in. If Antigravity signed in after the Gemini CLI, it replaced its sign-in: run `gemini` to sign in again, or untick Gemini in Settings › Tools."
                    } else {
                        st.note = "Not eligible (\(code)); quota unavailable"
                    }
                } else {
                    st.note = "No Code Assist project; quota unavailable"
                }
                return st
            }
            let (c2, d2) = try http("\(endpoint):retrieveUserQuota", method: "POST", headers: headers, body: jsonData(["project": project]))
            guard c2 == 200 else { throw HTTPError.status(c2, String(decoding: d2, as: UTF8.self)) }
            let q = try json(d2)
            Self.parse(quota: q, into: &st)
        } catch { st.error = "\(error)" }
        return st
    }
}

extension GeminiProvider {
    /// One line of a .env file the way dotenv reads it: an optional `export`, spaces around `=`, quotes, and a
    /// trailing `# comment` after an unquoted value.
    static func envValue(_ line: String, keys: [String]) -> String? {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") { return nil }
        if t.hasPrefix("export ") { t = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard let eq = t.firstIndex(of: "="), keys.contains(t[..<eq].trimmingCharacters(in: .whitespaces)) else { return nil }
        var v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if let q = v.first, q == "\"" || q == "'", let end = v.dropFirst().firstIndex(of: q) {
            v = String(v[v.index(after: v.startIndex)..<end])
        } else if let hash = v.range(of: " #") ?? v.range(of: "\t#") {
            v = v[..<hash.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        return v.isEmpty ? nil : v
    }

    /// Same precedence Gemini CLI uses: environment, then ~/.gemini/.env.
    func configuredProject() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env["GOOGLE_CLOUD_PROJECT"] ?? env["GCLOUD_PROJECT"], !p.isEmpty { return p }
        if let text = try? String(contentsOfFile: home(".gemini/.env"), encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                if let v = Self.envValue(String(line), keys: ["GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT"]) { return v }
            }
        }
        return nil
    }
}

extension MuseProvider {
    /// Muse logs every refused model call in its session journal. When the subscription quota is
    /// exhausted the server sends no usage snapshot at all, so the 429 text is the only usage signal:
    /// "Subscription quota exhausted. Your usage window resets at 2026-11-02T00:00:00Z."
    /// Reset times from refused requests in one journal. Only a `reason` field counts: the same sentence also turns
    /// up in files and tool output a session has read (this source file, for one), and those aren't refusals.
    static func refusalResets(in text: String) -> [Date] {
        let re = try! NSRegularExpression(pattern: #"Subscription quota exhausted\. Your usage window resets at ([0-9T:\-]+Z)"#)
        var out: [Date] = []
        func walk(_ o: Any, key: String) {
            if let d = o as? [String: Any] { d.forEach { walk($0.value, key: $0.key) } }
            else if let a = o as? [Any] { a.forEach { walk($0, key: key) } }
            else if key == "reason", let s = o as? String, let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                    let r = Range(m.range(at: 1), in: s), let d = iso(String(s[r])) { out.append(d) }
        }
        for line in text.split(separator: "\n") where line.contains("Subscription quota exhausted") {
            if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) { walk(o, key: "") }
        }
        return out
    }

    /// The full allowance a refused request points to. A reset more than six hours after the refusal can't be the
    /// 5-hour window, so it's the weekly one, under the label Muse's own figures use (and its history continues).
    static func exhausted(reset: Date, seen: Date) -> UsageWindow {
        reset.timeIntervalSince(seen) > 6 * 3600
            ? UsageWindow(label: "Weekly", usedPercent: 100, resetsAt: reset, windowSeconds: oneWeek)
            : UsageWindow(label: "Usage window", usedPercent: 100, resetsAt: reset)
    }

    func lastQuotaExhausted() -> (Date, Date)? {
        let root = home(".local/share/muse/sessions")
        guard let e = FileManager.default.enumerator(atPath: root) else { return nil }
        let cutoff = Date().addingTimeInterval(-3 * 86400)
        var best: (Date, Date)? = nil
        while let rel = e.nextObject() as? String {
            guard rel.hasSuffix("session.jsonl") else { continue }
            let path = root + "/" + rel
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mod = attrs[.modificationDate] as? Date, mod > cutoff,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for d in Self.refusalResets(in: text) {
                // Newest journal first, then the latest reset in it: a long session can have hit the quota in an earlier window too.
                if best == nil || mod > best!.1 || (mod == best!.1 && d > best!.0) { best = (d, mod) }
            }
        }
        return best
    }
}

/// How long ago, in the same units as `relative`: "27m", "3h 5m". Never "0m": under a minute is "<1m".
func agoShort(_ d: Date) -> String {
    let secs = Date().timeIntervalSince(d)
    return secs < 60 ? "<1m" : relative(Date().addingTimeInterval(secs))
}

/// "just now", "12 min ago", "at 14:05", "at Mon 14:05".
func agoText(_ d: Date) -> String {
    let secs = Int(Date().timeIntervalSince(d))
    if secs < 60 { return "just now" }
    if secs < 3600 { return "\(secs / 60) min ago" }
    let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(d) ? "jmm" : "EEEjmm")
    return "at " + f.string(from: d)
}

// MARK: - Grok Build via the CLI's own agent (JSON-RPC over stdio)
//
// `grok agent stdio` speaks the Agent Client Protocol. Its own /usage screen asks it for the account's usage
// (`_x.ai/account/usage` since the unified CLI of Nov 2026, `_x.ai/billing` before); we ask the same question,
// so the app never touches the auth token itself. The unified CLI answers without a sign-in step.

final class ACPClient {
    private let proc = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private var buffer = Data()
    private let lock = NSLock()
    private var lines: [String] = []
    private let gotLine = DispatchSemaphore(value: 0)
    private var nextID = 1

    init(binary: String, args: [String], cwd: String) throws {
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let self = self else { return }
            // POSIX read: returns whatever is in the pipe right now and can't raise, unlike the NSFileHandle
            // readers (availableData throws an ObjC exception if the pipe is gone; read(upToCount:) blocks for a full count).
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            let n = Darwin.read(h.fileDescriptor, &buf, buf.count)
            guard n > 0 else { if n == 0 { h.readabilityHandler = nil }; return }
            let d = Data(buf[0..<n])
            self.lock.lock()
            self.buffer.append(d)
            while let nl = self.buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self)
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                self.lines.append(line)
                self.gotLine.signal()
            }
            self.lock.unlock()
        }
        try proc.run()
    }

    /// Sends a request and waits for the response with the same id; notifications are skipped.
    func call(_ method: String, _ params: [String: Any], timeout: TimeInterval = 25) -> [String: Any]? {
        let id = nextID; nextID += 1
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        guard proc.isRunning else { return nil }
        // The agent can exit between the isRunning check and this write; the legacy write would abort the app.
        guard (try? stdin.fileHandleForWriting.write(contentsOf: jsonData(msg) + Data([0x0A]))) != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let pending = lines; lines.removeAll()
            lock.unlock()
            for line in pending {
                guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                if let rid = o["id"] as? Int, rid == id { return o }
            }
            if !proc.isRunning { return nil }
            _ = gotLine.wait(timeout: .now() + 0.5)
        }
        return nil
    }

    func close() {
        stdout.fileHandleForReading.readabilityHandler = nil
        try? stdin.fileHandleForWriting.close()          // EOF: the agent should exit on its own
        let deadline = Date().addingTimeInterval(2)
        while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if proc.isRunning { proc.terminate() }
        let deadline2 = Date().addingTimeInterval(2)
        while proc.isRunning && Date() < deadline2 { Thread.sleep(forTimeInterval: 0.1) }
        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        proc.waitUntilExit()
    }
}

/// Antigravity (Google). Asks the Antigravity CLI itself: `agy -p /usage` prints the quota it shows you, without
/// a model call or a conversation, so Leeway never reads its sign-in. It starts the CLI, so at most every 15
/// minutes (Refresh Now asks again), with its log sent nowhere so no files pile up.
struct AntigravityProvider: Provider {
    let name = "Antigravity"
    let short = "A"
    static let minInterval: TimeInterval = 15 * 60
    private static var last: (at: Date, status: ProviderStatus)?
    private static let lock = NSLock()

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://antigravity.google"))
        guard let agy = Tools.find("agy") else {
            st.missing = "The `agy` command wasn't found. Install the Antigravity CLI and run `agy` to sign in."
            return st
        }
        Self.lock.lock(); let cached = Self.last; Self.lock.unlock()
        if let c = cached, !forceSlowChecks, Date().timeIntervalSince(c.at) < Self.minInterval { return c.status }
        let (code, out) = run(agy, ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null", "--print-timeout", "30s"],
                              timeout: 45, cwd: NSTemporaryDirectory())
        Self.parse(out, exitCode: code, into: &st)
        if st.error == nil { Self.lock.lock(); Self.last = (Date(), st); Self.lock.unlock() }
        return st
    }

    /// The CLI's JSON: command.data.groups[].buckets[] with a window ("weekly" or "5h"), remaining_fraction and
    /// reset_time. A bucket not used yet has no reset time (sent as 1970).
    static func parse(_ out: String, exitCode: Int32 = 0, into st: inout ProviderStatus) {
        let o = out.firstIndex(of: "{").flatMap { a in out.lastIndex(of: "}").flatMap { b in
            (try? JSONSerialization.jsonObject(with: Data(out[a...b].utf8))) as? [String: Any] } }
        let groups = ((o?["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        if groups == nil, ["not logged in", "not signed in", "log in", "sign in"].contains(where: out.lowercased().contains) {
            st.error = "Antigravity isn't signed in. Run `agy` to sign in."; return
        }
        guard o != nil else {
            st.error = exitCode == 0 ? "The Antigravity CLI's /usage output wasn't understood; its format may have changed. Try Check for Updates."
                                     : "The Antigravity CLI couldn't report usage (exit \(exitCode)): \(redacted(String(out.prefix(160))))"
            return
        }
        for g in groups ?? [] {
            let full = g["name"] as? String ?? "Models"
            if let m = models(in: g) { st.groupModels[full] = m }
            // Short enough for the row's label column: "Gemini Models" → Gemini, "Claude and GPT models" → Claude/GPT
            // (not plain "Claude", which reads as your Claude plan). Agents and the row's tooltip get the full name.
            let shortName = full.contains("Claude") || full.contains("GPT") ? "Claude/GPT" : full.split(separator: " ").first.map(String.init) ?? full
            for bk in g["buckets"] as? [[String: Any]] ?? [] {
                let window = bk["window"] as? String ?? ""
                let (label, kind, len): (String, UsageWindow.Kind, TimeInterval)
                switch window {
                case "weekly": (label, kind, len) = ("\(shortName) weekly", .allowance, oneWeek)
                case "5h": (label, kind, len) = ("\(shortName) 5-hour", .short, fiveHours)
                default: continue
                }
                let reset = iso(bk["reset_time"] as? String).flatMap { $0.timeIntervalSince1970 > 86400 ? $0 : nil }
                // Zero is left out of the JSON, so a missing fraction with a reset time means nothing left.
                guard let frac = (bk["remaining_fraction"] as? Double) ?? (reset != nil ? 0 : nil) else { continue }
                if kind == .short && frac >= 1 { continue }   // an untouched 5-hour limit says nothing; shown once used
                st.windows.append(UsageWindow(label: label, usedPercent: min(100, max(0, (1 - frac) * 100)), resetsAt: reset,
                                              kind: kind, windowSeconds: len, scoped: kind == .allowance, group: full))
            }
        }
        if st.windows.isEmpty { st.error = "The Antigravity CLI's /usage output had no limits Leeway knows; its format may have changed. Try Check for Updates." }
        st.groupModels = st.groupModels.filter { g, _ in st.windows.contains { $0.group == g } }
    }

    /// A group's models: a list if the CLI ever sends one, else from its description, "Models within this group:
    /// Gemini 4 Neon, Gemini 4 Carbon". A description in any other form gives none rather than a guess.
    static func models(in g: [String: Any]) -> [String]? {
        if let list = g["models"] as? [String] { return list.isEmpty ? nil : list }
        guard let d = g["description"] as? String, let colon = d.firstIndex(of: ":"),
              d[..<colon].lowercased().contains("model") else { return nil }
        let names = d[d.index(after: colon)...].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))) }
            .filter { !$0.isEmpty && $0.count <= 60 }
        return names.isEmpty ? nil : names
    }
}

/// A model list short enough for one line, without losing a name: a run sharing all but the last word says the
/// shared part once ("Gemini 4 Neon, Carbon, Hydrogen"), and "Orchestrator (Neon)", "Orchestrator (Carbon)" become
/// "Orchestrator (Neon, Carbon)".
func compactModelList(_ names: [String]) -> String {
    var parts: [String] = []
    var run: (base: String, items: [String], paren: Bool)? = nil
    func flush() {
        guard let r = run else { return }
        parts.append(r.paren ? "\(r.base) (\(r.items.joined(separator: ", ")))"
                             : ([r.base.isEmpty ? r.items[0] : "\(r.base) \(r.items[0])"] + r.items.dropFirst()).joined(separator: ", "))
        run = nil
    }
    for n in names {
        if n.hasSuffix(")"), let open = n.lastIndex(of: "("), open > n.startIndex {
            let base = n[..<open].trimmingCharacters(in: .whitespaces), inner = String(n[n.index(after: open)..<n.index(before: n.endIndex)])
            if let r = run, r.paren, r.base == base { run!.items.append(inner); continue }
            flush(); run = (base, [inner], true); continue
        }
        let words = n.split(separator: " ")
        let base = words.dropLast().joined(separator: " "), last = words.last.map(String.init) ?? n
        if let r = run, !r.paren, !base.isEmpty, r.base == base { run!.items.append(last); continue }
        flush(); run = (base, [last], false)
    }
    flush()
    return parts.joined(separator: ", ")
}

struct GrokProvider: Provider {
    let name = "Grok"
    let short = "K"

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://grok.com/?_s=usage"))
        guard let binary = Tools.find("grok", extra: [home(".grok/bin")]) else { st.missing = "The `grok` command wasn't found. Install the Grok CLI and run `grok login`."; return st }
        guard FileManager.default.fileExists(atPath: home(".grok/auth.json")) else { st.missing = "The Grok CLI is installed but not signed in. Run `grok login`."; return st }
        let client: ACPClient
        do { client = try ACPClient(binary: binary, args: ["agent", "stdio"], cwd: NSTemporaryDirectory()) }
        catch { st.error = "Couldn't start grok agent: \(error.localizedDescription)"; return st }
        defer { client.close() }

        let caps: [String: Any] = ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]
        guard let hello = client.call("initialize", ["protocolVersion": 1, "clientCapabilities": caps,
                                                     "_meta": ["clientType": "leeway-menubar", "clientVersion": appVersion]]) else {
            st.error = "grok agent didn't answer initialize"; return st
        }
        if let e = hello["error"] as? [String: Any] {
            st.error = "The grok agent refused to start a session (\(redacted(e["message"] as? String ?? "no reason given"))); its protocol may have changed. Try Check for Updates."
            return st
        }
        // The unified CLI answers this without a sign-in step; an older one doesn't know it, and gets the old route.
        if let reply = client.call("_x.ai/account/usage", [:]),
           ((reply["error"] as? [String: Any])?["code"] as? Int) != -32601 { return Self.unified(client, reply: reply, into: st) }
        guard let auth = client.call("authenticate", ["methodId": "cached_token"]) else {
            st.error = "grok agent didn't answer authenticate"; return st
        }
        if let e = auth["error"] as? [String: Any] {
            // Only call it an expired sign-in when the agent says so; anything else is a change we don't understand.
            let why = (e["message"] as? String ?? "").lowercased()
            st.error = ["auth", "token", "login", "expired", "credential", "unauthor"].contains(where: why.contains)
                ? "Grok's sign-in has expired; run `grok login`"
                : "The grok agent wouldn't authenticate (\(redacted(e["message"] as? String ?? "no reason given"))). Try Check for Updates."
            return st
        }
        let meta = (auth["result"] as? [String: Any])?["_meta"] as? [String: Any]
        st.plan = meta?["subscription_tier"] as? String

        guard let bill = client.call("_x.ai/billing", [:]), let result = bill["result"] as? [String: Any] else {
            st.error = "No billing answer from grok agent"; return st
        }
        Self.parse(billing: result, into: &st)
        return st
    }

    /// The unified CLI (2.0 and later, signed in through Cursor) answers `_x.ai/account/usage` with no sign-in step.
    /// Only when it refuses does Leeway ask whether it's signed in, to say why.
    static func unified(_ client: ACPClient, reply: [String: Any], into start: ProviderStatus) -> ProviderStatus {
        var st = start
        if let e = reply["error"] as? [String: Any] {
            if let sub = client.call("_x.ai/auth/check_subscription", [:])?["result"] as? [String: Any], sub["authenticated"] as? Bool == false {
                st.error = "Grok isn't signed in. Run `grok` to sign in."; return st
            }
            let why = (e["message"] as? String ?? "").lowercased()
            st.error = ["authentication required", "not signed in", "login", "unauthor"].contains(where: why.contains)
                ? "Grok isn't signed in. Run `grok` to sign in."
                : "The grok agent wouldn't report usage (\(redacted(e["message"] as? String ?? "no reason given"))); its protocol may have changed. Try Check for Updates."
            return st
        }
        parse(accountUsage: reply["result"] as? [String: Any] ?? [:], into: &st)
        return st
    }
}

// MARK: - Muse Code (Meta) via `muse usage --json`

struct MuseProvider: Provider {
    let name = "Muse"
    let short = "M"

    func fetch() -> ProviderStatus {
        var st = figures()
        // Muse's saved sign-in has a subscription flag, but it isn't kept current (it said false while Muse was
        // refusing requests over the subscription's own quota). It's only a fallback plan name, used when there's no
        // tier from the server and no sign of a quota.
        if st.missing == nil, st.plan == nil, let ad = FileManager.default.contents(atPath: home(".config/muse/auth.json")), let ao = try? json(ad),
           let a = ((ao["providers"] as? [String: Any])?["meta"] as? [String: Any])?["subs_active"] as? Bool, a || st.windows.isEmpty {
            st.plan = a ? "Subscribed" : "No subscription"
        }
        return st
    }

    private func figures() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://www.meta.ai"))
        guard let muse = Tools.find("muse") else { st.missing = "The `muse` command wasn't found. Install Muse Code and sign in."; return st }
        let (code, out) = run(muse, ["usage", "--json"])
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let data = String(line).data(using: .utf8), let o = try? json(data) else {
            st.error = code == 0 ? "Unexpected output from muse usage" : "muse usage failed: \(redacted(String(out.prefix(200))).prefix(100))"
            return st
        }
        // No figures in this reply. Keep the last ones (marked old) if there are any; the note is for when there aren't.
        st.keepsLast = o["allowance"] == nil
        guard let allowance = o["allowance"] as? [String: Any] else {
            if let (reset, seen) = lastQuotaExhausted() {
                if reset > Date() {
                    st.fetchedAt = seen
                    st.windows.append(Self.exhausted(reset: reset, seen: seen))
                    st.note = "Quota exhausted — from Muse's last refused request (\(agoShort(seen)) ago)"
                    return st
                } else if reset > Date().addingTimeInterval(-7 * 86400) {
                    st.note = "New window since \(absolute(reset)). Figures appear after your next Muse prompt."
                    return st
                }
            }
            let reason = (o["reason"] as? String) ?? ""
            switch reason {
            case "server_sent_no_usage": st.note = "Figures appear after your next Muse prompt; Meta only reports usage once a window has started."
            case "no_allowance": st.note = "Muse reports no allowance for this account right now. Figures appear after your next Muse prompt if there is one."
            default: st.note = (o["hint"] as? String).map(redacted) ?? "No usage data"
            }
            return st
        }
        // When the figures were taken. Without a time they count as current, so an older refusal can't override them.
        let now = Date()
        let asOf = (allowance["asOfMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }.map { min($0, now) } ?? now
        if let (reset, seen) = lastQuotaExhausted(), seen > asOf, reset > Date() {
            st.fetchedAt = seen
            st.windows.append(Self.exhausted(reset: reset, seen: seen))
            st.note = "Quota exhausted — from Muse's last refused request (\(agoShort(seen)) ago)"
            if let plan = allowance["tier"] as? String { st.plan = plan }
            return st
        }
        Self.parse(allowance: allowance, into: &st)
        return st
    }
}

// MARK: - Grok Bot (Cursor's desktop agent, sold under the Grok brand; bundle id com.anysphere.sand)
//
// The app keeps the last allowance reading it fetched from cursor.com in its own persistence store:
//   ~/Library/Application Support/Grok Bot/sand-client-persistence/<base32(key)>.blob
//   key = "sand.client.slice.account.<account>.weekly-usage.cache"
//   {schemaVersion:2, value:{kind:"present", reading:{usage:{percentUsed, nextResetMs, grokPlanLabel,
//      isSandTrial, isTeamSeat, hasNonZeroIncludedLimit, onDemand{usedCents,limitCents}}, readAtMs}, expiresAtMs}}
// Reading that file needs no network and no tokens; the figure is as fresh as the app's own last check.
struct GrokBotProvider: Provider {
    let name = "Grok Bot"
    let short = "B"
    static let appPath = "/Applications/Grok Bot.app"
    static let storeDir = home("Library/Application Support/Grok Bot/sand-client-persistence")

    func fetch() -> ProviderStatus {
        var st = ProviderStatus(name: name, short: short, link: URL(string: "https://cursor.com/dashboard"))
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: Self.storeDir) else {
            st.missing = fm.fileExists(atPath: Self.appPath) ? "Grok Bot is installed but hasn't been signed in yet. Open it once." : "The Grok Bot app isn't installed."
            return st
        }
        // One cache per signed-in account; take the most recently written.
        var best: (path: String, mtime: Date)? = nil
        for f in files where f.hasSuffix(".blob") {
            guard let key = base32Decode(String(f.dropLast(5))), key.hasSuffix(".weekly-usage.cache") else { continue }
            let path = Self.storeDir + "/" + f
            let m = ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
            if best == nil || m > best!.mtime { best = (path, m) }
        }
        guard let blob = best else {
            st.note = "No allowance cached yet — open Grok Bot once so it fetches its usage."
            return st
        }
        // A file that's there but unreadable is a changed format (or a write in progress), not "no figures":
        // as an error, the last figures stay on screen.
        guard let data = fm.contents(atPath: blob.path), let o = try? json(data), let value = o["value"] as? [String: Any] else {
            st.error = "Grok Bot's saved reading couldn't be read; its format may have changed. Try Check for Updates."
            return st
        }
        guard (value["kind"] as? String) == "present",
              let reading = value["reading"] as? [String: Any], let usage = reading["usage"] as? [String: Any] else {
            st.note = "Grok Bot has no usage reading saved right now. Open Grok Bot to update it."
            st.keepsLast = true
            if fm.fileExists(atPath: Self.appPath) { st.link = URL(fileURLWithPath: Self.appPath) }
            return st
        }
        let readAt = (reading["readAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? blob.mtime
        st.fetchedAt = readAt
        var notes = Self.parse(usage: usage, into: &st)
        if let n = st.note { notes.append(n) }   // on-demand with no cap
        st = st.rolledOver()
        // The app refreshes this reading itself; say when it stops being current.
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.anysphere.sand").isEmpty
        let expires = (value["expiresAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        // Leeway can't refresh this itself. When it's old, the row opens Grok Bot, which updates it.
        let canOpen = fm.fileExists(atPath: Self.appPath)
        if !running {
            notes.append("Grok Bot is closed; these figures are from \(agoShort(readAt)) ago." + (canOpen ? " Click to open it and update them." : ""))
            if Date().timeIntervalSince(readAt) > 3600 { st.staleSince = readAt }
            if canOpen { st.link = URL(fileURLWithPath: Self.appPath) }
        } else if let e = expires, e < Date() {
            st.staleSince = readAt
            notes.append("Grok Bot's reading has expired; it updates the next time you use Grok Bot.")
            if canOpen { st.link = URL(fileURLWithPath: Self.appPath) }
        } else if Date().timeIntervalSince(readAt) > 15 * 60 {
            // Leeway can't refresh this itself; say whose check it was, so it doesn't read as a failed refresh.
            notes.append("Grok Bot last checked \(agoShort(readAt)) ago; it updates while you use it")
        }
        st.note = notes.joined(separator: " · ").nilIfEmpty
        return st
    }
}

/// RFC 4648 base32 (lower-case, unpadded) → UTF-8 string; Grok Bot names its persistence blobs this way.
func base32Decode(_ s: String) -> String? {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var map = [Character: UInt32](); for (i, c) in alphabet.enumerated() { map[c] = UInt32(i) }
    var bits: UInt32 = 0, count = 0, out = [UInt8]()
    for ch in s.lowercased() {
        guard let v = map[ch] else { if ch == "=" { break } else { return nil } }
        bits = (bits << 5) | v; count += 5
        if count >= 8 { out.append(UInt8((bits >> UInt32(count - 8)) & 0xFF)); count -= 8 }
    }
    return String(bytes: out, encoding: .utf8)
}

// MARK: - Response parsers (pure: no network, files or credentials, so --selftest can exercise them)

extension ClaudeProvider {
    /// Parses the body of api.anthropic.com/api/oauth/usage.
    static func parse(_ o: [String: Any], into st: inout ProviderStatus) {
        if let limits = o["limits"] as? [[String: Any]], !limits.isEmpty {
            for l in limits {
                guard let pct = l["percent"] as? Double else { continue }
                let kind = l["kind"] as? String ?? "limit"
                var label: String
                switch kind {
                case "five_hour": label = "5-hour"
                case "weekly_all": label = "Weekly (all)"
                case "weekly_scoped":
                    let model = ((l["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
                    label = "Weekly " + (model ?? "scoped")
                default: label = kind.replacingOccurrences(of: "_", with: " ").capitalized
                }
                let isShort = kind == "five_hour"
                st.windows.append(UsageWindow(label: label, usedPercent: pct, resetsAt: iso(l["resets_at"] as? String),
                                              kind: isShort ? .short : .allowance, windowSeconds: isShort ? fiveHours : kind.hasPrefix("weekly") ? oneWeek : nil,
                                              scoped: kind == "weekly_scoped"))
            }
        } else {
            let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]
            let labels = ["five_hour": "5-hour", "seven_day": "Weekly (all)", "seven_day_opus": "Weekly Opus", "seven_day_sonnet": "Weekly Sonnet"]
            for k in order {
                guard let w = o[k] as? [String: Any], let u = w["utilization"] as? Double else { continue }
                st.windows.append(UsageWindow(label: labels[k] ?? k, usedPercent: u, resetsAt: iso(w["resets_at"] as? String),
                                              kind: k == "five_hour" ? .short : .allowance, windowSeconds: k == "five_hour" ? fiveHours : oneWeek,
                                              scoped: k == "seven_day_opus" || k == "seven_day_sonnet"))
            }
        }
        if let bd = o["seven_day_breakdown"] as? [String: Any], let rows = bd["rows"] as? [[String: Any]] {
            let parts = rows.compactMap { r -> String? in
                guard let n = r["display_name"] as? String, let p = r["percent"] as? Double, p > 0 else { return nil }
                return "\(n) \(Int(p))%"
            }
            if parts.count > 1 { st.note = "This week: " + parts.joined(separator: " · ") }
        }
        if st.windows.isEmpty { st.error = "The usage reply had no limits in it; its format may have changed. Try Check for Updates." }
        if let x = o["extra_usage"] as? [String: Any] { extraUsage(x, into: &st) }
    }

    /// Claude's extra usage: pay-as-you-go once the plan's limits are reached, when it's switched on. Amounts come
    /// in the currency's minor units (`decimal_places`, 2 when not given), against an optional monthly limit.
    static func extraUsage(_ x: [String: Any], into st: inout ProviderStatus) {
        guard x["is_enabled"] as? Bool == true, x["user_disabled"] as? Bool != true else { return }
        let scale = pow(10, (x["decimal_places"] as? Double) ?? 2)
        let used = ((x["used_credits"] as? Double) ?? 0) / scale
        let currency = (x["currency"] as? String).flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? "USD"
        let reached = x["spend_limit_reached"] as? Bool == true
        if let limit = (x["monthly_limit"] as? Double).map({ $0 / scale }), limit > 0 {
            let pct = reached ? 100 : (x["utilization"] as? Double) ?? used / limit * 100
            st.windows.append(UsageWindow(label: "Extra usage", usedPercent: min(100, max(0, pct)), resetsAt: nil, kind: .spend,
                                          money: .init(used: used, cap: limit, currency: currency)))
        } else if !reached {
            st.onDemandUncapped = true
            let m = UsageWindow.Money(used: used, cap: 0, currency: currency)
            st.note = [st.note, "Extra usage is on with no monthly limit" + (used > 0 ? ", \(dollars(used, m.symbol)) so far" : "")].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

extension CodexProvider {
    /// Parses the body of chatgpt.com/backend-api/wham/usage.
    static func parse(_ o: [String: Any], into st: inout ProviderStatus) {
        // The endpoint's internal plan names don't all match what ChatGPT calls them.
        let planNames = ["prolite": "Pro 100", "pro": "Pro", "plus": "Plus", "free": "Free", "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu", "go": "Go"]
        st.plan = (o["plan_type"] as? String).map { planNames[$0.lowercased()] ?? $0.capitalized }
        // Which ChatGPT account the CLI is signed into matters when the numbers look wrong.
        if let email = o["email"] as? String, !email.isEmpty { st.account = email }
        if let rl = o["rate_limit"] as? [String: Any] {
            for key in ["primary_window", "secondary_window"] {
                guard let w = rl[key] as? [String: Any], let used = w["used_percent"] as? Double else { continue }
                let secs = w["limit_window_seconds"] as? Int ?? 0
                let reset = (w["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
                let short = secs > 0 && secs < 86400
                st.windows.append(UsageWindow(label: secs > 0 ? windowLabel(seconds: secs) + " limit" : "Usage limit", usedPercent: used, resetsAt: reset,
                                              kind: short ? .short : .allowance, windowSeconds: secs > 0 ? TimeInterval(secs) : nil))
            }
        }
        var notes: [String] = []
        if let rl = o["rate_limit"] as? [String: Any], rl["limit_reached"] as? Bool == true { notes.append("Limit reached") }
        if let cr = o["credits"] as? [String: Any] {
            let overLimit = cr["overage_limit_reached"] as? Bool == true
            // Credits keep Codex working once its limits are reached, unless their own overage limit has been hit.
            if cr["unlimited"] as? Bool == true { notes.append("Unlimited credits"); st.onDemandUncapped = !overLimit }
            else if cr["has_credits"] as? Bool == true, let bal = (cr["balance"] as? String) ?? (cr["balance"] as? Double).map({ String(format: "%g", $0) }) {
                notes.append("Credits: \(bal)")
                if !overLimit, (Double(bal) ?? 1) > 0 { st.paidBalance = "\(bal) credits" }
            }
            if overLimit { notes.append("overage limit reached") }
        }
        if let rc = o["rate_limit_reset_credits"] as? [String: Any], let n = rc["available_count"] as? Int, n > 0 { notes.append("\(n) early limit reset\(n == 1 ? "" : "s") left, to use from Codex's usage page") }
        if let sc = o["spend_control"] as? [String: Any], sc["reached"] as? Bool == true {
            notes.append("spend control reached"); st.paidBalance = nil; st.onDemandUncapped = false
        }
        if st.windows.isEmpty && !notes.contains("Unlimited credits") {
            st.error = "The usage reply had no limits in it; its format may have changed. Try Check for Updates."
        }
        if !notes.isEmpty { st.note = notes.joined(separator: " · ") }
    }
}

extension GeminiProvider {
    /// Parses the body of Code Assist's retrieveUserQuota.
    static func parse(quota q: [String: Any], into st: inout ProviderStatus) {
        for b in (q["buckets"] as? [[String: Any]] ?? []) {
            guard let model = b["modelId"] as? String, let frac = b["remainingFraction"] as? Double else { continue }
            let label = model.replacingOccurrences(of: "gemini-", with: "")
            st.windows.append(UsageWindow(label: label, usedPercent: min(100, max(0, (1 - frac) * 100)), resetsAt: iso(b["resetTime"] as? String), windowSeconds: oneDay, scoped: true))
        }
        st.windows.sort { $0.label < $1.label }
        if st.windows.isEmpty { st.error = "The quota reply had no figures in it; its format may have changed. Try Check for Updates." }
    }
}

extension GrokProvider {
    /// Parses the result of the grok agent's `_x.ai/billing` method.
    static func parse(billing result: [String: Any], into st: inout ProviderStatus) {
        if let tier = result["subscription_tier"] as? String, !tier.isEmpty { st.plan = tier }
        let cfg = (result["config"] as? [String: Any]) ?? [:]
        func val(_ k: String) -> Double { ((cfg[k] as? [String: Any])?["val"] as? Double) ?? (cfg[k] as? Double) ?? 0 }
        let period = cfg["currentPeriod"] as? [String: Any]
        let periodEnd = iso(period?["end"] as? String) ?? iso(cfg["billingPeriodEnd"] as? String)
        let periodType = (period?["type"] as? String ?? "").replacingOccurrences(of: "USAGE_PERIOD_TYPE_", with: "").capitalized
        // Proto-style JSON omits zero-valued fields, so a missing creditUsagePercent means 0%.
        let pct = (cfg["creditUsagePercent"] as? Double) ?? 0
        let length: TimeInterval? = ["Weekly": oneWeek, "Daily": oneDay][periodType]
        // A reply with no config, or with neither a percent nor a billing period, is a changed format, not 0% used.
        if cfg.isEmpty || (cfg["creditUsagePercent"] == nil && periodEnd == nil && period == nil) { st.error = "The billing reply had no figures in it; its format may have changed. Try Check for Updates." }
        else {
            st.windows.append(UsageWindow(label: periodType.isEmpty ? "Usage limit" : "\(periodType) limit", usedPercent: min(100, max(0, pct)), resetsAt: periodEnd, windowSeconds: length))
        }
        let cap = val("onDemandCap")
        if cap > 0 { st.windows.append(UsageWindow(label: "Pay-as-you-go", usedPercent: min(100, val("onDemandUsed") / cap * 100), resetsAt: periodEnd, kind: .spend)) }
        let prepaid = val("prepaidBalance")
        if prepaid > 0 { st.note = "Prepaid balance: \(dollars(prepaid))"; st.paidBalance = "\(dollars(prepaid)) prepaid" }
    }

    /// Parses the result of the unified CLI's `_x.ai/account/usage`: kind "planUsage" carries the plan, the period
    /// ("weekly" or "monthly"), usedPercent, resetsAtMs and onDemand (mode "limited" with cents, "unlimited", ...).
    /// The other kinds have no allowance to show: team-managed limits, an API key, or no billing data.
    static func parse(accountUsage r: [String: Any], into st: inout ProviderStatus) {
        switch r["kind"] as? String {
        case "planUsage": break
        case "managedByTeam": st.note = "Usage limits are managed by your team."; return
        case "apiKey", "modelEndpoint", "selfMetered": st.note = "Grok is using an API key, which has no plan allowance to show."; return
        case "noBillingData": st.note = "Grok has no usage figures for this account yet."; st.keepsLast = true; return
        default: st.error = "The usage reply wasn't understood; its format may have changed. Try Check for Updates."; return
        }
        if let plan = r["plan"] as? String, !plan.isEmpty { st.plan = plan }
        let reset = (r["resetsAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        // A missing percent with a reset time means nothing used yet; with neither, the format has changed.
        guard let pct = (r["usedPercent"] as? Double) ?? (reset != nil ? 0 : nil) else {
            st.error = "The usage reply had no figures in it; its format may have changed. Try Check for Updates."; return
        }
        let period = (r["period"] as? String ?? "").lowercased()
        let label = ["weekly": "Weekly limit", "monthly": "Monthly limit", "daily": "Daily limit"][period] ?? "Usage limit"
        st.windows.append(UsageWindow(label: label, usedPercent: min(100, max(0, pct)), resetsAt: reset,
                                      windowSeconds: ["weekly": oneWeek, "daily": oneDay][period]))
        GrokBotProvider.onDemand(r["onDemand"] as? [String: Any], into: &st)
        if r["partialFailure"] is [String: Any] || r["partialFailure"] is String { st.note = [st.note, "Some figures couldn't be fetched this time"].compactMap { $0 }.joined(separator: " · ") }
    }
}

extension GrokBotProvider {
    /// Parses the `usage` object of Grok Bot's cached weekly-usage reading; returns note fragments.
    static func parse(usage: [String: Any], into st: inout ProviderStatus) -> [String] {
        // The unified plan's own name ("Ultra") when there is one: the same plan the Grok CLI shows.
        var plan = (usage["unifiedPlanName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (usage["grokPlanLabel"] as? String) ?? "Grok Bot"
        if usage["isSandTrial"] as? Bool == true { plan += " (trial)" }
        if usage["isTeamSeat"] as? Bool == true { plan += " · team seat" }
        st.plan = plan
        let reset = (usage["nextResetMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        if let pct = usage["percentUsed"] as? Double {
            st.windows.append(UsageWindow(label: "Included usage", usedPercent: min(max(pct, 0), 100), resetsAt: reset, windowSeconds: oneWeek))
        }
        onDemand(usage["onDemand"] as? [String: Any], into: &st)
        if let cents = usage["prepaidBalanceCents"] as? Double, cents > 0 {
            st.paidBalance = "\(dollars(cents / 100)) prepaid"
            st.note = [st.note, "Prepaid balance: \(dollars(cents / 100))"].compactMap { $0 }.joined(separator: " · ")
        }
        if !st.windows.contains(where: \.headline) { st.error = "Grok Bot's saved reading had no allowance figure Leeway recognises; its format may have changed. Try Check for Updates." }
        return []
    }

    /// On-demand use, as Grok Bot and the unified Grok CLI both report it: a cap in cents ("limited", or just a
    /// limitCents), or "unlimited", which has no cap to draw a bar against.
    static func onDemand(_ od: [String: Any]?, into st: inout ProviderStatus) {
        guard let od = od else { return }
        let used = (od["usedCents"] as? Double) ?? 0
        if let limit = od["limitCents"] as? Double, limit > 0 {
            st.windows.append(UsageWindow(label: "On-demand", usedPercent: min(used / limit * 100, 100), resetsAt: nil, kind: .spend,
                                          money: .init(used: used / 100, cap: limit / 100)))
        } else if (od["mode"] as? String) == "unlimited" {
            st.onDemandUncapped = true
            let spent = used > 0 ? ", \(dollars(used / 100)) so far" : ""
            st.note = [st.note, "On-demand use has no cap\(spent)"].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

extension MuseProvider {
    /// Parses the `allowance` object of `muse usage --json`, whose shape isn't documented.
    static func parse(allowance: [String: Any], into st: inout ProviderStatus) {
        // The allowance shape isn't documented; read any percent-like numbers and any reset dates.
        func walk(_ d: [String: Any], prefix: String) {
            var used: Double? = nil, fromRemaining: Double? = nil
            var reset: Date? = nil
            // Keys in sorted order so the result never depends on dictionary order; a "used" figure wins over a
            // "remaining" one when both are present.
            for (k, v) in d.sorted(by: { $0.key < $1.key }) {
                let lk = k.lowercased()
                if let n = v as? Double {
                    if lk.contains("percent") || lk.contains("pct") { if lk.contains("remaining") { fromRemaining = 100 - n } else { used = n } }
                    else if lk.contains("fraction") { if lk.contains("remaining") { fromRemaining = (1 - n) * 100 } else { used = n * 100 } }
                    else if lk.contains("reset") && lk.hasSuffix("ms") { reset = Date(timeIntervalSince1970: n / 1000) }
                    else if lk.contains("reset") && (lk.contains("in") || lk.contains("after") || lk.hasSuffix("seconds") || lk.hasSuffix("secs")) { reset = Date().addingTimeInterval(n) }
                    else if lk.contains("reset") { reset = Date(timeIntervalSince1970: n) }
                } else if let s = v as? String, lk.contains("reset") || lk.hasSuffix("_at") || lk.hasSuffix("end") {
                    reset = iso(s) ?? reset
                } else if let sub = v as? [String: Any] {
                    walk(sub, prefix: prefix.isEmpty ? k : "\(prefix) \(k)")
                }
            }
            var pct = used ?? fromRemaining
            if pct == nil, let u = (d["used"] as? Double), let limit = (d["limit"] as? Double) ?? (d["total"] as? Double), limit > 0 {
                pct = u / limit * 100
            }
            let label: String
            switch prefix.lowercased() {
            case "": label = "Allowance"
            case "window": label = "5-hour window"
            case "weekly": label = "Weekly"
            default: label = prefix.capitalized
            }
            if let p = pct {
                let isShort = label == "5-hour window"
                st.windows.append(UsageWindow(label: label, usedPercent: min(100, max(0, p)), resetsAt: reset, kind: isShort ? .short : .allowance,
                                              windowSeconds: isShort ? fiveHours : label == "Weekly" ? oneWeek : nil))
            }
        }
        walk(allowance, prefix: "")
        if let plan = (allowance["plan"] as? String) ?? (allowance["tier"] as? String) { st.plan = plan }
        if st.windows.isEmpty { st.error = "Muse's usage reply had no figures Leeway recognises; its format may have changed. Try Check for Updates." }
    }
}

// MARK: - Menu rows (fixed width so long notes never stretch the menu)


enum Brand {
    static func color(_ short: String) -> NSColor {
        switch short {
        case "C": return NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)   // Anthropic terracotta
        case "X": return NSColor.labelColor                                         // OpenAI mono
        case "G": return NSColor(srgbRed: 0.26, green: 0.52, blue: 0.96, alpha: 1)   // Gemini blue
        case "K": return NSColor.labelColor                                         // Grok mono
        case "M": return NSColor(srgbRed: 0.02, green: 0.40, blue: 0.87, alpha: 1)   // Meta blue
        case "B": return NSColor.labelColor                                         // Cursor mono (Grok Bot)
        default: return .secondaryLabelColor
        }
    }

    /// Vendor marks bundled as SVG (Contents/Resources/icons/<short>.svg), used as alpha masks.
    static var marks: [String: NSImage] = {
        var out: [String: NSImage] = [:]
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("icons") else { return out }
        for short in ["C", "X", "G", "K", "M", "B"] {
            if let img = NSImage(contentsOf: dir.appendingPathComponent("\(short).svg")) { img.isTemplate = true; out[short] = img }
        }
        return out
    }()

    /// Draws a mark tinted with a colour, resolved at draw time so it follows light/dark appearance.
    static func mark(_ short: String, color: NSColor, size: CGFloat) -> NSImage? {
        guard let src = marks[short] else { return nil }
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill(); rect.fill()
            src.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
            return true
        }
    }
    static func usage(_ pct: Double) -> NSColor {
        if pct >= 90 { return .systemRed }
        if pct >= 75 { return .systemOrange }
        return .controlAccentColor
    }
}

/// "back in 2h 5m", or "resetting…" once the time has passed and the next refresh hasn't caught up yet.
func backIn(_ d: Date) -> String { d.timeIntervalSinceNow < 60 ? "resetting…" : "back in \(relative(d))" }

/// Orange for text: systemOrange is too light to read at 11pt on the light menu, so a darker one there (about 4.7:1).
let warningOrange = NSColor(name: nil) { ap in
    ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemOrange : NSColor(srgbRed: 0.66, green: 0.31, blue: 0, alpha: 1)
}

func relative(_ d: Date) -> String {
    let secs = Int(d.timeIntervalSinceNow)
    if secs <= 0 { return "now" }
    let m = secs / 60, h = secs / 3600, days = secs / 86400
    if secs < 3600 { return "\(m)m" }
    if secs < 86400 { return "\(h)h \((secs % 3600) / 60)m" }
    return "\(days)d \((secs % 86400) / 3600)h"
}

/// "Thu 26 Nov, 11:09" here, "Thu, Nov 26, 11:09 AM" in the US: the Mac's own date and clock settings.
func absolute(_ d: Date) -> String {
    let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEdMMMjmm"); return f.string(from: d)
}

/// "$32" or "$7.40": whole dollars once there's no room for cents.
func dollars(_ v: Double, _ symbol: String = "$") -> String { symbol + (v >= 100 || v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.2f", v)) }

/// The header's one-line verdict on a tool, and its colour. Shared by the dropdown, tooltip and alerts.
func verdict(_ s: ProviderStatus) -> (text: String, color: NSColor)? {
    switch s.availability {
    case .blocked(let until):
        return (until.map { "full · " + backIn($0) } ?? "full", .systemRed)
    case .paidOnly:
        if let m = s.windows.first(where: { $0.kind == .spend && !$0.isFull })?.money { return ("paying · \(dollars(m.used, m.symbol)) of \(dollars(m.cap, m.symbol))", warningOrange) }
        if let b = s.paidBalance { return ("paying · \(b) left", warningOrange) }
        return ("paying on-demand", warningOrange)
    case .available:
        return nil
    }
}

/// A row that opens a link when clicked and closes the menu.
class LinkRowView: NSView {
    var link: URL?
    var highlighted = false { didSet { needsDisplay = true } }
    /// Under the mouse, or reached with the arrow keys (the menu highlights the item; the view draws it).
    var showsHighlight: Bool { link != nil && (highlighted || enclosingMenuItem?.isHighlighted == true) }
    override func mouseDown(with event: NSEvent) { open() }
    /// VoiceOver's press, so a row that says it's a button or link actually does something.
    override func accessibilityPerformPress() -> Bool { guard link != nil else { return false }; open(); return true }
    func open() {
        guard let link = link else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        NSWorkspace.shared.open(link)
    }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        if link != nil {
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
        }
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { highlighted = true }
    override func mouseExited(with event: NSEvent) { highlighted = false }
    override func resetCursorRects() { if link != nil { addCursorRect(bounds, cursor: .pointingHand) } }
}

final class HeaderRowView: LinkRowView {
    let status: ProviderStatus
    /// Tools drawing on this one's allowance, shown in its header ("Grok · Grok Bot") instead of a section each.
    let sharers: [String]
    /// The header's right-hand words, shared by drawing and VoiceOver so the two can't disagree.
    static func state(_ s: ProviderStatus) -> (text: String, color: NSColor, figure: Bool) {
        if s.windows.isEmpty && s.error == nil { return s.needsSetup ? ("setup needed", warningOrange, false) : ("no figures yet", .secondaryLabelColor, false) }
        if s.error != nil { return ("needs attention", warningOrange, false) }
        if let v = verdict(s) { return (v.text, v.color, false) }
        let reset = !s.headlineWindows.isEmpty && s.headlineWindows.allSatisfy(\.assumedReset)
        // Old figures keep their number, in grey with their age: the note under them says why they're old.
        if let since = s.staleSince {
            let figure = reset ? "reset" : s.headline.map { String(format: "%.0f%% %@", shownPercent($0), percentWord) } ?? "old"
            return ("\(figure) · \(agoShort(since)) old", .secondaryLabelColor, false)
        }
        if reset { return ("reset", .secondaryLabelColor, false) }
        if let h = s.headline { return (String(format: "%.0f%% %@", shownPercent(h), percentWord), Brand.usage(h), true) }
        return ("no data", .secondaryLabelColor, false)
    }
    init(_ st: ProviderStatus, sharers: [String] = []) {
        status = st
        self.sharers = sharers
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 28))
        link = st.link
        toolTip = [st.link.map { $0.isFileURL ? "Open \(st.name)" : "Open \($0.host ?? "usage page")" }, st.account.map { "Signed in as \($0)" }].compactMap { $0 }.joined(separator: "\n").nilIfEmpty
        setAccessibilityElement(true)
        setAccessibilityRole(st.link == nil ? .staticText : .button)
        setAccessibilityLabel([([st.name] + sharers).joined(separator: " and "), st.plan, Self.state(st).text.replacingOccurrences(of: "%", with: " percent")].compactMap { $0 }.joined(separator: ", "))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        if showsHighlight {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        if let m = Brand.mark(status.short, color: Brand.color(status.short), size: 15) {
            m.draw(in: NSRect(x: rowInset, y: 6, width: 15, height: 15), from: .zero, operation: .sourceOver, fraction: 1)
        } else {
            Brand.color(status.short).setFill()
            NSBezierPath(ovalIn: NSRect(x: rowInset + 3, y: 10, width: 8, height: 8)).fill()
        }
        let name = NSAttributedString(string: ([status.name] + sharers).joined(separator: " · "), attributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        name.draw(at: NSPoint(x: rowInset + 21, y: 6))
        let x = rowInset + 21 + name.size().width + 7
        let small = NSFont.systemFont(ofSize: 11)
        func text(_ t: String, _ c: NSColor, _ f: NSFont = small) -> NSAttributedString { NSAttributedString(string: t, attributes: [.font: f, .foregroundColor: c]) }
        let st = Self.state(status)
        let right = text(st.text, st.color, st.figure ? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium) : st.color == .secondaryLabelColor ? small : NSFont.systemFont(ofSize: 11, weight: .medium))
        let rightX = menuWidth - rowInset - right.size().width
        right.draw(at: NSPoint(x: rightX, y: 7))
        if let plan = status.plan {
            let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
            let p = NSAttributedString(string: plan, attributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para])
            p.draw(in: NSRect(x: x, y: 7, width: max(0, rightX - 8 - x), height: 15))
        }
    }
}

final class UsageRowView: NSView {
    let usage: UsageWindow
    /// An on-demand cap that isn't in play: the included allowance still has room, so it's drawn calmly.
    let quiet: Bool
    init(_ w: UsageWindow, quiet: Bool = false) {
        usage = w
        self.quiet = quiet
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 24))
        var tip: [String] = []
        // A label too long for its column is cut short when drawn; the tooltip has it whole.
        if NSAttributedString(string: w.label, attributes: [.font: NSFont.systemFont(ofSize: 12)]).size().width > 112 { tip.append(w.label) }
        if let g = w.group { tip.append("For \(g)") }
        if let r = w.resetsAt { tip.append("Resets \(absolute(r))") }
        if w.assumedReset { tip.append("Its reset time has passed since this reading; the next refresh brings the new figure") }
        if let e = w.elapsed(), w.kind != .spend {
            tip.append(String(format: "%.0f%% used with %.0f%% of the window gone", w.usedPercent, e * 100))
            if let out = w.projectedRunOut() { tip.append("At this rate it runs out \(absolute(out)), before it resets") }
            else if e >= 0.1 { tip.append("At this rate it lasts until it resets") }
        }
        if let m = w.money { tip.append("\(dollars(m.used, m.symbol)) spent of a \(dollars(m.cap, m.symbol)) cap") }
        toolTip = tip.joined(separator: "\n").nilIfEmpty
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        let figure = w.assumedReset ? "reset" : String(format: "%.0f percent %@", shownPercent(w.usedPercent), percentWord)
        let pace = w.projectedRunOut().map { ", at this rate runs out \(absolute($0))" } ?? ""
        setAccessibilityLabel("\(w.label): \(figure)" + (w.resetsAt.map { ", resets \(absolute($0))" } ?? "") + pace + (w.money.map { ", \(dollars($0.used, $0.symbol)) of \(dollars($0.cap, $0.symbol))" } ?? ""))
    }
    required init?(coder: NSCoder) { fatalError() }

    static func dollarText(_ m: UsageWindow.Money, compact: Bool) -> String {
        guard compact else { return "\(dollars(m.used, m.symbol)) / \(dollars(m.cap, m.symbol))" }
        func k(_ v: Double) -> String { v >= 1000 ? m.symbol + String(format: "%.1fk", v / 1000).replacingOccurrences(of: ".0k", with: "k") : dollars(v, m.symbol) }
        return "\(k(m.used))/\(k(m.cap))"
    }
    static func resetText(_ d: Date) -> String { d.timeIntervalSinceNow < 60 ? "↻ resetting…" : "↻ " + relative(d) }

    override func draw(_ dirtyRect: NSRect) {
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
        let num: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]

        // Columns: label | bar | percentage (right-aligned) | reset (right-aligned). Fixed, so nothing collides.
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        var labelAttrs = label; labelAttrs[.paragraphStyle] = para
        (usage.label as NSString).draw(in: NSRect(x: rowInset + 21, y: 4, width: 112, height: 16), withAttributes: labelAttrs)

        let barRect = NSRect(x: rowInset + 139, y: 9, width: 90, height: 6)
        (showRemaining && usage.isFull ? NSColor.systemRed.withAlphaComponent(0.3) : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 3, yRadius: 3).fill()
        let pct = max(0, min(100, usage.usedPercent))
        let shown = shownPercent(pct)
        var fill = barRect; fill.size.width = max(shown > 0 ? 6 : 0, barRect.width * CGFloat(shown / 100))
        if fill.width > 0 {
            (quiet ? NSColor.secondaryLabelColor.withAlphaComponent(0.5) : Brand.usage(pct)).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
        }
        // Pace marker: how much of the window's time has gone (or, counting down, how much is left). A bar past
        // the marker is using the allowance faster than the week is passing.
        if let e = usage.elapsed(), usage.kind != .spend, e > 0.02, e < 0.98 {
            let at = barRect.minX + barRect.width * CGFloat(showRemaining ? 1 - e : e)
            NSColor.labelColor.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: NSRect(x: at - 0.75, y: barRect.minY - 2.5, width: 1.5, height: barRect.height + 5), xRadius: 0.75, yRadius: 0.75).fill()
        }

        var numAttrs = num
        if quiet { numAttrs[.foregroundColor] = NSColor.secondaryLabelColor }
        else if pct >= 90 { numAttrs[.foregroundColor] = NSColor.systemRed } else if pct >= 75 { numAttrs[.foregroundColor] = warningOrange }
        let pctStr = NSAttributedString(string: String(format: "%.0f%%", shown), attributes: numAttrs)
        pctStr.draw(at: NSPoint(x: rowInset + 276 - pctStr.size().width, y: 4))

        // The right-hand column: dollars for a spend cap, else when it resets. Large amounts get shorter until they
        // fit beside the percentage ("$1234 / $5000", then "$1.2k/$5k").
        let room = menuWidth - rowInset - (rowInset + 276) - 6
        let sides: [String] = usage.money.map { [Self.dollarText($0, compact: false), Self.dollarText($0, compact: true)] }
            ?? [usage.assumedReset ? "reset" : usage.resetsAt.map(Self.resetText)].compactMap { $0 }
        if let side = sides.first(where: { NSAttributedString(string: $0, attributes: dim).size().width <= room }) ?? sides.last {
            let t = NSAttributedString(string: side, attributes: dim)
            t.draw(at: NSPoint(x: menuWidth - rowInset - min(t.size().width, room), y: 5))
        }
    }
}

/// Under an allowance: how high it got in each of its last few periods, as small bars (the current period, so far,
/// drawn hollow at the end), and what it usually reaches. Lined up with the usage rows' columns. Before any period
/// has finished, it says when the first will show, so it's clear the history is being kept.
final class HistoryRowView: NSView {
    static let shownPeriods = 6
    let past: [UsageHistory.Period]
    let current: UsageHistory.Period?
    let unit: String
    var average: Double { past.map(\.peak).reduce(0, +) / Double(max(1, past.count)) }

    /// nil when nothing has been recorded. (A factory: an NSView init that returns nil crashes when AppKit tears
    /// down the half-made view.)
    static func make(_ series: UsageHistory.Series?, at now: Date = Date()) -> HistoryRowView? {
        let (p, c) = UsageHistory.split(series, at: now)
        // Nothing finished and nothing used yet: an unused allowance's reset time can slide (Antigravity's is always
        // a week away until it's used), so "shown from" would keep moving.
        if p.isEmpty && (c?.peak ?? 0) <= 0 { return nil }
        return HistoryRowView(series, past: p, current: c)
    }
    private init(_ series: UsageHistory.Series?, past p: [UsageHistory.Period], current c: UsageHistory.Period?) {
        past = Array(p.suffix(Self.shownPeriods)); current = c
        unit = UsageHistory.unit(series?.windowSeconds)
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 24))
        let df = DateFormatter(); df.setLocalizedDateFormatFromTemplate(unit == "month" ? "MMMd" : "EEEMMMd")
        firstShows = past.isEmpty ? current.map { df.string(from: $0.end) } : nil
        var tip: [String]
        if let first = firstShows {
            tip = ["Leeway keeps how high this allowance gets each \(unit) on this Mac.",
                   "The first \(unit) shows here once it resets, on \(first)."]
        } else {
            tip = ["How high it got each \(unit), up to when it reset:"]
            tip += past.map { p in "\(unit.capitalized) to \(df.string(from: p.end)): \(String(format: "%.0f%%", p.peak)) used"
                + (p.end.timeIntervalSince(p.lastSeen) > (series?.windowSeconds ?? 86400) * 0.15 ? " (last seen \(df.string(from: p.lastSeen)))" : "")
                + (p.fromLogs ? " · from Codex's logs" : "") }
            if past.contains(where: \.fromLogs) { tip.append("Weeks from Codex's logs show its figure at the last Codex session that week, so they can be low.") }
        }
        if let c = current { tip.append("This \(unit) so far: \(String(format: "%.0f%%", c.peak)) used") }
        toolTip = tip.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(firstShows != nil ? "\(label): \(summary)"
            : "\(label): \(summary). " + past.map { String(format: "%.0f percent", $0.peak) }.joined(separator: ", "))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Before any period has finished: the date the current one resets, when the first will show.
    private(set) var firstShows: String?
    var label: String { past.isEmpty ? "Past \(unit)s" : past.count == 1 ? "Last \(unit)" : "Past \(past.count) \(unit)s" }
    var summary: String {
        if let first = firstShows { return "shown from \(first)" }
        let a = average
        // One period isn't a habit: say what it reached, not what it usually reaches.
        if past.count == 1 { return showRemaining ? String(format: "had %.0f%% left", max(0, 100 - a)) : String(format: "reached %.0f%%", a) }
        return showRemaining ? String(format: "usually %.0f%% left", max(0, 100 - a)) : String(format: "usually reaches %.0f%%", a)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
        (label as NSString).draw(at: NSPoint(x: rowInset + 21, y: 5), withAttributes: dim)
        // One small vertical bar per period in the usage bar's column, each in a full-height track so its height
        // reads as a share of 100%. This period so far is last, hollow. Show Remaining flips them like the bars.
        let area = NSRect(x: rowInset + 139, y: 3, width: 90, height: 18)
        if firstShows != nil { (summary as NSString).draw(at: NSPoint(x: area.minX, y: 5), withAttributes: dim); return }   // nothing to compare yet
        let slots = Self.shownPeriods + 1, gap: CGFloat = 5
        let bw = (area.width - gap * CGFloat(slots - 1)) / CGFloat(slots)
        let all: [(UsageHistory.Period, Bool)] = past.map { ($0, false) } + (current.map { [($0, true)] } ?? [])
        let start = slots - all.count
        for (i, (p, now)) in all.enumerated() {
            let x = area.minX + CGFloat(start + i) * (bw + gap)
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: area.minY, width: bw, height: area.height), xRadius: 2, yRadius: 2).fill()
            let v = shownPercent(max(0, min(100, p.peak)))
            let r = NSRect(x: x, y: area.minY, width: bw, height: max(2, area.height * CGFloat(v / 100)))
            let path = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
            if now {
                Brand.usage(p.peak).setStroke(); path.lineWidth = 1
                NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 1.5, yRadius: 1.5).stroke()
            } else { Brand.usage(p.peak).setFill(); path.fill() }
        }
        let t = NSAttributedString(string: summary, attributes: dim)
        t.draw(at: NSPoint(x: menuWidth - rowInset - t.size().width, y: 5))
    }
}

/// One provider's rows in the dropdown: header, a row per window (with its history under an allowance, once
/// Leeway has recorded it), then any warning and note. Shared with the README preview renderer so the
/// picture can't drift from the menu.
/// The allowances whose history shows: the tool-wide ones; with only per-model ones (Gemini), the most-used one.
func historyLabels(_ s: ProviderStatus) -> [String] {
    let wide = s.windows.filter { $0.headline && !$0.scoped }
    return wide.isEmpty ? s.headlineWindows.max { $0.usedPercent < $1.usedPercent }.map { [$0.label] } ?? [] : wide.map(\.label)
}

/// Where each tool sells usage beyond its plan: Claude's extra usage, Codex credits, Grok's on-demand use and
/// Grok Bot's (Cursor's) on-demand settings. Tools that don't sell it have no entry.
let buyMorePage: [String: URL] = [
    "Claude": URL(string: "https://claude.ai/settings/usage")!,
    "Codex": URL(string: "https://chatgpt.com/codex/settings/usage")!,
    "Grok": URL(string: "https://grok.com/?_s=usage")!,
    "Grok Bot": URL(string: "https://cursor.com/dashboard")!,
]

/// The tools that get a section of their own, each with any tools that share its allowance. A tool sharing another's
/// is folded into that one's section while the other has working figures; otherwise it keeps its own.
func sections(_ statuses: [ProviderStatus]) -> [(status: ProviderStatus, sharers: [String])] {
    func folded(_ s: ProviderStatus) -> Bool {
        guard let p = s.sharedWith else { return false }
        return statuses.contains { $0.name == p && $0.missing == nil && $0.error == nil && !$0.windows.isEmpty }
    }
    return statuses.filter { !folded($0) }.map { s in (s, statuses.filter { $0.sharedWith == s.name && folded($0) }.map(\.name)) }
}

/// Whether any of these tools is recording history but has no finished week to show yet: the menu then says once,
/// at the bottom, when past weeks appear, rather than a row under each tool.
func historyAwaited(_ statuses: [ProviderStatus], history: UsageHistory.Store) -> Bool {
    statuses.contains { s in historyLabels(s).contains { HistoryRowView.make(history[UsageHistory.key(s.name, $0)])?.firstShows != nil } }
}

/// `firstWeekRows`: also the "shown from" row under an allowance with no finished week yet (normally left to the
/// single line from `historyAwaited`).
func providerRows(_ s: ProviderStatus, history: UsageHistory.Store = [:], firstWeekRows: Bool = false, sharers: [String] = []) -> [NSView] {
    var rows: [NSView] = [HeaderRowView(s, sharers: sharers)]
    let capInReserve = s.availability == .available
    let withHistory = historyLabels(s)
    for w in s.windows {
        rows.append(UsageRowView(w, quiet: w.kind == .spend && capInReserve))
        // Running out well before the reset, at the pace so far: said in the row, not only on hover. Only on
        // current figures, since an old reading's pace says nothing about now.
        if s.error == nil, !s.uncertain(), let out = w.runOutWarning() {
            rows.append(NoteRowView("At this pace, full in \(relative(out)) (\(absolute(out)))", color: warningOrange, maxLines: 1))
        }
        if withHistory.contains(w.label), let h = HistoryRowView.make(history[UsageHistory.key(s.name, w.label)]),
           firstWeekRows || h.firstShows == nil { rows.append(h) }
        // Which models share the limits just shown, once, after the group's last row.
        if let g = w.group, let models = s.groupModels[g], s.windows.last(where: { $0.group == g })?.label == w.label {
            let row = NoteRowView("Models: " + compactModelList(models), maxLines: 2)
            row.toolTip = "\(g) share these limits:\n" + models.joined(separator: "\n")
            rows.append(row)
        }
    }
    if capInReserve, s.windows.contains(where: { $0.kind == .spend && $0.isFull }) {
        let back = s.headlineWindows.compactMap(\.resetsAt).max().map { " until it resets in \(relative($0))" } ?? ""
        rows.append(NoteRowView("On-demand cap is used up. Included usage still has room; once that runs out, \(s.name) stops\(back).", maxLines: 2))
    }
    // Full, with nothing bought to carry on with: where to buy more, for tools that sell it.
    if case .blocked = s.availability, s.error == nil, let buy = buyMorePage[s.name] {
        rows.append(NoteRowView("Need it sooner? Buy more usage at \(buy.host ?? "its usage page") ›", link: buy, maxLines: 1))
    }
    let lines = s.windows.isEmpty ? 4 : 2   // a setup instruction is worth its full length
    if let e = s.error { rows.append(NoteRowView(e, color: warningOrange, link: s.link, maxLines: lines)) }
    if let n = s.note { rows.append(NoteRowView(n, link: s.link, maxLines: lines)) }
    return rows
}

final class NoteRowView: LinkRowView {
    let text: NSAttributedString
    let textRect: NSRect
    init(_ note: String, color: NSColor = .secondaryLabelColor, link: URL? = nil, maxLines: Int = 0) {
        let font = NSFont.systemFont(ofSize: 11)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byWordWrapping
        text = NSAttributedString(string: note, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
        let width = menuWidth - rowInset * 2 - 21
        // Measured with a layout manager, as drawing lays it out: boundingRect can count a line fewer when a long
        // unbreakable word (a path, an environment variable) wraps, and the last line was then cut off.
        let storage = NSTextStorage(attributedString: text), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: 1000)); container.lineFragmentPadding = 0
        layout.addTextContainer(container); storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let full = ceil(layout.usedRect(for: container).height)
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let h = maxLines > 0 ? min(full, lineH * CGFloat(maxLines) + 2) : full
        // A couple of points of slack: text that exactly fills its box can lose its last line to rounding.
        textRect = NSRect(x: rowInset + 21, y: 2, width: width, height: h + 5)
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: h + 8))
        self.link = link
        if h < full { toolTip = note }
        setAccessibilityElement(true)
        setAccessibilityRole(link == nil ? .staticText : .link)
        setAccessibilityLabel(note)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        if showsHighlight {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        text.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
    }
}

// MARK: - Menu bar title

/// What sits in the menu bar: a mini bar chart with one bar per tool, filled like the dropdown's bars (used, or left
/// with Show Remaining), then the tool to use next ("✱ 20% used"). In full mode, every tool's mark and figure instead. The point is what you can
/// act on: which tools have room, and the best one, rather than the one that's already exhausted.
/// Settings › Menu Bar Shows, when the menu bar shows one figure: the tool to use next, the fullest one, the
/// average of all of them, or one tool you choose (by its id, as agents see it).
enum MenuBarPick: Equatable {
    case next, fullest, average, tool(String)
    static let key = "menuBarShows"
    static var current: MenuBarPick {
        let v = UserDefaults.standard.string(forKey: key) ?? "next"
        switch v {
        case "fullest": return .fullest
        case "average": return .average
        default: return v.hasPrefix("tool:") ? .tool(String(v.dropFirst(5))) : .next
        }
    }
    var stored: String {
        switch self { case .next: return "next"; case .fullest: return "fullest"; case .average: return "average"; case .tool(let id): return "tool:" + id }
    }
}

enum MenuBarTitle {
    static func barColor(_ used: Double) -> NSColor { used >= 90 ? .systemRed : used >= 75 ? .systemOrange : .labelColor }

    static func bars(_ statuses: [ProviderStatus]) -> NSImage {
        let used = statuses.compactMap(\.headline)
        guard !used.isEmpty else {
            return NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Leeway") ?? NSImage()
        }
        let w: CGFloat = 3, gap: CGFloat = 2, h: CGFloat = 14
        let size = NSSize(width: CGFloat(used.count) * w + CGFloat(used.count - 1) * gap, height: h)
        // Colours resolve when drawn, so the image follows the menu bar's light or dark appearance.
        return NSImage(size: size, flipped: false) { _ in
            for (i, u) in used.enumerated() {
                let x = CGFloat(i) * (w + gap)
                let track = NSRect(x: x, y: 0, width: w, height: h)
                // Counting down, a full tool has no fill at all; tint its track so it still reads as red.
                (showRemaining && u >= 99.5 ? NSColor.systemRed.withAlphaComponent(0.45) : NSColor.labelColor.withAlphaComponent(0.22)).setFill()
                NSBezierPath(roundedRect: track, xRadius: 1, yRadius: 1).fill()
                // Filled the same way as the dropdown's bars: by what's used, or by what's left with Show Remaining.
                let fill = shownPercent(max(0, min(100, u))) / 100
                if fill > 0 {
                    barColor(u).setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: w, height: max(2, h * fill)), xRadius: 1, yRadius: 1).fill()
                }
            }
            return true
        }
    }

    /// `reason` says, for the hover text, which tool the single figure is and why it was chosen.
    static func make(_ statuses: [ProviderStatus], compact: Bool, pick: MenuBarPick = .next) -> (image: NSImage, text: NSAttributedString, reason: String) {
        let live = statuses.filter { $0.missing == nil }
        let withFigures = live.filter { $0.headline != nil }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let small = NSFont.systemFont(ofSize: 10, weight: .regular)
        let title = NSMutableAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)])
        func mark(_ s: ProviderStatus) {
            if let m = Brand.mark(s.short, color: .labelColor, size: 11) {
                let att = NSTextAttachment(); att.image = m
                att.bounds = NSRect(x: 0, y: -1.5, width: 11, height: 11)
                title.append(NSAttributedString(attachment: att))
                title.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 4)]))
            } else {
                title.append(NSAttributedString(string: s.short + " ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            }
        }
        var reason = "Every tool's figure"
        if compact {
            // The tool to use next: one that can take work now, free before paid, then the most room. Shown in the
            // same terms as its row in the dropdown (used, or left with Show Remaining), so the two never disagree.
            // A tool whose sign-in has expired or that keeps failing can't be relied on, whatever its last figures say.
            // Figures that can't be relied on (a failed refresh, an old reading) rank below current ones.
            func rank(_ s: ProviderStatus) -> Int {
                if s.error != nil { return 6 }
                let a: Int
                switch s.availability { case .available: a = 0; case .paidOnly: a = 1; case .blocked: a = 2 }
                return a * 2 + (s.uncertain() ? 1 : 0)
            }
            let ordered = withFigures.sorted { (rank($0), $0.headline ?? 100) < (rank($1), $1.headline ?? 100) }
            let working = withFigures.filter { $0.error == nil }
            // For the average and the fullest, a tool sharing another's allowance counts once (with its partner there).
            let distinct = working.filter { s in !(s.sharedWith.map { p in working.contains { $0.name == p } } ?? false) }
            func figure(_ u: Double, old: Bool, extra: String = "") {
                title.append(NSAttributedString(string: String(format: "%.0f%%", shownPercent(u)), attributes: [.font: font, .foregroundColor: barColor(u)]))
                // Old figures say so, so the pick isn't taken as current.
                title.append(NSAttributedString(string: " " + extra + percentWord + (old ? " · old" : ""), attributes: [.font: small, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.7)]))
            }
            /// One tool's figure; `allFull`: it's the next tool to use and it's blocked, so every tool is.
            func one(_ s: ProviderStatus, allFull: Bool) {
                guard let u = s.headline else { return }
                mark(s)
                if s.error != nil {
                    title.append(NSAttributedString(string: "needs attention", attributes: [.font: font, .foregroundColor: warningOrange]))
                } else if case .blocked(let until) = s.availability {
                    // Full: say when it's back instead of a useless 100% (with every tool full, the first one back).
                    let back = allFull ? (working.compactMap(\.blockedUntil).min() ?? until) : until
                    title.append(NSAttributedString(string: back.map(backIn) ?? (allFull ? "all full" : "full"), attributes: [.font: font, .foregroundColor: NSColor.systemRed]))
                } else {
                    figure(u, old: s.uncertain())
                }
            }
            let chosen = { () -> ProviderStatus? in
                if case .tool(let id) = pick { return withFigures.first { UsageExport.id($0.name) == id } }
                return nil
            }()
            switch pick {
            case .average where !distinct.isEmpty:
                // One figure for everything: the mean of each allowance's headline. A full tool would vanish into it,
                // so it's named alongside.
                let avg = distinct.compactMap(\.headline).reduce(0, +) / Double(distinct.count)
                // "old" only when every figure is: one tool's old reading (Muse's, say) doesn't make the average old.
                figure(avg, old: distinct.allSatisfy { $0.uncertain() }, extra: "avg ")
                let full = distinct.filter { if case .blocked = $0.availability { return true }; return false }
                if !full.isEmpty {
                    title.append(NSAttributedString(string: " · \(full.count) full", attributes: [.font: small, .foregroundColor: NSColor.systemRed]))
                }
                reason = "Average of \(distinct.count) " + (distinct.count == working.count ? "tools' figures" : "allowances (Grok and Grok Bot share one)") + (full.isEmpty ? "" : "; full: " + full.map(\.name).joined(separator: ", "))
            case .fullest where !distinct.isEmpty:
                let f = distinct.max { ($0.headline ?? 0) < ($1.headline ?? 0) }!
                one(f, allFull: false)
                reason = "\(f.name), the tool closest to its limit"
            case .tool where chosen != nil:
                one(chosen!, allFull: false)
                reason = "\(chosen!.name), as chosen in Settings › Menu Bar Shows"
            default:
                if let best = ordered.first {
                    one(best, allFull: true)
                    reason = "\(best.name), the tool to use next (the most room left)"
                    if case .tool(let id) = pick { reason += "; \(allProviders.first { UsageExport.id($0.name) == id }?.name ?? "the chosen tool") has no figures yet" }
                }
            }
        } else {
            // One word for the whole row, up front, so bare numbers can't be read the wrong way round.
            if !withFigures.isEmpty {
                title.append(NSAttributedString(string: percentWord + " ", attributes: [.font: small, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.7)]))
            }
            for (i, s) in withFigures.enumerated() {
                if i > 0 { title.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
                mark(s)
                title.append(NSAttributedString(string: String(format: "%.0f", shownPercent(s.headline!)), attributes: [.font: font, .foregroundColor: barColor(s.headline!)]))
            }
        }
        if live.contains(where: { $0.error != nil }) {
            title.append(NSAttributedString(string: " !", attributes: [.font: font, .foregroundColor: warningOrange]))
        }
        return (bars(withFigures), title, reason)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var providers: [Provider] { ToolChoice.onProviders }
    var statuses: [ProviderStatus] = []
    var lastUpdate: Date?
    var refreshing = false
    var timer: Timer?
    var backoffUntil: [String: Date] = [:]     // provider short -> don't refetch before this
    let network = NWPathMonitor()
    var online = true
    /// Alerts compare one live refresh with the last; the figures saved before a restart don't count, or every
    /// change while Leeway was closed would alert at launch.
    var hadLiveRefresh = false
    /// Each allowance's peak per period, recorded after every live refresh (unless turned off), saved on this Mac only.
    var history: UsageHistory.Store = [:]
    let historyQueue = DispatchQueue(label: "leeway.history")

    func applicationDidFinishLaunching(_ n: Notification) {
        item.autosaveName = statusAutosaveName
        item.button?.image = NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Leeway")
        item.button?.imagePosition = .imageLeading
        item.button?.title = "…"
        menu.delegate = self
        item.menu = menu
        UNUserNotificationCenter.current().delegate = self
        // Start from the last saved figures, so a restart never blanks the menu and a rate limit on the first
        // fetch keeps showing them (marked stale) instead of an error.
        statuses = UsageExport.load().filter { ToolChoice.isOn($0.name) }
        if UsageHistory.enabled { history = UsageHistory.load(); backfillCodexHistory() }
        if !statuses.isEmpty { updateTitle() }
        rebuildMenu()
        // Offline, every tool would fail on its own row; say it once, and refresh as soon as the network is back
        // (after waking on a train, say) rather than on the next five-minute tick. Started before the first refresh,
        // which waits for the first answer (it comes within milliseconds), so starting offline isn't a row of errors.
        var firstPath = true
        network.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self = self else { return }
                if firstPath { firstPath = false; self.online = up; self.rebuildMenu(); self.firstRefresh(); return }
                guard up != self.online else { return }
                self.online = up
                self.rebuildMenu()
                if up { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh() } }
            }
        }
        network.start(queue: .global(qos: .utility))
        // In case the monitor never answers.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if firstPath { firstPath = false; self.firstRefresh() } }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 60
        // After sleep the figures can be hours old; refresh once the network is back.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self?.refresh() }
        }
    }

    /// The first refresh after launch. On a first run, says what the keychain prompt is before macOS shows it.
    func firstRefresh() {
        guard !UserDefaults.standard.bool(forKey: "setupShown"), !UserDefaults.standard.bool(forKey: "keychainExplained") else { refresh(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let claude = ClaudeProvider.hasKeychainItem
            DispatchQueue.main.async {
                if claude {
                    UserDefaults.standard.set(true, forKey: "keychainExplained")
                    let a = NSAlert()
                    a.messageText = "macOS will ask about Claude Code's sign-in"
                    a.informativeText = "Leeway reads Claude Code's sign-in from your keychain to ask Anthropic for its usage. macOS will ask whether \u{201C}security\u{201D} may use \u{201C}Claude Code-credentials\u{201D}: choose Always Allow so it doesn't ask every few minutes. The sign-in only ever goes to Anthropic."
                    a.addButton(withTitle: "Continue")
                    NSApp.activate(ignoringOtherApps: true)
                    a.runModal()
                }
                self.refresh(manual: true)
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if let t = lastUpdate, Date().timeIntervalSince(t) < 60 { return }
        refresh()
    }

    @objc func refreshNow() { refresh(manual: true) }

    /// `manual`: the user asked (or it's the first refresh), so a keychain prompt gets time to be answered.
    func refresh(manual: Bool = false) {
        guard !refreshing, online else { return }
        refreshing = true
        keychainTimeout = manual || lastUpdate == nil ? 300 : 20
        forceSlowChecks = manual
        rebuildMenu()
        let provs = providers
        let previous = statuses
        let skip = Set(backoffUntil.filter { $0.value > Date() }.keys)
        DispatchQueue.global(qos: .utility).async {
            let group = DispatchGroup()
            var results = [ProviderStatus?](repeating: nil, count: provs.count)
            let lock = NSLock()
            for (i, p) in provs.enumerated() {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    // While a provider is backing off after a 429, reuse what we last showed.
                    let r = skip.contains(p.short) ? (previous.first { $0.short == p.short } ?? p.fetch()) : p.fetch()
                    lock.lock(); results[i] = r; lock.unlock()
                    group.leave()
                }
            }
            group.wait()
            DispatchQueue.main.async {
                // A tool turned off while this refresh was under way stays off.
                self.statuses = ProviderStatus.linkShared(results.compactMap { $0 }.filter { ToolChoice.isOn($0.name) }.map { self.merge($0) })
                self.lastUpdate = Date()
                if self.hadLiveRefresh { self.postAlerts(previous: previous, current: self.statuses) }
                self.hadLiveRefresh = true
                let snapshot = self.statuses
                DispatchQueue.global(qos: .utility).async { UsageExport.writeSnapshot(snapshot) }
                if UsageHistory.enabled {
                    self.history = UsageHistory.record(snapshot, into: self.history)
                    let h = self.history
                    self.historyQueue.async { UsageHistory.save(h) }
                }
                self.refreshing = false
                self.updateTitle()
                self.rebuildMenu()
                if !UserDefaults.standard.bool(forKey: "setupShown") {
                    UserDefaults.standard.set(true, forKey: "setupShown")
                    self.showSetup()
                }
            }
        }
    }

    /// A failed refresh keeps the previous numbers on screen (marked stale) instead of blanking the row,
    /// and a 429 puts that provider on a 15-minute backoff so we stop making it worse.
    func merge(_ fresh: ProviderStatus) -> ProviderStatus {
        // Back off after a 429 whether or not there's anything to show meanwhile.
        // Only a real fetch starts a backoff: while backing off, refresh reuses the last status, and re-arming on
        // that reused 429 would keep a tool that never showed figures from being asked again until a restart.
        if let err = fresh.error, err.contains("HTTP 429"), (backoffUntil[fresh.short] ?? .distantPast) < Date() {
            backoffUntil[fresh.short] = Date().addingTimeInterval(15 * 60)
        }
        return ProviderStatus.merged(fresh, over: statuses.first(where: { $0.short == fresh.short }))
    }

    /// Errors that won't clear by themselves, as opposed to a network blip, rate limit or server error.
    static func needsUser(_ err: String) -> Bool {
        let e = err.lowercased()
        return ["sign-in", "sign in", "expired", "re-authenticate", "http 401", "http 403", "log in"].contains { e.contains($0) }
    }

    func updateTitle() {
        let t = MenuBarTitle.make(statuses, compact: compact, pick: MenuBarPick.current)
        item.button?.image = t.image
        item.button?.imagePosition = .imageLeading
        item.button?.attributedTitle = t.text
        // Spoken and hover text say what each header says: full, paying, stale, needs attention, or the figure.
        let each = statuses.filter { $0.missing == nil }.map { "\($0.name): \(HeaderRowView.state($0).text)" }
        item.button?.setAccessibilityLabel("Leeway. " + each.joined(separator: ", ").replacingOccurrences(of: "%", with: " percent"))
        item.button?.toolTip = (["Menu bar: " + t.reason] + each).joined(separator: "\n")

        logPlacement()
    }

    /// Writes where macOS put the status item to ~/Library/Logs/Leeway.log, for diagnosing a hidden item.
    var lastPlacement = ""
    func logPlacement() {
        let sig = "\(item.isVisible)|\(item.button?.window?.frame ?? .zero)|\(item.button?.window?.occlusionState.contains(.visible) ?? false)|\(NSScreen.screens.map(\.frame))"
        guard sig != lastPlacement else { return }
        lastPlacement = sig
        var lines = ["\(Date()) visible=\(item.isVisible) length=\(item.length) titleWidth=\(item.button?.attributedTitle.size().width ?? -1) agent=\(launchedByAgent) xpc=\(ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? "-")"]
        if let w = item.button?.window {
            lines.append("  item window frame=\(w.frame) onScreen=\(w.screen?.localizedName ?? "none") occluded=\(!w.occlusionState.contains(.visible))")
        } else { lines.append("  item has no window") }
        for sc in NSScreen.screens {
            var l = "  screen \(sc.localizedName) frame=\(sc.frame)"
            if #available(macOS 12.0, *) {
                l += " notchLeft=\(sc.auxiliaryTopLeftArea.map { "\($0)" } ?? "-") notchRight=\(sc.auxiliaryTopRightArea.map { "\($0)" } ?? "-")"
            }
            lines.append(l)
        }
        appendLog(lines.joined(separator: "\n") + "\n")
    }

    /// Appends to ~/Library/Logs/Leeway.log. Diagnostics must never take the app down: only the throwing
    /// FileHandle APIs are used (the legacy ones raise ObjC exceptions Swift can't catch — that crashed us once),
    /// every failure is swallowed, and the file is trimmed when it passes ~256 KB.
    func appendLog(_ text: String) {
        let path = home("Library/Logs/Leeway.log")
        let fm = FileManager.default
        guard let data = text.data(using: .utf8) else { return }
        do {
            if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 256 * 1024,
               let old = fm.contents(atPath: path) {
                try old.suffix(64 * 1024).write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            if !fm.fileExists(atPath: path) { try data.write(to: URL(fileURLWithPath: path), options: .atomic); return }
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: data)
        } catch {
            // Logging is best-effort.
        }
    }

    func rebuildMenu() {
        menu.removeAllItems()
        if statuses.isEmpty {
            menu.addItem(withTitle: refreshing ? "Loading usage…" : "No data yet", action: nil, keyEquivalent: "")
        }
        let missing = statuses.filter { $0.missing != nil }
        if !statuses.isEmpty && missing.count == statuses.count {
            let mi = NSMenuItem(); mi.view = NoteRowView("None of the supported AI tools are set up on this Mac yet. Settings › Setup Check shows what Leeway looks for."); menu.addItem(mi)
            menu.addItem(.separator())
        }
        // Providers with figures first, then the ones still waiting on something, kept to a line or two each.
        let shown = statuses.filter { $0.missing == nil }
        for (s, sharers) in sections(shown.filter({ !$0.windows.isEmpty }) + shown.filter({ $0.windows.isEmpty })) {
            for v in providerRows(s, history: UsageHistory.enabled ? history : [:], sharers: sharers) {
                let mi = NSMenuItem(); mi.view = v
                // A row that opens something takes an action, so the arrow keys can reach it and Return opens it.
                if let link = (v as? LinkRowView)?.link { mi.action = #selector(openLink); mi.target = self; mi.representedObject = link }
                menu.addItem(mi)
            }
            menu.addItem(.separator())
        }

        if UsageHistory.enabled, historyAwaited(shown, history: history) {
            let mi = NSMenuItem(); mi.view = NoteRowView("Past weeks appear under each tool after its weekly reset."); menu.addItem(mi)
            menu.addItem(.separator())
        }
        // Offline there's nothing to refresh: disabled, and it says why.
        let r = NSMenuItem(title: "Refresh Now", action: online ? #selector(refreshNow) : nil, keyEquivalent: "r")
        r.target = self
        if !online {
            let mi = NSMenuItem(); mi.view = NoteRowView("Offline. Showing figures from \(lastUpdate.map(agoText) ?? "the last check"); Leeway refreshes when the network is back.", color: warningOrange); menu.addItem(mi)
        }
        let when = !online ? "offline" : refreshing ? "refreshing…" : (lastUpdate.map { "checked \(agoText($0))" } ?? "")
        let rt = NSMutableAttributedString(string: "Refresh Now", attributes: [.font: NSFont.menuFont(ofSize: 0)])
        if !when.isEmpty { rt.append(NSAttributedString(string: "   " + when, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])) }
        r.attributedTitle = rt
        menu.addItem(r)

        let settings = NSMenu(title: "Settings")
        let tools = NSMenu(title: "Tools")
        for p in allProviders {
            let i = NSMenuItem(title: p.name, action: #selector(toggleTool(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = p.name; i.state = ToolChoice.isOn(p.name) ? .on : .off
            i.toolTip = "Untick to stop checking \(p.name): Leeway won't read its sign-in or ask its service, and won't show it or offer it to agents"
            tools.addItem(i)
        }
        let ti = NSMenuItem(title: "Tools", action: nil, keyEquivalent: ""); ti.submenu = tools
        ti.toolTip = "Choose which AI tools Leeway checks"
        settings.addItem(ti)
        settings.addItem(.separator())
        func toggle(_ title: String, _ sel: Selector, _ on: Bool, _ tip: String) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off; i.toolTip = tip
            settings.addItem(i)
        }
        toggle("Launch at Login", #selector(toggleLogin), LoginAgent.isEnabled, "Starts at login and relaunches automatically if it ever crashes")
        let shows = NSMenu(title: "Menu Bar Shows")
        let pick = MenuBarPick.current
        func option(_ title: String, _ value: String, _ on: Bool, _ tip: String) {
            let i = NSMenuItem(title: title, action: #selector(chooseMenuBar(_:)), keyEquivalent: ""); i.target = self
            i.representedObject = value; i.state = on ? .on : .off; i.toolTip = tip
            shows.addItem(i)
        }
        option("Next Tool to Use", "next", compact && pick == .next, "The tool with the most room that can take work now")
        option("Fullest Tool", "fullest", compact && pick == .fullest, "The tool closest to its limit")
        option("Average", "average", compact && pick == .average, "One figure: the average of every tool's, with any full tool counted alongside")
        option("Every Tool", "every", !compact, "Each tool's mark and figure; wider")
        shows.addItem(.separator())
        for p in ToolChoice.onProviders {
            let id = UsageExport.id(p.name)
            option(p.name, "tool:" + id, compact && pick == .tool(id), "Always \(p.name)'s figure")
        }
        let mbs = NSMenuItem(title: "Menu Bar Shows", action: nil, keyEquivalent: ""); mbs.submenu = shows
        mbs.toolTip = "What the figure in the menu bar is"
        settings.addItem(mbs)
        toggle("Show Remaining", #selector(toggleRemaining), showRemaining, "Show what's left instead of what's used, like the vendors' own usage screens")
        toggle("Usage History", #selector(toggleHistory), UsageHistory.enabled, "Keeps how high each allowance got each week (or day, or month) on this Mac, to show under it. Turning this off deletes it")
        toggle("Limit Alerts", #selector(toggleAlerts), limitAlerts, "Notifications on this Mac when a tool passes 90%, fills up, comes back, or starts spending on-demand money")
        toggle("Renew Expired Sign-ins", #selector(toggleRefresh), allowTokenRefresh, "Off: read-only. On: renews Claude Code, Codex and Gemini sign-ins when they expire and saves them back")
        settings.addItem(.separator())
        func action(_ title: String, _ sel: Selector, _ tip: String) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; i.toolTip = tip
            settings.addItem(i)
        }
        action("Connect AI Tools…", #selector(connectTools), "Let Grok Bot, Claude Code, Codex, Grok and other agents ask how much allowance is left")
        action(missing.isEmpty ? "Setup Check…" : "Setup Check… (\(missing.count) not set up)", #selector(showSetup),
               missing.isEmpty ? "What Leeway found on this Mac" : "Not set up: " + missing.map(\.name).joined(separator: ", "))
        action("Check for Updates…", #selector(checkForUpdates), "Asks GitHub for the latest release. Leeway never checks on its own.")
        let si = NSMenuItem(title: "Settings", action: nil, keyEquivalent: ""); si.submenu = settings
        menu.addItem(si)
        menu.addItem(.separator())
        let about = NSMenuItem(title: "About Leeway", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: "Quit Leeway", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: Limit alerts (opt-in, local notifications only)

    var limitAlerts: Bool { UserDefaults.standard.bool(forKey: "limitAlerts") }

    @objc func toggleAlerts() {
        let on = !limitAlerts
        UserDefaults.standard.set(on, forKey: "limitAlerts")
        rebuildMenu()
        guard on else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let status = s.authorizationStatus, banners = s.alertSetting
            DispatchQueue.main.async {
                switch status {
                case .notDetermined: self.askForAlerts()
                case .denied: self.alertsBlockedNotice()
                default: banners == .disabled ? self.alertsBlockedNotice(bannersOnly: true) : self.confirmAlerts()
                }
            }
        }
    }

    /// macOS asks a menu bar app as a notification banner in the top-right corner, not a dialog, and with a Focus
    /// on it lands silently in Notification Center. If there's no answer after a few seconds, say where to look.
    func askForAlerts() {
        let hint = DispatchWorkItem {
            let a = NSAlert()
            a.messageText = "Allow notifications for Leeway"
            a.informativeText = "macOS has put the request in the top-right corner of the screen. If it isn't there, click the clock to open Notification Center, find the Leeway request and choose Options › Allow. A Focus mode can hide it."
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: hint)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                hint.cancel()
                granted ? self.confirmAlerts() : self.alertsBlockedNotice()
            }
        }
    }

    /// One notification straight away, so turning alerts on proves they arrive.
    func confirmAlerts() {
        let c = UNMutableNotificationContent()
        c.title = "Limit alerts are on"
        c.body = "Leeway will tell you when a tool passes 90%, fills up, comes back, or starts spending on-demand money."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "leeway.enabled", content: c, trigger: nil))
    }

    func alertsBlockedNotice(bannersOnly: Bool = false) {
        let a = NSAlert()
        a.messageText = bannersOnly ? "Leeway's notifications are hidden" : "Notifications are off for Leeway"
        a.informativeText = bannersOnly
            ? "Leeway is allowed to notify you, but its alerts are set to not appear. Choose Banners or Alerts for Leeway in System Settings › Notifications."
            : "To get limit alerts, allow notifications for Leeway in System Settings › Notifications."
        a.addButton(withTitle: "Open System Settings"); a.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }

    /// Without this, macOS drops a notification when Leeway counts as the frontmost app (just after a menu click).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }

    /// Compares one refresh with the last and says what changed in ways worth interrupting for. Each threshold
    /// alerts once per allowance period, remembered across restarts.
    func postAlerts(previous: [ProviderStatus], current: [ProviderStatus]) {
        guard limitAlerts else { return }
        let center = UNUserNotificationCenter.current()
        for a in Self.alerts(previous: previous, current: current) {
            let c = UNMutableNotificationContent(); c.title = a.title; c.body = a.body; c.sound = .default
            center.add(UNNotificationRequest(identifier: "leeway.\(a.id)", content: c, trigger: nil))
        }
    }

    /// What changed between two refreshes that's worth a notification. A tool sharing another's allowance (Grok Bot
    /// on Grok's) gets no alerts of its own while that one is working: the one alert names both. `defaults` records
    /// the 90% alert per allowance period, so it isn't repeated across restarts.
    static func alerts(previous: [ProviderStatus], current: [ProviderStatus], defaults: UserDefaults = .standard) -> [(id: String, title: String, body: String)] {
        var out: [(id: String, title: String, body: String)] = []
        for (s, sharers) in sections(current) where s.missing == nil && s.staleSince == nil && !s.windows.isEmpty {
            guard let p = previous.first(where: { $0.short == s.short }), !p.windows.isEmpty else { continue }
            let name = ([s.name] + sharers).joined(separator: " and ")
            let are = sharers.isEmpty ? "is" : "are"
            if let h = s.headline, let ph = p.headline, ph < 90, h >= 90, h < 99.5 {
                let reset = s.headlineWindows.compactMap(\.resetsAt).max()
                let key = "alerted.\(s.short).90"
                let period = reset.map { String(Int($0.timeIntervalSince1970 / 3600)) } ?? "none"
                if defaults.string(forKey: key) != period {
                    defaults.set(period, forKey: key)
                    out.append(("\(s.short).90", "\(name) \(are) at \(Int(h))%", reset.map { "The allowance resets in \(relative($0)), on \(absolute($0))." } ?? "Nearly at the limit."))
                }
            }
            switch (p.availability, s.availability) {
            case (.available, .blocked(let until)), (.paidOnly, .blocked(let until)):
                out.append(("\(s.short).state", "\(name) \(are) full", until.map { "Back in \(relative($0)), at \(absolute($0))." } ?? "At the limit."))
            case (.blocked, .available), (.blocked, .paidOnly):
                out.append(("\(s.short).state", "\(name) \(are) available again", s.headline.map { String(format: "%.0f%% of the allowance used.", $0) } ?? ""))
            case (.available, .paidOnly):
                let m = s.windows.first(where: { $0.kind == .spend })?.money
                out.append(("\(s.short).state", "\(name) \(sharers.isEmpty ? "is" : "are") now spending on-demand money", m.map { "\(dollars($0.used, $0.symbol)) of a \(dollars($0.cap, $0.symbol)) cap so far." } ?? "The included allowance is used up."))
            default: break
            }
        }
        return out
    }

    @objc func openLink(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    /// Menu bar shows one provider (the one with most room) instead of all of them. On by default: six logos don't fit beside a notch.
    var compact: Bool {
        get { UserDefaults.standard.object(forKey: "compact") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "compact") }
    }
    /// Settings › Menu Bar Shows. "Every Tool" is the wide menu bar; anything else is one figure.
    @objc func chooseMenuBar(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? String else { return }
        if v == "every" { compact = false } else { compact = true; UserDefaults.standard.set(v, forKey: MenuBarPick.key) }
        updateTitle(); rebuildMenu()
    }

    /// What was found on this Mac, one line per provider. Also printed by `--setup`.
    static func setupReport(_ statuses: [ProviderStatus]) -> String {
        var lines: [String] = []
        for s in statuses {
            if let m = s.missing { lines.append("○  \(s.name): not set up. \(m)") }
            else if let e = s.error { lines.append("⚠︎  \(s.name): found, but \(e)") }
            // The plan only, never the signed-in email: people paste this report into bug reports.
            else if s.windows.isEmpty { lines.append("●  \(s.name): found\(s.plan.map { " (\($0))" } ?? ""), no usage figures yet. \(s.note ?? "")") }
            else { lines.append("✓  \(s.name): working\(s.plan.map { " (\($0))" } ?? "")") }
        }
        let found = statuses.filter { $0.missing == nil }.count
        lines.append("")
        lines.append(found == 0
            ? "Leeway shows usage for AI coding tools that are signed in on this Mac. Set one up, then choose Refresh Now."
            : "Tools that aren't set up are left out of the menu. Leeway only reads what these tools already keep on this Mac; by default it changes nothing.")
        return lines.joined(separator: "\n")
    }

    @objc func showSetup() {
        let a = NSAlert()
        a.messageText = "Leeway setup check"
        a.informativeText = statuses.isEmpty ? "Still loading. Try again in a few seconds." : Self.setupReport(statuses)
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    /// Registers the MCP server with each installed agent CLI using that tool's own command, and puts the generic
    /// settings on the clipboard for apps configured by hand (Grok Bot, Cursor).
    @objc func connectTools() {
        if let why = LoginAgent.unsuitableLocation {
            let a = NSAlert(); a.messageText = "Move Leeway to Applications first"
            a.informativeText = why + " AI tools need a permanent path to it."
            NSApp.activate(ignoringOtherApps: true); a.runModal(); return
        }
        let exe = MCPServer.executable
        let clis: [(name: String, tool: String, args: [String])] = [
            ("Claude Code", "claude", ["mcp", "add", "--scope", "user", mcpServerName, "--", exe, "--mcp"]),
            ("Codex", "codex", ["mcp", "add", mcpServerName, "--", exe, "--mcp"]),
            ("Grok", "grok", ["mcp", "add", "--scope", "user", mcpServerName, exe, "--", "--mcp"]),
        ]
        // Finding the tools can ask the login shell for its PATH, and each add can take seconds: never on the main
        // thread, where it would freeze the menu bar.
        DispatchQueue.global(qos: .userInitiated).async {
            let found = clis.compactMap { c in Tools.find(c.tool, extra: [home(".grok/bin")]).map { (c.name, $0, c.args) } }
            DispatchQueue.main.async { self.connect(found, exe: exe) }
        }
    }

    func connect(_ found: [(String, String, [String])], exe: String) {
        let a = NSAlert()
        a.messageText = "Connect AI tools"
        a.informativeText = """
        AI agents can ask Leeway how much allowance each tool has left, through MCP. Read-only; agents never see your account email.

        \(found.isEmpty ? "No agent command-line tools were found to add it to automatically." : "Add to: " + found.map(\.0).joined(separator: ", ") + ", using each tool's own mcp add command.")

        For Grok Bot, Cursor and other apps: copy the settings, then add them as a custom MCP server in that app's settings.
        """
        if !found.isEmpty { a.addButton(withTitle: "Add to \(found.count == 1 ? found[0].0 : "\(found.count) Tools")") }
        a.addButton(withTitle: "Copy Settings")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        let addIndex: NSApplication.ModalResponse = .alertFirstButtonReturn
        let copyIndex: NSApplication.ModalResponse = found.isEmpty ? .alertFirstButtonReturn : .alertSecondButtonReturn
        if r == copyIndex {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(MCPServer.configJSON, forType: .string)
            let c = NSAlert(); c.messageText = "Settings copied"
            c.informativeText = "Paste them into the app's MCP settings. If it asks for fields separately:\n\nName: \(mcpServerName)\nType: stdio (command)\nCommand: \(exe)\nArguments: --mcp"
            c.runModal()
        } else if r == addIndex && !found.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                var lines: [String] = []
                for (name, path, args) in found {
                    let (code, out) = run(path, args, timeout: 30)
                    lines.append(code == 0 ? "✓  \(name): added" : "⚠︎  \(name): \(redacted(out.split(separator: "\n").last.map(String.init) ?? "failed (\(code))"))")
                }
                DispatchQueue.main.async {
                    let done = NSAlert(); done.messageText = "Connected"
                    done.informativeText = lines.joined(separator: "\n") + "\n\nRestart those tools to pick it up. For Grok Bot and Cursor, use Copy Settings."
                    NSApp.activate(ignoringOtherApps: true)
                    done.runModal()
                }
            }
        }
    }

    @objc func showAbout() {
        let credits = NSMutableAttributedString(string: "How much of your AI coding allowances you've used, in the menu bar.\nRead-only by default. No account, no telemetry.\n\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "github.com/\(projectRepo)", attributes: [.font: NSFont.systemFont(ofSize: 11), .link: URL(string: "https://github.com/\(projectRepo)")!]))
        credits.append(NSAttributedString(string: "\nMIT licence. Logos belong to their owners.", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Leeway", .applicationVersion: appVersion, .version: "", .credits: credits])
    }

    /// Manual only: one request to GitHub's public releases API when the user asks. Nothing is sent but the request.
    @objc func checkForUpdates() {
        DispatchQueue.global(qos: .userInitiated).async {
            var latest: (version: String, url: URL)? = nil
            var failure: String? = nil
            do {
                let (c, d) = try http("https://api.github.com/repos/\(projectRepo)/releases?per_page=10", headers: ["Accept": "application/vnd.github+json", "User-Agent": "Leeway/\(appVersion)"])
                guard c == 200, let list = try JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { throw HTTPError.status(c, "GitHub didn't return a release list") }
                // Finished releases only: a test build is never offered as an update.
                let releases = list.filter { $0["draft"] as? Bool != true && $0["prerelease"] as? Bool != true }.compactMap { r -> (String, URL)? in
                    guard let tag = r["tag_name"] as? String, let u = (r["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
                    return (tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, u)
                }
                latest = releases.max { isNewer($1.0, than: $0.0) }
            } catch { failure = "\(error)" }
            DispatchQueue.main.async {
                let a = NSAlert()
                if let f = failure { a.messageText = "Couldn't check for updates"; a.informativeText = f }
                else if let l = latest, isNewer(l.version, than: appVersion) {
                    a.messageText = "Leeway \(l.version) is available"
                    a.informativeText = "You have \(appVersion). The release page has the download and what changed."
                    a.addButton(withTitle: "Open Release Page"); a.addButton(withTitle: "Later")
                    NSApp.activate(ignoringOtherApps: true)
                    if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(l.url) }
                    return
                } else { a.messageText = "You're up to date"; a.informativeText = "Leeway \(appVersion) is the latest version." }
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            }
        }
    }

    /// Settings › Tools. At least one stays on, or there'd be nothing to show.
    @objc func toggleTool(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let on = !ToolChoice.isOn(name)
        if !on && ToolChoice.onProviders.count <= 1 { NSSound.beep(); return }
        ToolChoice.set(name, on: on)
        if on {
            refresh(manual: true)
        } else {
            statuses.removeAll { $0.name == name }
            let snap = statuses
            DispatchQueue.global(qos: .utility).async { UsageExport.writeSnapshot(snap) }
            updateTitle()
        }
        rebuildMenu()
    }

    @objc func toggleHistory() {
        if UsageHistory.enabled {
            let a = NSAlert()
            a.messageText = "Turn off usage history?"
            a.informativeText = "Leeway will stop recording how high each allowance gets and delete what it has recorded so far. It can't be brought back."
            a.addButton(withTitle: "Turn Off and Delete"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
            UserDefaults.standard.set(true, forKey: "historyOff")
            history = [:]
            UserDefaults.standard.set(false, forKey: "codexHistoryFilled")
            historyQueue.async { UsageHistory.erase() }
        } else {
            UserDefaults.standard.set(false, forKey: "historyOff")
            history = UsageHistory.load()
            backfillCodexHistory()
        }
        rebuildMenu()
    }

    /// Once: fills in Codex's weeks from before Leeway was recording, from Codex's own logs, off the main thread.
    func backfillCodexHistory() {
        guard UsageHistory.enabled, !UserDefaults.standard.bool(forKey: "codexHistoryFilled") else { return }
        historyQueue.async {
            let weeks = UsageHistory.codexWeeks(UsageHistory.codexLogReadings())
            DispatchQueue.main.async {
                guard UsageHistory.enabled else { return }
                UserDefaults.standard.set(true, forKey: "codexHistoryFilled")
                self.history = UsageHistory.backfill(weeks, key: UsageHistory.key("Codex", "Weekly limit"), into: self.history)
                let h = self.history
                self.historyQueue.async { UsageHistory.save(h) }
                self.rebuildMenu()
            }
        }
    }

    @objc func toggleRemaining() {
        UserDefaults.standard.set(!showRemaining, forKey: "showRemaining")
        updateTitle(); rebuildMenu()
    }

    @objc func toggleRefresh() {
        if !allowTokenRefresh {
            let a = NSAlert()
            a.messageText = "Renew expired sign-ins?"
            a.informativeText = "Leeway will renew Claude Code, Codex and Gemini sign-ins when they expire, using each tool's own sign-in service, and save the new tokens where that tool keeps them. Claude Code's and Codex's tokens are single-use, so if the tool renews at the same moment you may have to sign in to it again. Leave this off to keep Leeway strictly read-only."
            a.addButton(withTitle: "Turn On"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        UserDefaults.standard.set(!allowTokenRefresh, forKey: "refreshTokens")
        rebuildMenu(); refresh(manual: true)
    }

    @objc func toggleLogin() {
        do {
            if LoginAgent.isEnabled { LoginAgent.disable() } else { try LoginAgent.enable() }
        } catch {
            let a = NSAlert(); a.messageText = "Couldn't turn on Launch at Login"; a.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true); a.runModal()
        }
        rebuildMenu()
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--render-marks"), i + 1 < CommandLine.arguments.count {
    // Writes each bundled mark as a 64px PNG (black on transparent) for a visual check.
    let dir = CommandLine.arguments[i + 1]
    print("marks loaded: \(Brand.marks.keys.sorted())")
    for (short, _) in Brand.marks {
        guard let img = Brand.mark(short, color: .black, size: 64),
              let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { print("\(short): render failed"); continue }
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mark-\(short).png"))
    }
    exit(0)
}

/// Numeric dotted-version comparison: "0.10.0" is newer than "0.9.2", and a final release is newer than its own
/// test builds ("1.0.0" is newer than "1.0.0-rc1").
func isNewer(_ a: String, than b: String) -> Bool {
    func parts(_ v: String) -> [Int] { v.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? [] }
    let x = parts(a), y = parts(b)
    for i in 0..<max(x.count, y.count) {
        let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
        if l != r { return l > r }
    }
    return !a.contains("-") && b.contains("-")
}

/// The app icon, drawn in code (no SF Symbols: Apple's licence doesn't allow them in app icons).
enum AppIcon {
    static func image(_ px: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: px, height: px), flipped: false) { r in
            let s = r.width
            // macOS icon grid: the tile is ~80% of the canvas with a soft shadow below.
            let tile = r.insetBy(dx: s * 0.098, dy: s * 0.098).offsetBy(dx: 0, dy: s * 0.008)
            let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
            NSGraphicsContext.saveGraphicsState()
            let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.28); sh.shadowBlurRadius = s * 0.025; sh.shadowOffset = NSSize(width: 0, height: -s * 0.012)
            sh.set()
            NSColor.black.setFill(); shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGradient(colors: [NSColor(srgbRed: 0.20, green: 0.18, blue: 0.52, alpha: 1), NSColor(srgbRed: 0.05, green: 0.42, blue: 0.62, alpha: 1)])!.draw(in: shape, angle: -90)
            // Gauge: a 240° arc graded green → amber → red, a needle at about two thirds, and a hub.
            let c = NSPoint(x: tile.midX, y: tile.midY - tile.height * 0.06)
            let radius = tile.width * 0.32, lw = tile.width * 0.075
            let start: CGFloat = 210, sweep: CGFloat = 240, steps = 60
            for i in 0..<steps {
                let t = CGFloat(i) / CGFloat(steps)
                let col = t < 0.5 ? NSColor(srgbRed: 0.30 + t * 1.3, green: 0.85, blue: 0.45 - t * 0.6, alpha: 1)
                                  : NSColor(srgbRed: 0.97, green: 0.85 - (t - 0.5) * 1.3, blue: 0.15, alpha: 1)
                let seg = NSBezierPath()
                seg.appendArc(withCenter: c, radius: radius, startAngle: start - sweep * t, endAngle: start - sweep * (t + 1.0 / CGFloat(steps)) - 0.6, clockwise: true)
                seg.lineWidth = lw; seg.lineCapStyle = i == 0 || i == steps - 1 ? .round : .butt
                col.setStroke(); seg.stroke()
            }
            let angle = (start - sweep * 0.68) * .pi / 180
            let tip = NSPoint(x: c.x + cos(angle) * radius * 0.82, y: c.y + sin(angle) * radius * 0.82)
            let needle = NSBezierPath(); needle.move(to: c); needle.line(to: tip)
            needle.lineWidth = tile.width * 0.04; needle.lineCapStyle = .round
            NSColor.white.setStroke(); needle.stroke()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - lw * 0.75, y: c.y - lw * 0.75, width: lw * 1.5, height: lw * 1.5)).fill()
            return true
        }
    }
    static func png(_ px: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image(CGFloat(px)).draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--render-icon"), i + 1 < CommandLine.arguments.count {
    // Writes an .iconset folder; `iconutil -c icns` turns it into AppIcon.icns (see build.sh).
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for base in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
            try? AppIcon.png(base * scale)?.write(to: dir.appendingPathComponent(name))
        }
    }
    print("wrote \(dir.path)")
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--render-menubar"), i + 1 < CommandLine.arguments.count {
    // Renders the menu bar item for each Menu Bar Shows choice, on light and dark bars. Demo figures unless --live.
    func d(_ n: String, _ sh: String, _ u: Double) -> ProviderStatus { ProviderStatus(name: n, short: sh, windows: [UsageWindow(label: "Weekly", usedPercent: u, resetsAt: nil)]) }
    let demo = [d("Claude", "C", 95), d("Codex", "X", 67), d("Grok", "K", 20), d("Grok Bot", "B", 100), d("Muse", "M", 40)]
    let src = CommandLine.arguments.contains("--live") ? fetchAll() : demo
    let scale: CGFloat = 2, W: CGFloat = 260, rowH: CGFloat = 24
    let picks: [(Bool, MenuBarPick)] = [(true, .next), (true, .fullest), (true, .average), (true, .tool("codex")), (false, .next)]
    let rows: [(Bool, MenuBarPick, NSAppearance.Name)] = [NSAppearance.Name.aqua, .darkAqua].flatMap { look in picks.map { ($0.0, $0.1, look) } }
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(rowH * CGFloat(rows.count) * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
    rep.size = NSSize(width: W, height: rowH * CGFloat(rows.count))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (n, (compactMode, pick, look)) in rows.enumerated() {
        NSAppearance(named: look)!.performAsCurrentDrawingAppearance {
            let y = rowH * CGFloat(rows.count - 1 - n)
            (look == .aqua ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.16, alpha: 1)).setFill()
            NSRect(x: 0, y: y, width: W, height: rowH).fill()
            let t = MenuBarTitle.make(src, compact: compactMode, pick: pick)
            t.image.draw(in: NSRect(x: 8, y: y + (rowH - t.image.size.height) / 2, width: t.image.size.width, height: t.image.size.height))
            t.text.draw(at: NSPoint(x: 8 + t.image.size.width, y: y + 4))
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
    print("wrote \(CommandLine.arguments[i + 1])")
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--render-preview"), i + 1 < CommandLine.arguments.count {
    // Renders the dropdown with invented demo figures to a PNG, for the README. No real data is read.
    let day: TimeInterval = 86400
    func w(_ l: String, _ p: Double, _ d: Double?, kind: UsageWindow.Kind = .allowance, len: TimeInterval? = oneWeek, money: UsageWindow.Money? = nil) -> UsageWindow {
        UsageWindow(label: l, usedPercent: p, resetsAt: d.map { Date().addingTimeInterval($0 * day + 600) }, kind: kind, windowSeconds: len, money: money)
    }
    let demo: [ProviderStatus] = [
        ProviderStatus(name: "Claude", short: "C", plan: "Max", windows: [w("Weekly (all)", 46, 2.6), w("Weekly Opus", 18, 2.6)], note: "This week: Claude Code 81% · Chats 19%"),
        ProviderStatus(name: "Codex", short: "X", plan: "Pro", windows: [w("Weekly limit", 31, 4.2)]),
        ProviderStatus(name: "Antigravity", short: "A", windows: [UsageWindow(label: "Gemini weekly", usedPercent: 22, resetsAt: Date().addingTimeInterval(5.6 * day), windowSeconds: oneWeek, scoped: true, group: "Gemini Models"),
                                                                  UsageWindow(label: "Gemini 5-hour", usedPercent: 35, resetsAt: Date().addingTimeInterval(3 * 3600), kind: .short, windowSeconds: fiveHours, group: "Gemini Models"),
                                                                  UsageWindow(label: "Claude/GPT weekly", usedPercent: 8, resetsAt: Date().addingTimeInterval(6.1 * day), windowSeconds: oneWeek, scoped: true, group: "Claude and GPT models")],
                       groupModels: ["Gemini Models": ["Gemini 4 Neon", "Gemini 4 Carbon", "Gemini 4 Hydrogen", "Orchestrator (Neon)", "Orchestrator (Carbon)"], "Claude and GPT models": ["Claude Opus 5.5", "Claude Sonnet 5.5"]]),
        ProviderStatus(name: "Grok", short: "K", plan: "SuperGrok", windows: [w("Weekly limit", 12, 5.1)]),
        ProviderStatus(name: "Grok Bot", short: "B", plan: "Grok Bot Plan", windows: [w("Included usage", 27, 6.3), w("On-demand", 40, nil, kind: .spend, len: nil, money: .init(used: 32, cap: 80))]),
        ProviderStatus(name: "Muse", short: "M", plan: "Muse Code Power Usage", windows: [w("Weekly", 64, 3.4), w("5-hour window", 92, 0.08, kind: .short, len: fiveHours)]),
        ProviderStatus(name: "Gemini", short: "G", plan: "Workspace account", note: "Needs a Google Cloud project: add GOOGLE_CLOUD_PROJECT=<id> to ~/.gemini/.env (Leeway reads it there, not from your shell profile). Click for setup docs.", needsSetup: true),
    ]
    // --live renders this Mac's real figures instead, for checking the layout; never commit that image.
    let source = CommandLine.arguments.contains("--live") ? fetchAll().filter { $0.missing == nil } : demo
    let ordered = source.filter { !$0.windows.isEmpty } + source.filter { $0.windows.isEmpty }
    // Invented past weeks for the demo; --live uses this Mac's own history.
    func past(_ name: String, _ label: String, _ peaks: [Double], current: Double, resetIn: Double) -> (String, UsageHistory.Series) {
        let end = Date().addingTimeInterval(resetIn * day + 600)
        let ps = peaks.enumerated().map { i, p in
            UsageHistory.Period(end: end.addingTimeInterval(-Double(peaks.count - i) * oneWeek), peak: p, lastSeen: end.addingTimeInterval(-Double(peaks.count - i) * oneWeek - 3600)) }
        return (UsageHistory.key(name, label), UsageHistory.Series(windowSeconds: oneWeek, periods: ps + [.init(end: end, peak: current, lastSeen: Date())]))
    }
    let demoHistory = Dictionary(uniqueKeysWithValues: [past("Claude", "Weekly (all)", [58, 71, 64, 88, 52, 67], current: 46, resetIn: 2.6),
                                                        past("Codex", "Weekly limit", [22, 35, 41], current: 31, resetIn: 4.2),
                                                        past("Grok", "Weekly limit", [], current: 12, resetIn: 5.1)])
    let history = CommandLine.arguments.contains("--live") ? UsageHistory.load() : demoHistory
    let dark = CommandLine.arguments.contains("--dark")
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    var rows: [NSView] = []
    for (st, sharers) in sections(ordered) {
        rows += providerRows(st, history: history, sharers: sharers)
        let sep = NSBox(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 9)); sep.boxType = .custom; sep.borderWidth = 0; sep.fillColor = .clear
        let line = NSBox(frame: NSRect(x: rowInset, y: 4, width: menuWidth - rowInset * 2, height: 1)); line.boxType = .custom; line.borderWidth = 0; line.fillColor = .separatorColor
        sep.addSubview(line); rows.append(sep)
    }
    if historyAwaited(ordered, history: history) { rows.append(NoteRowView("Past weeks appear under each tool after its weekly reset.")) }
    else if !rows.isEmpty { rows.removeLast() }   // the trailing separator; none when nothing is set up
    let pad: CGFloat = 8
    let height = rows.reduce(0) { $0 + $1.frame.height } + pad * 2
    let root = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: height))
    root.appearance = appearance
    root.wantsLayer = true
    root.layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.97, alpha: 1)).cgColor
    root.layer?.cornerRadius = 10
    var y = height - pad
    for r in rows { y -= r.frame.height; r.setFrameOrigin(NSPoint(x: 0, y: y)); root.addSubview(r) }
    let window = NSWindow(contentRect: root.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = root
    window.appearance = appearance
    let scale: CGFloat = 2
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(menuWidth * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
    rep.size = root.frame.size
    appearance.performAsCurrentDrawingAppearance { root.cacheDisplay(in: root.bounds, to: rep) }
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
    print("wrote \(CommandLine.arguments[i + 1])")
    exit(0)
}

// MARK: - Machine-readable usage, for scripts and AI agents (--json, --mcp, and a snapshot file)


/// Every provider, fetched in parallel.
/// Every tool that's turned on in Settings › Tools, checked at once.
func fetchAll() -> [ProviderStatus] {
    let provs = ToolChoice.onProviders
    var out = [ProviderStatus?](repeating: nil, count: provs.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: provs.count) { i in
        let r = provs[i].fetch()
        lock.lock(); out[i] = r; lock.unlock()
    }
    return ProviderStatus.linkShared(out.compactMap { $0 })
}

enum UsageExport {
    /// Written by the menu bar app after every refresh, readable only by this user.
    static var snapshotURL: URL {
        URL(fileURLWithPath: home("Library/Application Support/\(bundleID)/usage.json"))
    }
    static func isoString(_ d: Date?) -> Any { d.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull() }
    static func id(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: "-") }
    /// Every provider id, for messages that list them.
    static var knownIDs: String { allProviders.map { id($0.name) }.joined(separator: ", ") }
    static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }

    /// The JSON shape agents see. Deliberately excludes the signed-in account and anything credential-like.
    /// `off`: ids of tools turned off in Settings, listed with status turned_off and no figures.
    static func object(_ statuses: [ProviderStatus], generated: Date = Date(), off: Set<String> = []) -> [String: Any] {
        var providers: [[String: Any]] = statuses.filter { !off.contains(id($0.name)) }.map { s in
            let state = s.missing != nil ? "not_set_up" : s.error != nil ? "error" : s.staleSince != nil ? "stale" : s.windows.isEmpty ? "no_data" : "ok"
            let main = s.headlineWindows.max { $0.usedPercent < $1.usedPercent }
            let asOf = s.staleSince ?? s.fetchedAt
            let set = s.missing == nil && !s.windows.isEmpty
            return [
                "error_kind": s.missing == nil ? (s.error.map(errorKind) ?? NSNull()) : NSNull(),
                "needs_setup": s.missing == nil && s.needsSetup,
                "figures_current": set && s.error == nil && !s.uncertain(at: generated),
                "usable_now": set && s.error == nil ? s.usableNow : false,
                "paid_only": set && s.availability == .paidOnly,
                "blocked_until": isoString(s.blockedUntil),
                "data_age_seconds": Int(max(0, generated.timeIntervalSince(asOf))),
                "id": id(s.name), "name": s.name, "status": state, "plan": s.plan ?? NSNull(),
                "used_percent": s.headline.map(round1) ?? NSNull(),
                "remaining_percent": s.headline.map { round1(max(0, 100 - $0)) } ?? NSNull(),
                "resets_at": isoString(main?.resetsAt),
                "windows": s.windows.map { w -> [String: Any] in
                    var o: [String: Any] = [
                        "label": w.label, "kind": w.kind.rawValue, "used_percent": round1(w.usedPercent), "remaining_percent": round1(max(0, 100 - w.usedPercent)),
                        "resets_at": isoString(w.resetsAt), "counts_toward_headline": s.headlineWindows.contains { $0.label == w.label }, "per_model": w.scoped,
                        "window_seconds": w.windowSeconds.map { Int($0) } as Any? ?? NSNull(),
                        "elapsed_percent": w.elapsed(at: generated).map { round1($0 * 100) } as Any? ?? NSNull(),
                        "projected_run_out_at": isoString(w.projectedRunOut(at: generated)), "assumed_reset": w.assumedReset,
                        "group": w.group as Any? ?? NSNull()]
                    // spend_usd / cap_usd only when it is USD, so they never mean another currency; the amount
                    // fields carry any currency.
                    if let m = w.money {
                        o["spend_amount"] = m.used; o["cap_amount"] = m.cap; o["currency"] = m.currency
                        if m.currency == "USD" { o["spend_usd"] = m.used; o["cap_usd"] = m.cap }
                    }
                    return o
                },
                "message": (s.missing ?? s.error ?? s.note) as Any? ?? NSNull(),
                "data_as_of": isoString(s.staleSince ?? s.fetchedAt),
                "shared_with": s.sharedWith.map(id) as Any? ?? NSNull(),
                "on_demand_uncapped": s.onDemandUncapped,
                "paid_balance": s.paidBalance as Any? ?? NSNull(),
                "group_models": s.groupModels,
            ]
        }
        providers += allProviders.filter { off.contains(id($0.name)) }.map { p in
            ["id": id(p.name), "name": p.name, "status": "turned_off", "plan": NSNull(), "error_kind": NSNull(), "needs_setup": false,
             "figures_current": false, "usable_now": false, "paid_only": false, "blocked_until": NSNull(), "data_age_seconds": NSNull(),
             "used_percent": NSNull(), "remaining_percent": NSNull(), "resets_at": NSNull(), "windows": [] as [Any],
             "message": "Turned off in Leeway's Settings › Tools", "data_as_of": NSNull(), "shared_with": NSNull(), "on_demand_uncapped": false, "paid_balance": NSNull(),
             "group_models": [String: [String]]()]
        }
        return ["schema_version": schemaVersion, "app": productName, "version": appVersion, "generated_at": isoString(generated), "providers": providers]
    }
    /// Bumped only when a field agents read is removed or changes meaning; new fields don't change it.
    static let schemaVersion = 1
    /// A fixed vocabulary for agents, so they never have to parse the human-readable message.
    static func errorKind(_ err: String) -> String {
        let e = err.lowercased()
        if e.contains("http 429") { return "rate_limited" }
        if e.contains("keychain") { return "keychain" }
        if AppDelegate.needsUser(err) { return "needs_sign_in" }
        if e.contains("format may have changed") || e.contains("protocol may have changed") || e.contains("check for updates") { return "format_changed" }
        if ["offline", "network", "timed out", "could not be found", "not connected", "connection"].contains(where: e.contains) { return "offline" }
        return "other"
    }
    static func data(_ statuses: [ProviderStatus], pretty: Bool = true, off: Set<String> = []) -> Data {
        (try? JSONSerialization.data(withJSONObject: object(statuses, off: off), options: pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys])) ?? Data("{}".utf8)
    }
    /// Reads the snapshot back into statuses, for a quick start after a restart and for agents. Old figures are kept,
    /// with their age: Grok Bot's own reading can be a week old and still be the latest there is.
    static func load(from url: URL = snapshotURL) -> [ProviderStatus] {
        guard let d = try? Data(contentsOf: url), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let ps = o["providers"] as? [[String: Any]] else { return [] }
        let savedAt = iso(o["generated_at"] as? String) ?? .distantPast
        return ps.compactMap { p in
            guard let name = p["name"] as? String, let prov = allProviders.first(where: { $0.name == name }),
                  p["status"] as? String != "turned_off", let asOf = iso(p["data_as_of"] as? String) else { return nil }
            var st = ProviderStatus(name: name, short: prov.short)
            st.plan = p["plan"] as? String
            st.fetchedAt = asOf
            let status = p["status"] as? String, message = p["message"] as? String
            // Stale if it was when saved, or if the save itself is old (a restart after a while). A recent save
            // keeps its own verdict: Grok Bot's reading is the app's own and can be old without being stale.
            if status == "stale" || (Date().timeIntervalSince(savedAt) > 15 * 60 && Date().timeIntervalSince(asOf) > 15 * 60) { st.staleSince = asOf }
            // An error stays an error across a restart, so its warning and the menu bar's "!" don't vanish.
            switch status {
            case "not_set_up": st.missing = message
            case "error": st.error = message
            default: st.note = message
            }
            st.needsSetup = p["needs_setup"] as? Bool ?? false
            st.sharedWith = (p["shared_with"] as? String).flatMap { sid in allProviders.first { id($0.name) == sid }?.name }
            st.onDemandUncapped = p["on_demand_uncapped"] as? Bool ?? false
            st.paidBalance = p["paid_balance"] as? String
            st.groupModels = p["group_models"] as? [String: [String]] ?? [:]
            st.windows = (p["windows"] as? [[String: Any]] ?? []).compactMap { w in
                guard let l = w["label"] as? String, let u = w["used_percent"] as? Double else { return nil }
                let kind = (w["kind"] as? String).flatMap(UsageWindow.Kind.init(rawValue:)) ?? ((w["counts_toward_headline"] as? Bool ?? true) ? .allowance : .short)
                let money = ((w["spend_amount"] ?? w["spend_usd"]) as? Double).flatMap { u in ((w["cap_amount"] ?? w["cap_usd"]) as? Double).map {
                    UsageWindow.Money(used: u, cap: $0, currency: w["currency"] as? String ?? "USD") } }
                return UsageWindow(label: l, usedPercent: u, resetsAt: iso(w["resets_at"] as? String), kind: kind, windowSeconds: w["window_seconds"] as? Double, money: money,
                                   assumedReset: w["assumed_reset"] as? Bool ?? false, scoped: w["per_model"] as? Bool ?? false, group: w["group"] as? String)
            }
            return st.rolledOver()
        }
    }
    static func writeSnapshot(_ statuses: [ProviderStatus]) {
        let url = snapshotURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Created 0600 before anything is written into it, then renamed into place.
            try writeKeepingPermissions(data(statuses, off: ToolChoice.off), to: url.path)
        } catch {}
    }
    /// Whether the menu bar app is running. An agent's process never registers as an app, but leave it out anyway.
    static var appRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { $0.processIdentifier != getpid() }
    }
    /// What agents get. While the menu bar app runs, its snapshot, however old (each provider says how old): the app
    /// owns the refreshing, its 429 backoff and the snapshot, and a second fetcher would only race it. Otherwise
    /// the snapshot if it's under `maxAge` seconds old, else a live fetch, merged over the saved figures the way the
    /// app does it so a failure keeps them, and saved for the next agent.
    static func current(maxAge: TimeInterval = 600) -> Data {
        // Re-read and re-serialised rather than passed through, so ages, pace and rollover are as of now.
        let saved = load().filter { ToolChoice.isOn($0.name) }
        let age = ((try? FileManager.default.attributesOfItem(atPath: snapshotURL.path))?[.modificationDate] as? Date).map { Date().timeIntervalSince($0) }
        let running = appRunning
        if !saved.isEmpty, running || (age ?? .infinity) < maxAge { return data(saved, off: ToolChoice.off) }
        let live = ProviderStatus.linkShared(fetchAll().map { f in ProviderStatus.merged(f, over: saved.first { $0.short == f.short }) })
        if !running { writeSnapshot(live) }
        return data(live, off: ToolChoice.off)
    }
}

// MARK: - Usage history, kept on this Mac only

/// How high each allowance got in each of its periods (a week, a day, a month), so the dropdown can show how this
/// week compares with the last few and agents can see what's typical. Only percentages and dates: no account,
/// nothing sent anywhere. Only the menu bar app writes it, so there's one writer; agents read it.
enum UsageHistory {
    struct Period: Equatable {
        var end: Date          // when the period resets
        var peak: Double       // the highest figure seen in it
        var lastSeen: Date     // the last reading in it: well before `end` means the period's close was missed
        var fromLogs = false   // filled in from the tool's own logs (Codex's) rather than recorded by Leeway
        var endJumped = false  // in memory only: its reset time jumped during it (see `record`)
    }
    struct Series: Equatable {
        var windowSeconds: TimeInterval?
        var periods: [Period]
    }
    /// Keyed by `key(provider:window:)`.
    typealias Store = [String: Series]
    static let maxPeriods = 26
    static var url: URL { URL(fileURLWithPath: home("Library/Application Support/\(bundleID)/history.json")) }
    /// On unless turned off in Settings.
    static var enabled: Bool { !UserDefaults.standard.bool(forKey: "historyOff") }
    static func key(_ provider: String, _ window: String) -> String { UsageExport.id(provider) + "/" + window }

    /// Folds one refresh into the store. Only fresh, successful readings of allowances with a known reset count:
    /// an old or assumed figure would record a peak that never happened. Pure, so it's testable.
    static func record(_ statuses: [ProviderStatus], into store: Store, at now: Date = Date()) -> Store {
        var out = store
        for s in statuses where s.error == nil && s.staleSince == nil && s.missing == nil && now.timeIntervalSince(s.fetchedAt) < 3600 {
            for w in s.windows where w.headline && !w.assumedReset {
                guard let end = w.resetsAt, end > now else { continue }
                let k = key(s.name, w.label)
                var series = out[k] ?? Series(windowSeconds: w.windowSeconds, periods: [])
                if let len = w.windowSeconds { series.windowSeconds = len }
                let used = max(0, min(100, w.usedPercent))
                let len = series.windowSeconds ?? 86400
                // Ends the last period where the new one began, if it hadn't reached its reset time yet (the
                // allowance was reset early, after a plan change say), so it counts as finished.
                func startNew() {
                    if var last = series.periods.last, last.end > now {
                        last.end = max(last.lastSeen, min(last.end, end.addingTimeInterval(-len))); last.endJumped = false
                        series.periods[series.periods.count - 1] = last
                    }
                    series.periods.append(Period(end: end, peak: used, lastSeen: now))
                    if series.periods.count > maxPeriods { series.periods.removeFirst(series.periods.count - maxPeriods) }
                }
                if var last = series.periods.last, now < last.end.addingTimeInterval(300),
                   end < last.end.addingTimeInterval(max(3600, len / 2)) {
                    // Same period, as far as the reset time goes: it can wobble or slide between readings (some
                    // vendors send "resets in N seconds"), and the latest one stands. Usage in a period only goes
                    // up, so a clear drop means the vendor reset it early or corrected itself. If the reset time
                    // also jumped (now or earlier in this period), a new period began there: Codex resets the week
                    // early after a plan change, and for a few minutes can still send the old week's figure with
                    // the new week's reset time. Otherwise it's a correction: start again from the new figure.
                    let jumped = abs(end.timeIntervalSince(last.end)) > max(3600, len / 10)
                    if used < last.peak - 5 && (jumped || last.endJumped) {
                        startNew()
                    } else {
                        last.peak = used < last.peak - 5 ? used : max(last.peak, used); last.end = end; last.lastSeen = now
                        last.endJumped = last.endJumped || jumped
                        series.periods[series.periods.count - 1] = last
                    }
                } else {
                    startNew()
                }
                out[k] = series
            }
        }
        // A window that hasn't been seen for four months (renamed, or the plan changed) is dropped.
        return out.filter { ($0.value.periods.last?.lastSeen ?? .distantPast) > now.addingTimeInterval(-120 * 86400) }
    }

    /// Finished periods, oldest first, and the current one if there is one.
    static func split(_ series: Series?, at now: Date = Date()) -> (past: [Period], current: Period?) {
        let ps = series?.periods ?? []
        let past = ps.filter { $0.end <= now }
        return (past, ps.last.flatMap { $0.end > now ? $0 : nil })
    }
    /// "week", "day", "month", or "period", from the window's length.
    static func unit(_ len: TimeInterval?) -> String {
        guard let l = len else { return "period" }
        if abs(l - oneWeek) < oneDay { return "week" }
        if abs(l - oneDay) < 3 * 3600 { return "day" }
        if l >= 27 * oneDay && l <= 32 * oneDay { return "month" }
        return "period"
    }

    static func load(from url: URL = url) -> Store {
        guard let d = try? Data(contentsOf: url), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let ws = o["windows"] as? [String: [String: Any]] else { return [:] }
        return ws.compactMapValues { w in
            let ps = (w["periods"] as? [[String: Any]] ?? []).compactMap { p -> Period? in
                guard let e = iso(p["resets_at"] as? String), let peak = p["peak_used_percent"] as? Double else { return nil }
                return Period(end: e, peak: peak, lastSeen: iso(p["last_seen_at"] as? String) ?? e, fromLogs: p["source"] as? String == "codex_logs")
            }
            return ps.isEmpty ? nil : Series(windowSeconds: w["window_seconds"] as? Double, periods: ps)
        }
    }
    static func fileObject(_ store: Store) -> [String: Any] {
        ["version": 1, "windows": store.mapValues { s -> [String: Any] in
            ["window_seconds": s.windowSeconds.map { Int($0) } as Any? ?? NSNull(),
             "periods": s.periods.map { p -> [String: Any] in
                 var o: [String: Any] = ["resets_at": UsageExport.isoString(p.end), "peak_used_percent": UsageExport.round1(p.peak), "last_seen_at": UsageExport.isoString(p.lastSeen)]
                 if p.fromLogs { o["source"] = "codex_logs" }
                 return o
             }]
        }]
    }
    static func save(_ store: Store, to url: URL = url) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeKeepingPermissions(try JSONSerialization.data(withJSONObject: fileObject(store), options: [.sortedKeys]), to: url.path)
        } catch {}
    }
    static func erase() { try? FileManager.default.removeItem(at: url) }

    // MARK: Codex's earlier weeks, from its own logs

    /// Codex writes the account's rate limits into its session logs (~/.codex/sessions) as it works, so the weeks
    /// before Leeway was installed can be filled in. One JSON line in, its weekly reading out; only the numbers
    /// are used. Older Codex versions sent "resets in N seconds" instead of a reset time.
    static func codexWeeklyReading(_ line: Data) -> (end: Date, used: Double, at: Date)? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let rl = (o["payload"] as? [String: Any])?["rate_limits"] as? [String: Any],
              let at = iso(o["timestamp"] as? String) else { return nil }
        for name in ["primary", "secondary"] {
            guard let w = rl[name] as? [String: Any], (w["window_minutes"] as? Double).map({ abs($0 * 60 - oneWeek) < 3600 }) == true,
                  let used = w["used_percent"] as? Double else { continue }
            if let r = w["resets_at"] as? Double { return (Date(timeIntervalSince1970: r), used, at) }
            if let r = w["resets_in_seconds"] as? Double { return (at.addingTimeInterval(r), used, at) }
        }
        return nil
    }

    /// Readings to finished-or-not weeks: one per reset time (within five minutes, which wobbles), its highest
    /// figure. A week that was reset early (its reset time is after the next week began) ends where the next began.
    static func codexWeeks(_ readings: [(end: Date, used: Double, at: Date)]) -> [Period] {
        var weeks: [Period] = []
        for r in readings.sorted(by: { $0.end < $1.end }) {
            if var w = weeks.last, r.end.timeIntervalSince(w.end) <= 300 {
                w.peak = max(w.peak, max(0, min(100, r.used))); w.lastSeen = max(w.lastSeen, r.at); w.end = r.end
                weeks[weeks.count - 1] = w
            } else {
                weeks.append(Period(end: r.end, peak: max(0, min(100, r.used)), lastSeen: r.at, fromLogs: true))
            }
        }
        for i in weeks.indices.dropLast() {
            weeks[i].end = max(weeks[i].lastSeen, min(weeks[i].end, weeks[i + 1].end.addingTimeInterval(-oneWeek)))
        }
        return weeks
    }

    /// Adds the finished weeks from Codex's logs that come before what Leeway recorded itself; never changes those.
    static func backfill(_ weeks: [Period], key k: String, into store: Store, at now: Date = Date()) -> Store {
        var out = store
        var series = out[k] ?? Series(windowSeconds: oneWeek, periods: [])
        guard series.windowSeconds.map({ abs($0 - oneWeek) < oneDay }) ?? true else { return store }
        let start = series.periods.first.map { $0.end.addingTimeInterval(-oneWeek) }
        let earlier = weeks.compactMap { w -> Period? in
            var w = w
            if let s = start { w.end = max(w.lastSeen, min(w.end, s)) }
            // Seen in the logs after Leeway's own record began: the same week, which Leeway has already.
            let fits = w.end <= now && w.end > now.addingTimeInterval(-Double(maxPeriods) * oneWeek)
                && (start.map { w.lastSeen <= $0.addingTimeInterval(300) } ?? true)
            return fits ? w : nil
        }
        guard !earlier.isEmpty else { return store }
        series.windowSeconds = oneWeek
        series.periods = Array((earlier + series.periods).suffix(maxPeriods))
        out[k] = series
        return out
    }

    /// Reads the weekly figures out of Codex's logs from the last 26 weeks. They can run to gigabytes, so each file
    /// is mapped rather than read, and only the lines that mention rate limits are parsed.
    static func codexLogReadings(dir: String = home(".codex/sessions"), at now: Date = Date()) -> [(end: Date, used: Double, at: Date)] {
        let fm = FileManager.default
        guard let files = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        let since = now.addingTimeInterval(-Double(maxPeriods) * oneWeek)
        let needle = Data("\"rate_limits\"".utf8), newline = Data([10])
        var out: [(end: Date, used: Double, at: Date)] = []
        for case let f as URL in files where f.pathExtension == "jsonl" {
            guard ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) > since,
                  let d = try? Data(contentsOf: f, options: .alwaysMapped) else { continue }
            var from = d.startIndex
            while let hit = d.range(of: needle, in: from..<d.endIndex) {
                let lineStart = d.range(of: newline, options: .backwards, in: d.startIndex..<hit.lowerBound)?.upperBound ?? d.startIndex
                let lineEnd = d.range(of: newline, in: hit.upperBound..<d.endIndex)?.lowerBound ?? d.endIndex
                if lineEnd - lineStart < 65536, let r = codexWeeklyReading(d.subdata(in: lineStart..<lineEnd)) { out.append(r) }
                from = lineEnd
            }
        }
        return out
    }

    /// What agents get: per allowance, its finished periods' peaks and the current one so far.
    static func agentObject(_ store: Store, enabled: Bool = UsageHistory.enabled, at now: Date = Date()) -> [String: Any] {
        let windows: [[String: Any]] = store.keys.sorted().compactMap { k in
            guard let s = store[k], let slash = k.firstIndex(of: "/") else { return nil }
            let (past, current) = split(s, at: now)
            let avg = past.isEmpty ? nil : past.map(\.peak).reduce(0, +) / Double(past.count)
            return ["provider_id": String(k[..<slash]), "window": String(k[k.index(after: slash)...]), "unit": unit(s.windowSeconds),
                    "window_seconds": s.windowSeconds.map { Int($0) } as Any? ?? NSNull(),
                    "average_peak_percent": avg.map(UsageExport.round1) as Any? ?? NSNull(),
                    "periods": (past + [current].compactMap { $0 }).map { p -> [String: Any] in
                        ["resets_at": UsageExport.isoString(p.end), "peak_used_percent": UsageExport.round1(p.peak),
                         "last_seen_at": UsageExport.isoString(p.lastSeen), "finished": p.end <= now,
                         "source": p.fromLogs ? "codex_logs" : "leeway"] }]
        }
        let note: Any = !enabled ? "Usage history is turned off in Leeway's Settings." as Any
            : windows.isEmpty ? "No history yet. The menu bar app records each allowance's peak while it runs." as Any : NSNull()
        return ["schema_version": 1, "generated_at": UsageExport.isoString(now), "windows": windows, "note": note]
    }
}

/// A Model Context Protocol server over stdio, so AI agents can ask how much allowance is left before choosing
/// where to send work. Read-only; it reuses the menu bar app's latest figures when they're fresh.
enum MCPServer {
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    static let tools: [[String: Any]] = [
        ["name": "get_usage",
         "title": "AI tool usage",
         "description": "How much of each AI coding tool's allowance (Claude Code, Codex, Gemini CLI, Antigravity, Grok Build, Grok Bot, Muse Code) has been used on this Mac, with the remaining percentage and when each limit resets. Providers that aren't set up are listed with status not_set_up, and ones the user turned off in Leeway with status turned_off.",
         "inputSchema": ["type": "object", "properties": ["provider": ["type": "string", "description": "Optional provider id or name, e.g. claude, codex, gemini, antigravity, grok, grok-bot, muse."]], "additionalProperties": false],
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
        ["name": "best_available",
         "title": "Tool with the most allowance left",
         "description": "Ranks the AI tools that are set up on this Mac for taking work now: tools that aren't blocked by a full short window come first, free allowance before paid on-demand, then the most remaining allowance. Each entry says whether it's usable now, when a blocked tool is back, and how old the figures are. Optionally restrict to some providers.",
         "inputSchema": ["type": "object", "properties": ["among": ["type": "array", "items": ["type": "string"], "description": "Optional provider ids or names to choose between."]], "additionalProperties": false],
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
        ["name": "get_usage_history",
         "title": "AI tool usage history",
         "description": "How high each AI tool's allowance got in each of its recent periods (weeks, days or months), up to the last 26, plus the current period so far and the average peak. Recorded on this Mac by the Leeway menu bar app while it runs; Codex's weeks from before that come from Codex's own logs (source codex_logs). Useful for judging whether this week's usage is unusual or how much headroom is typical.",
         "inputSchema": ["type": "object", "properties": ["provider": ["type": "string", "description": "Optional provider id or name, e.g. claude, codex, gemini, antigravity, grok, grok-bot, muse."]], "additionalProperties": false],
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
    ]

    static func usageObject(_ load: () -> Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: load())) as? [String: Any] ?? [:]
    }
    static func matches(_ p: [String: Any], _ want: String) -> Bool {
        let w = want.lowercased().replacingOccurrences(of: " ", with: "-")
        return (p["id"] as? String) == w || (p["name"] as? String)?.lowercased() == want.lowercased()
    }
    static func text(_ o: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])) ?? Data(), as: UTF8.self)
    }
    static func result(_ structured: [String: Any], isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text(structured)]], "structuredContent": structured, "isError": isError]
    }

    /// One JSON-RPC message in, at most one out (notifications get no reply). Pure apart from `load`, so it's testable.
    static func handle(_ msg: [String: Any], load: () -> Data, history: () -> [String: Any] = { UsageHistory.agentObject(UsageHistory.load()) }) -> [String: Any]? {
        let id = msg["id"]
        guard let method = msg["method"] as? String else { return nil }
        if id == nil { return nil }   // notification, e.g. notifications/initialized
        func reply(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id!, "result": r] }
        func failure(_ code: Int, _ m: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id!, "error": ["code": code, "message": m]] }
        let params = msg["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return reply(["protocolVersion": protocolVersions.contains(asked) ? asked : protocolVersions[0],
                          "capabilities": ["tools": ["listChanged": false]],
                          "serverInfo": ["name": mcpServerName, "title": productName, "version": appVersion],
                          "instructions": "Read-only usage figures for the AI coding tools on this Mac. Call get_usage before starting a large task, or best_available to choose which tool has headroom. get_usage_history shows how high each allowance usually gets."])
        case "ping": return reply([:])
        case "tools/list": return reply(["tools": tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            if name == "get_usage_history" {
                // Doesn't need the live figures, so it doesn't fetch them.
                if args["provider"] != nil && !(args["provider"] is String) {
                    return reply(result(["error": "provider must be a string, e.g. \"claude\"."], isError: true))
                }
                var h = history()
                if let want = args["provider"] as? String, !want.isEmpty {
                    let w = UsageExport.id(want)
                    guard allProviders.contains(where: { UsageExport.id($0.name) == w }) else {
                        return reply(result(["error": "No provider called \(want). Known: \(UsageExport.knownIDs)."], isError: true))
                    }
                    h["windows"] = (h["windows"] as? [[String: Any]] ?? []).filter { ($0["provider_id"] as? String) == w }
                }
                return reply(result(h))
            }
            var usage = usageObject(load)
            var providers = usage["providers"] as? [[String: Any]] ?? []
            switch name {
            case "get_usage":
                if args["provider"] != nil && !(args["provider"] is String) {
                    return reply(result(["error": "provider must be a string, e.g. \"claude\"."], isError: true))
                }
                if let want = args["provider"] as? String, !want.isEmpty {
                    providers = providers.filter { matches($0, want) }
                    if providers.isEmpty { return reply(result(["error": "No provider called \(want). Known: \(UsageExport.knownIDs)."], isError: true)) }
                }
                usage["providers"] = providers
                return reply(result(usage))
            case "best_available":
                // A wrongly typed filter is an error, not "no filter": the agent would otherwise get a tool it ruled out.
                if args["among"] != nil && !(args["among"] is [String]) {
                    return reply(result(["error": "among must be an array of provider names, e.g. [\"claude\", \"codex\"]."], isError: true))
                }
                let among = (args["among"] as? [String]) ?? []
                let unknown = among.filter { want in !providers.contains { matches($0, want) } }
                if !among.isEmpty && unknown.count == among.count {
                    return reply(result(["error": "No provider called \(unknown.joined(separator: ", ")). Known: \(UsageExport.knownIDs)."], isError: true))
                }
                // Older snapshots lack usable_now/paid_only: treat those as usable and free. Within each, current
                // figures before old ones.
                func tier(_ p: [String: Any]) -> Int {
                    let t = (p["usable_now"] as? Bool ?? true) ? ((p["paid_only"] as? Bool ?? false) ? 1 : 0) : 2
                    return t * 2 + ((p["figures_current"] as? Bool ?? true) ? 0 : 1)
                }
                let ranked = providers
                    .filter { ($0["status"] as? String) == "ok" || ($0["status"] as? String) == "stale" }
                    .filter { p in among.isEmpty || among.contains { matches(p, $0) } }
                    .sorted { (tier($0), -($0["remaining_percent"] as? Double ?? 0)) < (tier($1), -($1["remaining_percent"] as? Double ?? 0)) }
                    .map { p -> [String: Any] in ["id": p["id"] ?? "", "name": p["name"] ?? "", "remaining_percent": p["remaining_percent"] ?? NSNull(),
                                                  "resets_at": p["resets_at"] ?? NSNull(), "plan": p["plan"] ?? NSNull(), "status": p["status"] ?? "",
                                                  "usable_now": p["usable_now"] ?? true, "paid_only": p["paid_only"] ?? false,
                                                  "blocked_until": p["blocked_until"] ?? NSNull(), "data_age_seconds": p["data_age_seconds"] ?? NSNull(),
                                                  "figures_current": p["figures_current"] ?? true] }
                let best = ranked.first { ($0["usable_now"] as? Bool) == true }
                let message: String? = ranked.isEmpty ? (among.isEmpty ? "No tool has usage figures yet." : "None of those tools has usage figures on this Mac; see get_usage.")
                    : best == nil ? "Every tool is blocked right now; see blocked_until." : nil
                let note: Any = message ?? NSNull()
                var out: [String: Any] = ["schema_version": usage["schema_version"] ?? UsageExport.schemaVersion, "ranked": ranked, "best": best ?? NSNull(),
                                          "generated_at": usage["generated_at"] ?? NSNull(), "note": note]
                if !unknown.isEmpty { out["unknown_providers"] = unknown }
                return reply(result(out))
            default:
                return failure(-32602, "Unknown tool: \(name)")
            }
        default:
            return failure(-32601, "Method not found: \(method)")
        }
    }

    /// Newline-delimited JSON-RPC on stdin/stdout. Nothing but protocol messages may go to stdout.
    static func serve() -> Never {
        unsetenv("LEEWAY_DEBUG")
        var cache: (at: Date, data: Data)? = nil
        let load: () -> Data = {
            if let c = cache, Date().timeIntervalSince(c.at) < 15 { return c.data }
            let d = UsageExport.current(maxAge: 600)
            cache = (Date(), d)
            return d
        }
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            var out: [String: Any]?
            if let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                out = handle(obj, load: load)
            } else {
                out = ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]
            }
            if let o = out, var d = try? JSONSerialization.data(withJSONObject: o) {
                d.append(0x0A)
                writeStdout(d)
            }
        }
        exit(0)
    }

    static var executable: String { Bundle.main.executablePath ?? "Leeway" }
    /// The settings other apps need, for pasting into tools that have no command for it (Grok Bot, Cursor and others).
    static var configJSON: String {
        text(["mcpServers": [mcpServerName: ["command": executable, "args": ["--mcp"]]]])
    }
}


// MARK: - Self-test: every parser against synthetic responses. No network, files or credentials; the fixtures
// below are invented and must stay that way (check-secrets.sh scans them). Run with --selftest; CI runs it too.

enum SelfTest {
    static var failures = 0
    static var passes = 0
    static func check(_ ok: Bool, _ what: String, line: UInt = #line) {   // no #file: it would embed the build path
        if ok { passes += 1 } else { failures += 1; print("FAIL line \(line): \(what)") }
    }
    static func obj(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }
    static func blank(_ name: String) -> ProviderStatus { ProviderStatus(name: name, short: "?") }

    static func run() -> Int32 {
        // Claude: current `limits` array, 5-hour window excluded from the headline.
        var c = blank("Claude")
        ClaudeProvider.parse(obj("""
        {"limits":[{"kind":"weekly_all","percent":42,"resets_at":"2030-01-02T03:04:05Z"},
                   {"kind":"weekly_scoped","percent":10,"scope":{"model":{"display_name":"Opus"}}},
                   {"kind":"five_hour","percent":80}],
         "seven_day_breakdown":{"rows":[{"display_name":"Claude Code","percent":70},{"display_name":"Chats","percent":30},{"display_name":"Cowork","percent":0}]}}
        """), into: &c)
        check(c.windows.map(\.label) == ["Weekly (all)", "Weekly Opus", "5-hour"], "claude labels \(c.windows.map(\.label))")
        check(c.headline == 42, "claude headline ignores 5-hour: \(String(describing: c.headline))")
        check(c.windows.first?.resetsAt == iso("2030-01-02T03:04:05Z"), "claude reset date")
        check(c.note == "This week: Claude Code 70% · Chats 30%", "claude breakdown note: \(c.note ?? "nil")")
        // Claude: legacy shape.
        var cl = blank("Claude")
        ClaudeProvider.parse(obj(#"{"five_hour":{"utilization":5},"seven_day":{"utilization":33.5}}"#), into: &cl)
        check(cl.windows.map(\.label) == ["5-hour", "Weekly (all)"] && cl.headline == 33.5, "claude legacy")
        var ce = blank("Claude"); ClaudeProvider.parse([:], into: &ce)
        check(ce.windows.isEmpty && (ce.error ?? "").contains("format may have changed"), "claude empty reply is an error, so old figures are kept")

        // Codex: internal plan name mapped, weekly window, notes.
        var x = blank("Codex")
        CodexProvider.parse(obj("""
        {"plan_type":"prolite","email":"someone@example.invalid",
         "rate_limit":{"limit_reached":false,"primary_window":{"used_percent":11,"limit_window_seconds":604800,"reset_at":1893456000},"secondary_window":null},
         "credits":{"has_credits":false,"unlimited":false,"balance":"0"},
         "rate_limit_reset_credits":{"available_count":2},"spend_control":{"reached":false}}
        """), into: &x)
        check(x.plan == "Pro 100" && x.account == "someone@example.invalid" && x.displayPlan == "Pro 100 · someone@example.invalid", "codex plan: \(x.plan ?? "nil")")
        check(x.windows.count == 1 && x.windows[0].label == "Weekly limit" && x.headline == 11, "codex window \(x.windows.map(\.label))")
        check(x.windows[0].resetsAt == Date(timeIntervalSince1970: 1893456000), "codex reset")
        check(x.note == "2 early limit resets left, to use from Codex's usage page", "codex note: \(x.note ?? "nil")")
        var xu = blank("Codex")
        CodexProvider.parse(obj(#"{"plan_type":"enterprise_v2","rate_limit":{"limit_reached":true,"primary_window":{"used_percent":100,"limit_window_seconds":18000}}}"#), into: &xu)
        check(xu.plan == "Enterprise_V2" && xu.windows.first?.label == "5-hour limit" && (xu.note ?? "").hasPrefix("Limit reached"), "codex unknown plan: \(xu.plan ?? "nil") \(xu.note ?? "nil")")

        // Gemini: remaining fraction becomes used percent, sorted by model.
        var g = blank("Gemini")
        GeminiProvider.parse(quota: obj(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0.25},{"modelId":"gemini-flash","remainingFraction":1.0,"resetTime":"2030-01-01T00:00:00Z"},{"remainingFraction":0.5}]}"#), into: &g)
        check(g.windows.map(\.label) == ["flash", "pro"] && g.windows.map(\.usedPercent) == [0, 75], "gemini buckets \(g.windows.map(\.label)) \(g.windows.map(\.usedPercent))")

        // Grok Build: proto JSON omits zero fields, so a missing percent means 0%.
        var k = blank("Grok")
        GrokProvider.parse(billing: obj("""
        {"subscription_tier":"SuperGrok Heavy","config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2030-01-08T00:00:00Z"},
         "onDemandCap":{"val":10},"onDemandUsed":{"val":5},"prepaidBalance":{"val":3.5}}}
        """), into: &k)
        check(k.plan == "SuperGrok Heavy", "grok plan")
        check(k.windows.map(\.label) == ["Weekly limit", "Pay-as-you-go"] && k.windows.map(\.usedPercent) == [0, 50], "grok windows \(k.windows.map(\.usedPercent))")
        check(k.headline == 0, "grok headline ignores pay-as-you-go")
        check(k.note == "Prepaid balance: $3.50" && k.paidBalance == "$3.50 prepaid", "grok prepaid note")

        // Grok Bot: on-demand cap shown but never the headline.
        var b = blank("Grok Bot")
        let bn = GrokBotProvider.parse(usage: obj(#"{"percentUsed":27.3,"nextResetMs":1893456000000,"grokPlanLabel":"Grok Bot Plan","isSandTrial":true,"onDemand":{"usedCents":8006,"limitCents":8000}}"#), into: &b)
        check(b.plan == "Grok Bot Plan (trial)", "grokbot plan")
        check(b.headline == 27.3 && b.windows.last?.usedPercent == 100, "grokbot headline \(String(describing: b.headline))")
        let od = b.windows.last
        check(bn.isEmpty && od?.kind == .spend && od?.money?.used == 80.06 && od?.money?.cap == 80, "grokbot dollars on the on-demand row")
        check(b.availability == .available, "grokbot with included allowance left is available")

        // Muse: undocumented shape; weekly is the headline, the 5-hour window is not.
        var m = blank("Muse")
        MuseProvider.parse(allowance: obj(#"{"tier":"Muse Code Power Usage","window":{"usedPercent":100,"resetsAtMs":1893456000000},"weekly":{"usedPercent":51,"resetsAtMs":1893999999000},"asOfMs":1}"#), into: &m)
        check(m.plan == "Muse Code Power Usage", "muse plan")
        check(Set(m.windows.map(\.label)) == ["5-hour window", "Weekly"] && m.headline == 51, "muse windows \(m.windows.map(\.label)) headline \(String(describing: m.headline))")
        var mf = blank("Muse")
        MuseProvider.parse(allowance: obj(#"{"weekly":{"remainingFraction":0.75}}"#), into: &mf)
        check(mf.windows.first?.usedPercent == 25, "muse fraction")

        // Machine-readable export: no account, correct state and remaining figures.
        var exp = x; exp.fetchedAt = Date(timeIntervalSince1970: 1893456000)
        var miss = blank("Muse"); miss.missing = "not installed"
        let ej = UsageExport.data([exp, miss, k])
        let es = String(decoding: ej, as: UTF8.self)
        check(!es.contains("example.invalid"), "export never contains the account email")
        let eo = (try? JSONSerialization.jsonObject(with: ej)) as? [String: Any]
        let eps = eo?["providers"] as? [[String: Any]] ?? []
        check(eps.count == 3 && eps[0]["id"] as? String == "codex" && eps[0]["remaining_percent"] as? Double == 89 && eps[0]["status"] as? String == "ok", "export codex \(eps.first ?? [:])")
        check(eps[1]["status"] as? String == "not_set_up" && eps[2]["status"] as? String == "ok", "export states")

        check(UsageExport.snapshotURL.path.hasSuffix("/usage.json") && !bundleID.isEmpty, "snapshot path resolves")
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-\(getpid()).json")
        var fresh = x; fresh.fetchedAt = Date()
        try? UsageExport.data([fresh]).write(to: tmp)
        let back = UsageExport.load(from: tmp); try? FileManager.default.removeItem(at: tmp)
        check(back.count == 1 && back[0].short == "X" && back[0].headline == 11 && back[0].plan == "Pro 100" && back[0].account == nil, "snapshot round trip \(back.map(\.name))")

        // MCP: handshake, tool list, both tools, errors, notifications.
        let load = { ej }
        let ini = MCPServer.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]], load: load)
        check(((ini?["result"] as? [String: Any])?["protocolVersion"] as? String) == "2025-03-26", "mcp negotiates the client's version")
        check(MCPServer.handle(["jsonrpc": "2.0", "method": "notifications/initialized"], load: load) == nil, "mcp notifications get no reply")
        let tl = ((MCPServer.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], load: load)?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        check(tl.map { $0["name"] as? String ?? "" } == ["get_usage", "best_available", "get_usage_history"], "mcp tools")
        let gu = (MCPServer.handle(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_usage", "arguments": ["provider": "Codex"]]], load: load)?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        check((gu?["providers"] as? [[String: Any]])?.count == 1, "mcp get_usage filter")
        let ba = (MCPServer.handle(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "best_available", "arguments": [:]]], load: load)?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        check(((ba?["best"] as? [String: Any])?["id"] as? String) == "grok" && (ba?["ranked"] as? [Any])?.count == 2, "mcp best_available ranks grok (100% left) over codex, skips not-set-up \(ba ?? [:])")
        let bad = MCPServer.handle(["jsonrpc": "2.0", "id": 5, "method": "resources/list"], load: load)
        check(((bad?["error"] as? [String: Any])?["code"] as? Int) == -32601, "mcp unknown method")
        let badTool = (MCPServer.handle(["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "get_usage", "arguments": ["provider": "nope"]]], load: load)?["result"] as? [String: Any])?["isError"] as? Bool
        check(badTool == true, "mcp unknown provider is a tool error")

        // Menu bar: compact mode names the tool with the most room, not the exhausted one.
        func mb(_ n: String, _ u: Double) -> ProviderStatus { ProviderStatus(name: n, short: "?", windows: [UsageWindow(label: "w", usedPercent: u, resetsAt: nil)]) }
        let mbt = MenuBarTitle.make([mb("A", 100), mb("B", 20), mb("C", 67)], compact: true).text.string
        // Same terms as the dropdown, whichever way Show Remaining is set.
        check(mbt.contains(String(format: "%.0f%% %@", shownPercent(20), percentWord)) && !mbt.contains("100"), "menu bar shows the most leeway: \(mbt)")

        // Helpers.
        check(windowLabel(seconds: 604800) == "Weekly" && windowLabel(seconds: 18000) == "5-hour", "window labels")
        check(base32Decode("nbswy3dp") == "hello", "base32")
        // Availability: what blocks a tool, what makes it paid-only, and what doesn't count.
        check(xu.windows.first?.kind == .short && xu.headline == nil && xu.blockedUntil == nil && !xu.usableNow, "codex full 5-hour window blocks but isn't the headline")
        var x2 = blank("Codex")
        CodexProvider.parse(obj(#"{"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000,"reset_at":1893456000},"secondary_window":{"used_percent":11,"limit_window_seconds":604800,"reset_at":1893999999}}}"#), into: &x2)
        check(x2.headline == 11 && x2.usableNow && x2.windows.last?.windowSeconds == 604800, "codex weekly is the headline, not the 5-hour window: \(String(describing: x2.headline))")
        check(m.blockedUntil == Date(timeIntervalSince1970: 1893456000) && !m.usableNow, "muse full 5-hour window blocks until it resets")
        let paid = ProviderStatus(name: "P", short: "P", windows: [UsageWindow(label: "a", usedPercent: 100, resetsAt: nil), UsageWindow(label: "s", usedPercent: 40, resetsAt: nil, kind: .spend)])
        check(paid.availability == .paidOnly && paid.usableNow, "exhausted allowance with on-demand left is paid-only")
        let capped = ProviderStatus(name: "P", short: "P", windows: [UsageWindow(label: "a", usedPercent: 100, resetsAt: nil), UsageWindow(label: "s", usedPercent: 100, resetsAt: nil, kind: .spend)])
        check(capped.availability == .blocked(until: nil), "exhausted allowance and spend cap is blocked")

        // Old readings past their reset show as reset; fresh ones within five minutes are left alone.
        let old = ProviderStatus(name: "O", short: "O", windows: [UsageWindow(label: "w", usedPercent: 80, resetsAt: Date().addingTimeInterval(-86400)),
                                                                   UsageWindow(label: "v", usedPercent: 30, resetsAt: Date().addingTimeInterval(-60))]).rolledOver()
        check(old.windows[0].usedPercent == 0 && old.windows[0].assumedReset && old.windows[1].usedPercent == 30, "rollover after reset")

        // Pace: 75% used half way through the week runs out early; 25% doesn't.
        let half = Date().addingTimeInterval(3.5 * 86400)
        let fast = UsageWindow(label: "w", usedPercent: 75, resetsAt: half, windowSeconds: oneWeek)
        let slow = UsageWindow(label: "w", usedPercent: 25, resetsAt: half, windowSeconds: oneWeek)
        check(abs((fast.elapsed() ?? 0) - 0.5) < 0.01 && fast.projectedRunOut() != nil && fast.projectedRunOut()! < half && slow.projectedRunOut() == nil, "pace projection")

        check(String(decoding: formBody([("a", "x+y&z"), ("b", "1/2")]), as: UTF8.self) == "a=x%2By%26z&b=1%2F2", "form encoding")
        check(AppDelegate.needsUser("Claude Code's sign-in has expired. Run `claude` once") && !AppDelegate.needsUser("HTTP 429: slow down") && !AppDelegate.needsUser("The network connection was lost."), "which errors need the user")

        // Agents: a usable tool beats a blocked one with more room, and the export says why.
        let ranked = [ProviderStatus(name: "Codex", short: "X", windows: [UsageWindow(label: "w", usedPercent: 10, resetsAt: nil), UsageWindow(label: "5h", usedPercent: 100, resetsAt: Date().addingTimeInterval(3600), kind: .short)]),
                      ProviderStatus(name: "Grok", short: "K", windows: [UsageWindow(label: "w", usedPercent: 70, resetsAt: nil)])]
        let rload = { UsageExport.data(ranked) }
        let rb = (MCPServer.handle(["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "best_available", "arguments": [:]]], load: rload)?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        let rr = rb?["ranked"] as? [[String: Any]] ?? []
        check((rb?["best"] as? [String: Any])?["id"] as? String == "grok" && rr.last?["usable_now"] as? Bool == false && !(rr.last?["blocked_until"] is NSNull), "best_available skips a blocked tool \(rr)")
        let ew = ((UsageExport.object(ranked)["providers"] as? [[String: Any]])?.first?["windows"] as? [[String: Any]]) ?? []
        check(ew.last?["kind"] as? String == "short", "export window kinds")

        // Snapshot keeps kinds and dollars.
        let stmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-\(getpid()).json")
        try? UsageExport.data([b]).write(to: stmp)
        let sback = UsageExport.load(from: stmp).first
        try? FileManager.default.removeItem(at: stmp)
        check(sback?.windows.last?.kind == .spend && sback?.windows.last?.money?.used == 80.06, "snapshot keeps kinds and dollars")

        // Menu bar: when every tool is full, say when the first comes back instead of "100%".
        let allFull = MenuBarTitle.make([ProviderStatus(name: "A", short: "?", windows: [UsageWindow(label: "w", usedPercent: 100, resetsAt: Date().addingTimeInterval(7200))])], compact: true).text.string
        check(allFull.contains("back in") && !allFull.contains("100"), "menu bar when everything is full: \(allFull)")

        check(isNewer("0.10.0", than: "0.9.2") && !isNewer("0.2.0", than: "0.2.0") && isNewer("1.0", than: "0.9.9-beta") && !isNewer("0.1.1", than: "0.2.0"), "version comparison")
        check(iso("2030-01-02T03:04:05.123Z") != nil && iso("not a date") == nil, "iso dates")
        check(ProviderStatus(name: "n", short: "n", windows: [UsageWindow(label: "a", usedPercent: 99, resetsAt: nil, kind: .spend)]).headline == nil, "non-headline windows never drive the number")

        // Muse: only a refusal's reason counts, not the same sentence inside text a session read.
        let journal = #"""
        {"payload":{"event":{"reason":"429: Subscription quota exhausted. Your usage window resets at 2030-01-02T00:00:00Z."}}}
        {"payload":{"event":{"chunk":"/// \"Subscription quota exhausted. Your usage window resets at 2026-11-02T00:00:00Z.\""}}}
        """#
        check(MuseProvider.refusalResets(in: journal) == [iso("2030-01-02T00:00:00Z")!], "muse ignores the quota sentence in text a session read")

        // 1.0: a full per-model limit doesn't block the tool; per-model-only tools block when every model is full.
        var cs = blank("Claude")
        ClaudeProvider.parse(obj(#"{"limits":[{"kind":"weekly_all","percent":5},{"kind":"weekly_scoped","percent":100,"resets_at":"2030-01-02T03:04:05Z","scope":{"model":{"display_name":"Fable"}}}]}"#), into: &cs)
        check(cs.headline == 5 && cs.availability == .available && cs.windows.last?.scoped == true, "a full Fable limit leaves Claude usable")
        var gs = blank("Gemini")
        GeminiProvider.parse(quota: obj(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0,"resetTime":"2030-01-02T00:00:00Z"},{"modelId":"gemini-flash","remainingFraction":0.5}]}"#), into: &gs)
        check(gs.headline == 100 && gs.availability == .available, "one full Gemini model leaves Gemini usable")
        var ga = blank("Gemini")
        GeminiProvider.parse(quota: obj(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0,"resetTime":"2030-01-02T00:00:00Z"},{"modelId":"gemini-flash","remainingFraction":0,"resetTime":"2030-01-01T00:00:00Z"}]}"#), into: &ga)
        check(ga.blockedUntil == iso("2030-01-01T00:00:00Z"), "every Gemini model full: back when the first resets")

        // An expired sign-in is never the pick, and agents are told it isn't usable.
        var expired = mb("Expired", 5); expired.error = "Claude Code's sign-in has expired. Run `claude` once"
        let pick = MenuBarTitle.make([expired, mb("B", 60)], compact: true).text.string
        check(pick.contains(String(format: "%.0f%%", shownPercent(60))), "menu bar skips a tool whose sign-in expired: \(pick)")
        let xo = (UsageExport.object([expired])["providers"] as? [[String: Any]])?.first ?? [:]
        check(xo["usable_now"] as? Bool == false && xo["error_kind"] as? String == "needs_sign_in", "export: expired sign-in isn't usable \(xo)")
        check(UsageExport.errorKind("HTTP 429: slow down") == "rate_limited" && UsageExport.errorKind("The Internet connection appears to be offline.") == "offline", "error kinds")

        // Empty replies are errors for every provider, so the last good figures stay.
        var xe = blank("Codex"); CodexProvider.parse(obj(#"{"plan_type":"pro"}"#), into: &xe)
        var ke = blank("Grok"); GrokProvider.parse(billing: obj(#"{"subscription_tier":"x"}"#), into: &ke)
        var me = blank("Muse"); MuseProvider.parse(allowance: obj(#"{"tier":"x"}"#), into: &me)
        check(xe.error != nil && ke.error != nil && me.error != nil, "empty Codex, Grok and Muse replies are errors")

        // Gemini's .env, the way dotenv reads it.
        let keys = ["GOOGLE_CLOUD_PROJECT"]
        check(GeminiProvider.envValue("GOOGLE_CLOUD_PROJECT=my-proj", keys: keys) == "my-proj"
              && GeminiProvider.envValue("export GOOGLE_CLOUD_PROJECT = \"my-proj\"", keys: keys) == "my-proj"
              && GeminiProvider.envValue("GOOGLE_CLOUD_PROJECT=my-proj # work", keys: keys) == "my-proj"
              && GeminiProvider.envValue("# GOOGLE_CLOUD_PROJECT=old", keys: keys) == nil
              && GeminiProvider.envValue("GOOGLE_CLOUD_PROJECT_NUMBER=1", keys: keys) == nil, ".env parsing")

        // Privacy helpers.
        let r = redacted("bad token for someone@example.invalid: abcdefghijklmnopqrstuvwxyz0123456789")
        check(!r.contains("example.invalid") && !r.contains("abcdefghijklmnopqrstuvwxyz"), "vendor text redacted: \(r)")
        check(securityQuoted(#"a"b\c"#) == #""a\"b\\c""#, "keychain argument quoting")
        let ptmp = NSTemporaryDirectory() + "leeway-selftest-perm-\(getpid())"
        FileManager.default.createFile(atPath: ptmp, contents: Data("old".utf8), attributes: [.posixPermissions: 0o600])
        try? writeKeepingPermissions(Data("new".utf8), to: ptmp)
        let pm = ((try? FileManager.default.attributesOfItem(atPath: ptmp))?[.posixPermissions] as? NSNumber)?.intValue
        check(pm == 0o600 && FileManager.default.contents(atPath: ptmp) == Data("new".utf8), "credential rewrite keeps 0600")
        try? FileManager.default.removeItem(atPath: ptmp)

        // Restart keeps errors, reset states and per-model limits; agents see the schema version.
        var er = cs; er.error = "Claude Code's sign-in has expired."; er.fetchedAt = Date()
        er.windows[0].assumedReset = true
        let rtmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-r-\(getpid()).json")
        try? UsageExport.data([er]).write(to: rtmp)
        let rback = UsageExport.load(from: rtmp).first
        try? FileManager.default.removeItem(at: rtmp)
        check(rback?.error != nil && rback?.windows.first?.assumedReset == true && rback?.windows.last?.scoped == true, "snapshot keeps errors, resets and per-model limits")
        check(UsageExport.object([])["schema_version"] as? Int == 1, "schema version")
        // Antigravity: the CLI's own /usage JSON. Two groups of models, each with a weekly and a 5-hour limit; the
        // tool can take work while either group has nothing full.
        func agUsage(gWeek: String, g5: String, cWeek: String, c5: String, cReset: String = "1970-01-01T00:00:00Z") -> String {
            #"warming up\n{"conversation_id":"","status":"SUCCESS","response":"…","usage":{"total_tokens":0},"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon)","buckets":[{"id":"gemini-weekly","window":"weekly",\#(gWeek),"reset_time":"2030-03-20T10:00:00Z"},{"id":"gemini-5h","window":"5h",\#(g5),"reset_time":"2030-03-15T15:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly",\#(cWeek),"reset_time":"\#(cReset)"},{"id":"3p-5h","window":"5h",\#(c5),"reset_time":"\#(cReset)"}]},{"name":"Later","buckets":[{"window":"monthly","remaining_fraction":0.5}]}]}}}"#
        }
        var ag = blank("Antigravity")
        AntigravityProvider.parse(agUsage(gWeek: #""remaining_fraction":0.6"#, g5: #""remaining_fraction":0"#, cWeek: #""remaining_fraction":1"#, c5: #""remaining_fraction":1"#), into: &ag)
        check(ag.error == nil && ag.windows.map(\.label) == ["Gemini weekly", "Gemini 5-hour", "Claude/GPT weekly"]
              && ag.windows.map(\.usedPercent).map { $0.rounded() } == [40, 100, 0] && ag.windows[2].resetsAt == nil && ag.windows[1].kind == .short
              && ag.windows[2].group == "Claude and GPT models" && ag.headline.map { $0.rounded() } == 40, "antigravity usage \(ag.windows.map(\.label)) \(String(describing: ag.error))")
        check(ag.availability == .available, "antigravity: one group full, the other free, still usable")
        check(ag.groupModels == ["Gemini Models": ["Gemini 4 Neon", "Gemini 4 Carbon", "Gemini 4 Hydrogen", "Orchestrator (Neon)", "Orchestrator (Carbon)"]],
              "antigravity: a group's models come from its description \(ag.groupModels)")
        check(compactModelList(ag.groupModels["Gemini Models"] ?? []) == "Gemini 4 Neon, Carbon, Hydrogen, Orchestrator (Neon, Carbon)"
              && compactModelList(["Claude Opus 5.5", "Claude Sonnet 5.5"]) == "Claude Opus 5.5, Claude Sonnet 5.5"
              && compactModelList(["Flash"]) == "Flash" && compactModelList(["A (x)", "B 1", "B 2", "A (y)"]) == "A (x), B 1, 2, A (y)",
              "model list shortened without losing a name")
        check(AntigravityProvider.models(in: ["description": "Shared weekly limit. Resets Monday"]) == nil
              && AntigravityProvider.models(in: ["models": ["X 1"], "description": "Models: Y"]) == ["X 1"]
              && AntigravityProvider.models(in: ["description": "Models in this group: Claude Opus 5.5, Claude Sonnet 5.5."]) == ["Claude Opus 5.5", "Claude Sonnet 5.5"],
              "a description that isn't a model list gives none")
        let agRows = providerRows(ag).compactMap { ($0 as? NoteRowView)?.text.string }
        check(agRows == ["Models: Gemini 4 Neon, Carbon, Hydrogen, Orchestrator (Neon, Carbon)"], "model row after its group's last bar \(agRows)")
        var agBoth = blank("Antigravity")
        AntigravityProvider.parse(agUsage(gWeek: #""remaining_fraction":0.6"#, g5: "\"x\":0", cWeek: "\"x\":0", c5: #""remaining_fraction":0.9"#, cReset: "2030-03-18T09:00:00Z"), into: &agBoth)
        check(agBoth.windows[1].usedPercent == 100 && agBoth.availability == .blocked(until: iso("2030-03-15T15:00:00Z")),
              "antigravity: both groups full is blocked until the first is back \(agBoth.availability)")
        var agOut = blank("Antigravity"); AntigravityProvider.parse("Error: You are not logged into Antigravity. Run agy to sign in.", exitCode: 1, into: &agOut)
        var agOdd = blank("Antigravity"); AntigravityProvider.parse(#"{"status":"SUCCESS","command":{"name":"usage","data":{}}}"#, into: &agOdd)
        check(agOut.error.map(AppDelegate.needsUser) == true && agOdd.error.map(UsageExport.errorKind) == "format_changed", "antigravity sign-in and format errors")
        let agBack = UsageExport.load(from: { let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-ag-\(getpid()).json")
                                             try? UsageExport.data([ag]).write(to: u); return u }())
        check(agBack.first?.windows.compactMap(\.group).count == 3 && agBack.first?.availability == .available
              && agBack.first?.groupModels == ag.groupModels, "antigravity groups and their models survive a restart")
        // Tools turned off in Settings › Tools: listed for agents as turned off, with no figures, and never read back.
        let offObj = UsageExport.object([exp, k], off: ["codex", "gemini"])["providers"] as? [[String: Any]] ?? []
        let offIds = offObj.map { $0["id"] as? String ?? "" }
        let offEntry = offObj.first { $0["id"] as? String == "codex" } ?? [:]
        check(offIds.filter { $0 == "codex" }.count == 1 && offIds.contains("gemini") && offEntry["status"] as? String == "turned_off"
              && offEntry["used_percent"] is NSNull && (offEntry["windows"] as? [Any])?.isEmpty == true && offEntry["usable_now"] as? Bool == false,
              "turned-off tools are listed without figures \(offIds)")
        let offTmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-off-\(getpid()).json")
        try? UsageExport.data([exp, k], off: ["gemini"]).write(to: offTmp)
        let offBack = UsageExport.load(from: offTmp)
        try? FileManager.default.removeItem(at: offTmp)
        check(offBack.count == 2 && !offBack.contains { $0.name == "Gemini" }, "turned-off tools aren't read back as figures \(offBack.map(\.name))")

        var setup = blank("Gemini"); setup.needsSetup = true; setup.note = "add a project"
        check(HeaderRowView.state(setup).text == "setup needed" && HeaderRowView.state(blank("Muse")).text == "no figures yet", "setup needed vs no figures yet")
        check(agoShort(Date()) == "<1m", "never \"0m ago\"")
        check(isNewer("1.0.0", than: "1.0.0-rc1") && !isNewer("1.0.0-rc1", than: "1.0.0") && !isNewer("1.0.0-rc2", than: "1.0.0"), "a final release beats its test builds")

        // 1.1: a full short window blocks even when on-demand money is left, and every full window has to reset.
        let soon = Date().addingTimeInterval(3600), later = Date().addingTimeInterval(86400)
        let both = ProviderStatus(name: "P", short: "P", windows: [UsageWindow(label: "w", usedPercent: 100, resetsAt: later),
                                                                   UsageWindow(label: "5h", usedPercent: 100, resetsAt: soon, kind: .short),
                                                                   UsageWindow(label: "s", usedPercent: 10, resetsAt: nil, kind: .spend)])
        check(both.availability == .blocked(until: soon), "full 5-hour window blocks a paying tool until it resets: \(both.availability)")
        var noSpend = both; noSpend.windows.removeLast()
        check(noSpend.availability == .blocked(until: later), "full weekly and 5-hour: back when the later one resets")

        // A failure or an empty answer keeps the last figures, marked old; a sign-in problem keeps its error.
        var good = m; good.fetchedAt = Date().addingTimeInterval(-600)
        var empty = blank("Muse"); empty.plan = "Subscribed"; empty.keepsLast = true; empty.note = "Figures appear after your next Muse prompt"
        let kept = ProviderStatus.merged(empty, over: good)
        check(kept.headline == 51 && kept.plan == "Muse Code Power Usage" && kept.staleSince != nil && kept.error == nil, "muse no-usage reply keeps the figures and plan")
        check(ProviderStatus.merged(empty, over: nil).note == empty.note, "with nothing to keep, the note stays")
        var blip = blank("Muse"); blip.error = "The network connection was lost."
        var signIn = blank("Muse"); signIn.error = "Muse's sign-in has expired"
        check(ProviderStatus.merged(blip, over: good).error == nil && ProviderStatus.merged(signIn, over: good).error != nil, "a blip hides behind old figures, a sign-in problem doesn't")

        // Old figures rank below current ones, in the menu bar and for agents, and say so.
        var oldLots = mb("Old", 5); oldLots.staleSince = Date().addingTimeInterval(-7200)
        let current = mb("Current", 60)
        let pick2 = MenuBarTitle.make([oldLots, current], compact: true).text.string
        check(pick2.contains(String(format: "%.0f%%", shownPercent(60))) && !pick2.contains("old"), "menu bar prefers current figures: \(pick2)")
        check(MenuBarTitle.make([oldLots], compact: true).text.string.contains("old"), "menu bar says when its pick is old")
        // Settings › Menu Bar Shows: the fullest tool, one chosen tool, or the average (naming any full tool).
        let trio = [mb("A", 100), mb("B", 20), mb("C", 67)]
        let fullest = MenuBarTitle.make([mb("B", 20), mb("C", 67)], compact: true, pick: .fullest)
        check(fullest.text.string.contains("67%") && fullest.reason.hasPrefix("C"), "menu bar: fullest tool \(fullest.text.string)")
        let pinned = MenuBarTitle.make(trio, compact: true, pick: .tool("c"))
        check(pinned.text.string.contains("67%") && pinned.reason.contains("chosen"), "menu bar: chosen tool \(pinned.text.string)")
        let gone = MenuBarTitle.make(trio, compact: true, pick: .tool("nope"))
        check(gone.text.string.contains("20%") && gone.reason.contains("no figures"), "menu bar: a chosen tool with no figures falls back to the next one \(gone.reason)")
        let avg = MenuBarTitle.make(trio, compact: true, pick: .average)
        check(avg.text.string.contains("62%") && avg.text.string.contains("avg") && avg.text.string.contains("1 full") && avg.reason.contains("full: A"),
              "menu bar: average, with the full tool named \(avg.text.string)")
        check(MenuBarTitle.make([mb("B", 20), mb("C", 60)], compact: true, pick: .average).text.string.contains("40%"), "menu bar: average of two")

        // 1.4.1: the unified Grok CLI's `_x.ai/account/usage`.
        var gUni = blank("Grok")
        GrokProvider.parse(accountUsage: obj(#"{"kind":"planUsage","plan":"Ultra","period":"weekly","usedPercent":0.2,"resetsAtMs":1893456000000,"onDemand":{"mode":"unlimited","usedCents":1234},"partialFailure":null}"#), into: &gUni)
        check(gUni.plan == "Ultra" && gUni.windows.map(\.label) == ["Weekly limit"] && gUni.headline == 0.2 && gUni.windows[0].windowSeconds == oneWeek
              && gUni.windows[0].resetsAt == Date(timeIntervalSince1970: 1893456000), "grok unified: plan, weekly figure and reset \(gUni.windows)")
        check(gUni.onDemandUncapped && gUni.note == "On-demand use has no cap, $12.34 so far" && gUni.error == nil, "grok unified: uncapped on-demand \(gUni.note ?? "")")
        var gl = blank("Grok")
        GrokProvider.parse(accountUsage: obj(#"{"kind":"planUsage","plan":"Pro","period":"monthly","resetsAtMs":1893456000000,"onDemand":{"mode":"limited","usedCents":500,"limitCents":2000}}"#), into: &gl)
        check(gl.windows.map(\.label) == ["Monthly limit", "On-demand"] && gl.headline == 0 && gl.windows[1].money?.cap == 20 && !gl.onDemandUncapped,
              "grok unified: a missing percent with a reset is 0%, a capped on-demand gets its row \(gl.windows.map(\.label))")
        var gt = blank("Grok"); GrokProvider.parse(accountUsage: obj(#"{"kind":"managedByTeam"}"#), into: &gt)
        var gx = blank("Grok"); GrokProvider.parse(accountUsage: obj(#"{"kind":"somethingNew","usedPercent":5}"#), into: &gx)
        var gn = blank("Grok"); GrokProvider.parse(accountUsage: obj(#"{"kind":"planUsage","plan":"Ultra"}"#), into: &gn)
        check(gt.error == nil && gt.note?.contains("team") == true && UsageExport.errorKind(gx.error ?? "") == "format_changed" && gn.error != nil,
              "grok unified: team-managed is a note; an unknown kind or no figures is a changed format")
        // Grok Bot: the unified plan name, and uncapped on-demand.
        var bu = blank("Grok Bot")
        _ = GrokBotProvider.parse(usage: obj(#"{"percentUsed":3.9,"nextResetMs":1893456000000,"grokPlanLabel":"Grok Bot Plan","unifiedPlanName":"Ultra","onDemand":{"mode":"unlimited","usedCents":0}}"#), into: &bu)
        check(bu.plan == "Ultra" && bu.onDemandUncapped && bu.note == "On-demand use has no cap", "grokbot: unified plan name, uncapped on-demand \(bu.plan ?? "")")
        var fullUncapped = mb("U", 100); fullUncapped.onDemandUncapped = true
        check(fullUncapped.availability == .paidOnly && verdict(fullUncapped)?.text == "paying on-demand", "a full allowance with uncapped on-demand is paid-only, not blocked")

        // Grok and Grok Bot on one allowance: the newer reading on both rows, counted once in summaries.
        let sharedReset = Date().addingTimeInterval(3 * 86400)
        func sh(_ n: String, _ u: Double, reset: Date = sharedReset, ago: TimeInterval = 0) -> ProviderStatus {
            ProviderStatus(name: n, short: "?", windows: [UsageWindow(label: "w", usedPercent: u, resetsAt: reset, windowSeconds: oneWeek)], fetchedAt: Date().addingTimeInterval(-ago))
        }
        var oldBot = sh("Grok Bot", 4, reset: sharedReset.addingTimeInterval(30), ago: 3 * 3600); oldBot.staleSince = oldBot.fetchedAt
        let linked = ProviderStatus.linkShared([sh("Grok", 10), oldBot, sh("Codex", 50)])
        check(linked[1].headline == 10 && linked[1].sharedWith == "Grok" && linked[1].staleSince == nil && linked[0].sharedWith == nil
              && linked[1].note?.hasPrefix("Same allowance as Grok") == true, "shared allowance: Grok Bot takes the CLI's newer figure \(linked[1])")
        check(ProviderStatus.linkShared(linked).map(\.headline) == linked.map(\.headline), "linking twice changes nothing")
        let sAvg = MenuBarTitle.make(linked, compact: true, pick: .average)
        check(sAvg.text.string.contains("30%") && sAvg.reason.contains("share one"), "shared allowance counts once in the average \(sAvg.text.string) \(sAvg.reason)")
        let newerBot = ProviderStatus.linkShared([sh("Grok", 10, ago: 600), sh("Grok Bot", 25)])
        check(newerBot[0].headline == 25 && newerBot[0].note?.contains("Grok Bot") == true, "shared allowance: Grok takes Grok Bot's newer figure")
        var brokenGrok = sh("Grok", 10); brokenGrok.error = "Grok isn't signed in. Run `grok` to sign in."
        let fromBot = ProviderStatus.linkShared([brokenGrok, sh("Grok Bot", 25, ago: 60)])
        check(fromBot[1].headline == 25 && fromBot[0].error != nil
              && MenuBarTitle.make(fromBot, compact: true, pick: .average).text.string.contains("25%"), "a failing Grok never overwrites Grok Bot, and Grok Bot still counts")
        let apart = ProviderStatus.linkShared([sh("Grok", 10), sh("Grok Bot", 25, reset: sharedReset.addingTimeInterval(86400))])
        check(apart[1].sharedWith == nil && apart[1].headline == 25, "different resets: separate allowances")
        let sj = UsageExport.object(linked)["providers"] as? [[String: Any]] ?? []
        check(sj.first { $0["id"] as? String == "grok-bot" }?["shared_with"] as? String == "grok" && sj.first?["shared_with"] is NSNull, "agents see the shared allowance")
        let sURL = URL(fileURLWithPath: NSTemporaryDirectory() + "leeway-shared-\(getpid()).json")
        try? UsageExport.data(ProviderStatus.linkShared([sh("Grok", 10), sh("Grok Bot", 4)]).map { var x = $0; x.onDemandUncapped = true; return x }).write(to: sURL)
        let sBack = UsageExport.load(from: sURL); try? FileManager.default.removeItem(at: sURL)
        check(sBack.first { $0.name == "Grok Bot" }?.sharedWith == "Grok" && sBack.allSatisfy(\.onDemandUncapped), "snapshot keeps the shared allowance and uncapped on-demand")
        var botPaid = sh("Grok Bot", 4); botPaid.paidBalance = "$50 prepaid"
        let paidLink = ProviderStatus.linkShared([sh("Grok", 10), botPaid])
        check(paidLink[0].paidBalance == "$50 prepaid" && paidLink[0].note?.contains("$50 prepaid balance") == true, "Grok's section shows Grok Bot's prepaid balance \(paidLink[0].note ?? "")")
        check(UsageExport.knownIDs.contains("antigravity") && UsageExport.knownIDs.contains("grok-bot"), "MCP errors list every tool \(UsageExport.knownIDs)")

        // 1.4.2: running out at this pace is said in the menu, only when it's well before the reset.
        let weekIn = Date().addingTimeInterval(2 * 86400 + 20 * 3600)
        let hot = UsageWindow(label: "Weekly limit", usedPercent: 96, resetsAt: weekIn, windowSeconds: oneWeek)
        let close = UsageWindow(label: "Gemini weekly", usedPercent: 61, resetsAt: Date().addingTimeInterval(2 * 86400 + 19 * 3600), windowSeconds: oneWeek)
        let hotOut = hot.runOutWarning()
        check(hotOut != nil && hotOut!.timeIntervalSinceNow < 6 * 3600 && close.runOutWarning() == nil, "run-out warning only well before the reset \(String(describing: hotOut))")
        let earlyWeek = UsageWindow(label: "Weekly Fable", usedPercent: 27, resetsAt: Date().addingTimeInterval(5 * 86400 + 19 * 3600), windowSeconds: oneWeek)
        check(earlyWeek.projectedRunOut() != nil && earlyWeek.runOutWarning() == nil, "no run-out line before a quarter of the window has gone")
        func noteTexts(_ rows: [NSView]) -> [String] { rows.compactMap { ($0 as? NoteRowView)?.text.string } }
        let hotRows = noteTexts(providerRows(ProviderStatus(name: "Grok", short: "K", windows: [hot])))
        var hotOld = ProviderStatus(name: "Grok", short: "K", windows: [hot]); hotOld.staleSince = Date().addingTimeInterval(-7200)
        check(hotRows.contains { $0.hasPrefix("At this pace, full in ") } && !noteTexts(providerRows(hotOld)).contains { $0.hasPrefix("At this pace") },
              "the menu says when a tool runs out at this pace, not on old figures \(hotRows)")

        // One section and one alert for a shared allowance.
        let secs = sections(linked)
        check(secs.map(\.status.name) == ["Grok", "Codex"] && secs[0].sharers == ["Grok Bot"], "Grok Bot folds into Grok's section \(secs.map(\.status.name))")
        check(sections(fromBot).count == 2, "a failing Grok doesn't hide Grok Bot's figures")
        let hdr = providerRows(linked[0], sharers: ["Grok Bot"]).first as? HeaderRowView
        check(hdr?.accessibilityLabel()?.hasPrefix("Grok and Grok Bot") == true, "the folded header names both \(hdr?.accessibilityLabel() ?? "")")
        let suite = "leeway-selftest-\(getpid())", tdefs = UserDefaults(suiteName: suite)!
        let before = ProviderStatus.linkShared([sh("Grok", 85), sh("Grok Bot", 85)]), after = ProviderStatus.linkShared([sh("Grok", 92), sh("Grok Bot", 92)])
        let al = AppDelegate.alerts(previous: before, current: after, defaults: tdefs)
        tdefs.removePersistentDomain(forName: suite)
        check(al.count == 1 && al[0].title == "Grok and Grok Bot are at 92%", "one alert for a shared allowance \(al.map(\.title))")

        // Bought usage. Claude's extra usage: a capped monthly budget in the account's currency, or no limit.
        var cx = blank("Claude")
        ClaudeProvider.extraUsage(obj(#"{"is_enabled":true,"monthly_limit":5000,"used_credits":1234,"utilization":24.68,"currency":"GBP","decimal_places":2,"spend_limit_reached":false}"#), into: &cx)
        let cxm = cx.windows.first?.money
        check(cx.windows.first?.label == "Extra usage" && cx.windows.first?.kind == .spend && cxm?.used == 12.34 && cxm?.cap == 50 && cxm?.symbol == "£"
              && UsageRowView.dollarText(cxm!, compact: false) == "£12.34 / £50", "claude extra usage, in pounds \(String(describing: cxm))")
        var cfull = blank("Claude"); cfull.windows = [UsageWindow(label: "Weekly (all)", usedPercent: 100, resetsAt: nil)]
        ClaudeProvider.extraUsage(obj(#"{"is_enabled":true,"monthly_limit":5000,"used_credits":1234,"currency":"GBP","decimal_places":2}"#), into: &cfull)
        check(cfull.availability == .paidOnly && verdict(cfull)?.text == "paying · £12.34 of £50", "claude full with extra usage left is paying \(verdict(cfull)?.text ?? "")")
        var cnolimit = blank("Claude"); ClaudeProvider.extraUsage(obj(#"{"is_enabled":true,"monthly_limit":null,"used_credits":250,"currency":"USD"}"#), into: &cnolimit)
        var coff = blank("Claude"); ClaudeProvider.extraUsage(obj(#"{"is_enabled":false,"monthly_limit":null,"used_credits":null}"#), into: &coff)
        check(cnolimit.onDemandUncapped && cnolimit.note == "Extra usage is on with no monthly limit, $2.50 so far" && coff.windows.isEmpty && !coff.onDemandUncapped && coff.note == nil,
              "claude extra usage with no limit, and switched off \(cnolimit.note ?? "")")
        // Codex credits carry on past a full week; their overage limit or a spend control stops them.
        var xc = blank("Codex")
        CodexProvider.parse(obj(#"{"plan_type":"pro","rate_limit":{"limit_reached":true,"secondary_window":{"used_percent":100,"limit_window_seconds":604800,"reset_at":1893456000}},"credits":{"has_credits":true,"balance":"120","unlimited":false}}"#), into: &xc)
        check(xc.paidBalance == "120 credits" && xc.availability == .paidOnly && verdict(xc)?.text == "paying · 120 credits left", "codex credits after a full week \(verdict(xc)?.text ?? "")")
        var xOver = blank("Codex")
        CodexProvider.parse(obj(#"{"rate_limit":{"secondary_window":{"used_percent":100,"limit_window_seconds":604800,"reset_at":1893456000}},"credits":{"has_credits":true,"balance":"120","overage_limit_reached":true}}"#), into: &xOver)
        check(xOver.paidBalance == nil && { if case .blocked = xOver.availability { return true }; return false }(), "codex credits past their overage limit don't count")
        // Grok Bot's prepaid balance; agents see it, and the snapshot keeps it and any currency.
        var bp = blank("Grok Bot")
        _ = GrokBotProvider.parse(usage: obj(#"{"percentUsed":100,"nextResetMs":1893456000000,"grokPlanLabel":"Grok Bot Plan","prepaidBalanceCents":500}"#), into: &bp)
        check(bp.paidBalance == "$5 prepaid" && bp.availability == .paidOnly, "grokbot prepaid balance \(bp.paidBalance ?? "")")
        let pURL = URL(fileURLWithPath: NSTemporaryDirectory() + "leeway-paid-\(getpid()).json")
        try? UsageExport.data([cx, bp]).write(to: pURL)
        let pj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: pURL))) as? [String: Any]
        let pBack = UsageExport.load(from: pURL); try? FileManager.default.removeItem(at: pURL)
        let pw = ((pj?["providers"] as? [[String: Any]])?.first?["windows"] as? [[String: Any]])?.first
        check(pw?["currency"] as? String == "GBP" && pw?["spend_amount"] as? Double == 12.34 && pw?["spend_usd"] == nil, "non-USD spend isn't labelled USD \(pw ?? [:])")
        check(pBack.first?.windows.first?.money?.currency == "GBP" && pBack.last?.paidBalance == "$5 prepaid", "snapshot keeps the currency and the prepaid balance")
        // Full with nothing bought: where to buy more, for tools that sell it.
        let fullClaude = ProviderStatus(name: "Claude", short: "C", windows: [UsageWindow(label: "Weekly (all)", usedPercent: 100, resetsAt: Date().addingTimeInterval(86400))])
        let buyRow = providerRows(fullClaude).compactMap { $0 as? NoteRowView }.first { $0.text.string.hasPrefix("Need it sooner?") }
        check(buyRow?.link?.host == "claude.ai" && !noteTexts(providerRows(cfull)).contains { $0.hasPrefix("Need it sooner?") }
              && !noteTexts(providerRows(ProviderStatus(name: "Muse", short: "M", windows: [UsageWindow(label: "Weekly", usedPercent: 100, resetsAt: nil)]))).contains { $0.hasPrefix("Need it sooner?") },
              "a full tool links to buying more; not while paying, and not for tools that don't sell it")

        // Muse: a refusal days before its reset is the weekly allowance; Muse's saved subscription flag isn't the plan.
        let seenAt = Date()
        check(MuseProvider.exhausted(reset: seenAt.addingTimeInterval(3 * 86400), seen: seenAt).label == "Weekly"
              && MuseProvider.exhausted(reset: seenAt.addingTimeInterval(2 * 3600), seen: seenAt).label == "Usage window", "muse full row is labelled by its window")
        var assumed = mb("Assumed", 0); assumed.windows[0].assumedReset = true
        check(assumed.uncertain() && !current.uncertain(), "an assumed reset isn't a current figure")
        check(HeaderRowView.state(oldLots).text.hasSuffix("old") && HeaderRowView.state(oldLots).color == .secondaryLabelColor, "old figures keep their number, in grey: \(HeaderRowView.state(oldLots).text)")
        let oload = { UsageExport.data([ProviderStatus(name: "Codex", short: "X", windows: [UsageWindow(label: "w", usedPercent: 5, resetsAt: nil)], staleSince: Date().addingTimeInterval(-7200)),
                                        ProviderStatus(name: "Grok", short: "K", windows: [UsageWindow(label: "w", usedPercent: 60, resetsAt: nil)])]) }
        let ob = (MCPServer.handle(["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "best_available", "arguments": [:]]], load: oload)?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        check((ob?["best"] as? [String: Any])?["id"] as? String == "grok" && ob?["schema_version"] as? Int == 1, "best_available prefers current figures and has a schema version \(ob ?? [:])")

        // best_available: a wrongly typed filter or only unknown names is an error, not "no filter".
        func call(_ args: [String: Any]) -> [String: Any]? { MCPServer.handle(["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": ["name": "best_available", "arguments": args]], load: load)?["result"] as? [String: Any] }
        check(call(["among": "codex"])?["isError"] as? Bool == true && call(["among": ["nope"]])?["isError"] as? Bool == true, "best_available rejects a bad filter")
        let partly = call(["among": ["codex", "nope"]])?["structuredContent"] as? [String: Any]
        check((partly?["unknown_providers"] as? [String]) == ["nope"] && (partly?["ranked"] as? [Any])?.count == 1, "best_available names unknown providers")

        // Parsers: an unrecognised Grok reply and a Codex window with no length.
        var kr = blank("Grok"); GrokProvider.parse(billing: obj(#"{"config":{"somethingNew":{"val":3}}}"#), into: &kr)
        check(kr.error != nil && kr.windows.isEmpty, "an unrecognised Grok reply isn't 0% used")
        var xn = blank("Codex"); CodexProvider.parse(obj(#"{"rate_limit":{"primary_window":{"used_percent":30}}}"#), into: &xn)
        check(xn.windows.first?.label == "Usage limit" && xn.headline == 30, "codex window with no length: \(xn.windows.map(\.label))")
        var bb = blank("Grok Bot"); _ = GrokBotProvider.parse(usage: obj(#"{"grokPlanLabel":"x"}"#), into: &bb)
        check(bb.error != nil, "a Grok Bot reading with no figure is an error, so old figures stay")

        // Week-old figures stay for agents (Grok Bot's own reading can be that old).
        var weekOld = b; weekOld.fetchedAt = Date().addingTimeInterval(-9 * 86400)
        let wtmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-w-\(getpid()).json")
        try? UsageExport.data([weekOld]).write(to: wtmp)
        let wback = UsageExport.load(from: wtmp); try? FileManager.default.removeItem(at: wtmp)
        check(wback.count == 1 && wback[0].uncertain(), "nine-day-old figures are kept, as old")

        // A credential file others could read is made private when rewritten.
        let otmp = NSTemporaryDirectory() + "leeway-selftest-open-\(getpid())"
        FileManager.default.createFile(atPath: otmp, contents: Data("old".utf8), attributes: [.posixPermissions: 0o644])
        try? writeKeepingPermissions(Data("new".utf8), to: otmp)
        check(((try? FileManager.default.attributesOfItem(atPath: otmp))?[.posixPermissions] as? NSNumber)?.intValue == 0o600, "rewrite drops group and other access")
        try? FileManager.default.removeItem(atPath: otmp)

        // Wording around a reset, and dollars that fit.
        check(backIn(Date().addingTimeInterval(-30)) == "resetting…" && UsageRowView.resetText(Date()) == "↻ resetting…" && backIn(Date().addingTimeInterval(7200)).hasPrefix("back in"), "resetting, not \"back in now\"")
        check(UsageRowView.dollarText(.init(used: 1234, cap: 5000), compact: true) == "$1.2k/$5k", "compact dollars")
        check(!agentRun || !allowTokenRefresh, "agents never renew sign-ins")

        // Usage history: one peak per period, only from fresh allowance readings.
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        func hs(_ used: Double, resetIn: TimeInterval, at: Date, kind: UsageWindow.Kind = .allowance, label: String = "Weekly limit", error: String? = nil, stale: Bool = false, assumed: Bool = false) -> ProviderStatus {
            var st = ProviderStatus(name: "Codex", short: "X")
            st.windows = [UsageWindow(label: label, usedPercent: used, resetsAt: at.addingTimeInterval(resetIn), kind: kind, windowSeconds: oneWeek, assumedReset: assumed)]
            st.fetchedAt = at; st.error = error; if stale { st.staleSince = at }
            return st
        }
        var hstore = UsageHistory.record([hs(20, resetIn: 3 * oneDay, at: t0)], into: [:], at: t0)
        let t1 = t0.addingTimeInterval(oneDay)
        hstore = UsageHistory.record([hs(35, resetIn: 2 * oneDay + 40, at: t1)], into: hstore, at: t1)   // reset time wobbles by 40s
        let hk = UsageHistory.key("Codex", "Weekly limit")
        check(hk == "codex/Weekly limit" && hstore[hk]?.periods.count == 1 && hstore[hk]?.periods.first?.peak == 35, "history: one period, highest figure \(String(describing: hstore[hk]))")
        // Last week's 100% sent with the new week's reset time, then the real figure: the 100% doesn't stick.
        var lag = UsageHistory.record([hs(100, resetIn: oneWeek - 60, at: t0)], into: [:], at: t0)
        lag = UsageHistory.record([hs(1, resetIn: oneWeek - 360, at: t0.addingTimeInterval(300))], into: lag, at: t0.addingTimeInterval(300))
        lag = UsageHistory.record([hs(3, resetIn: oneWeek - 660, at: t0.addingTimeInterval(600))], into: lag, at: t0.addingTimeInterval(600))
        lag = UsageHistory.record([hs(1, resetIn: oneWeek - 960, at: t0.addingTimeInterval(900))], into: lag, at: t0.addingTimeInterval(900))   // rounding jitter
        check(lag[hk]?.periods.map(\.peak) == [3], "history: a figure carried over a reset is replaced \(String(describing: lag[hk]?.periods.map(\.peak)))")
        // Reset early (a plan change), with the old week's figure sent once with the new reset time: the old week
        // is kept, ending where the new one began, and the new week starts from its real figure.
        var early = UsageHistory.record([hs(99, resetIn: 4 * oneDay, at: t0)], into: [:], at: t0)
        let te = t0.addingTimeInterval(7200), newEnd = te.addingTimeInterval(oneWeek)
        early = UsageHistory.record([hs(100, resetIn: oneWeek, at: te)], into: early, at: te)
        early = UsageHistory.record([hs(1, resetIn: newEnd.timeIntervalSince(te.addingTimeInterval(300)), at: te.addingTimeInterval(300))], into: early, at: te.addingTimeInterval(300))
        let (epast, ecur) = UsageHistory.split(early[hk], at: te.addingTimeInterval(300))
        check(epast.map(\.peak) == [100] && epast.first.map { abs($0.end.timeIntervalSince(te)) < 1 } == true && ecur?.peak == 1 && ecur?.end == newEnd,
              "history: an early reset keeps the old week \(String(describing: early[hk]?.periods))")
        var early2 = UsageHistory.record([hs(99, resetIn: 4 * oneDay, at: t0)], into: [:], at: t0)
        early2 = UsageHistory.record([hs(2, resetIn: oneWeek, at: te)], into: early2, at: te)   // same, in one reading
        check(UsageHistory.split(early2[hk], at: te).past.map(\.peak) == [99] && early2[hk]?.periods.last?.peak == 2, "history: an early reset in one reading")
        // Errors, old figures, assumed resets and short windows record nothing.
        let t2 = t1.addingTimeInterval(3600)
        let ignored = UsageHistory.record([hs(90, resetIn: oneDay, at: t2, error: "HTTP 500"), hs(91, resetIn: oneDay, at: t2, stale: true),
                                           hs(92, resetIn: oneDay, at: t2, assumed: true), hs(93, resetIn: 3600, at: t2, kind: .short, label: "5-hour")], into: hstore, at: t2)
        check(ignored == hstore, "history ignores errors, old figures, assumed resets and short windows")
        // After the reset, a new period; the old one is finished.
        let t3 = t0.addingTimeInterval(3 * oneDay + 3600)
        hstore = UsageHistory.record([hs(5, resetIn: oneWeek - 3600, at: t3)], into: hstore, at: t3)
        let (hpast, hcur) = UsageHistory.split(hstore[hk], at: t3)
        check(hpast.map(\.peak) == [35] && hcur?.peak == 5, "history: new period after the reset \(hpast) \(String(describing: hcur))")
        // A window whose reset slides forward with every reading stays one period.
        var slide: UsageHistory.Store = [:]
        for i in 0..<10 { let at = t0.addingTimeInterval(Double(i) * 1800); slide = UsageHistory.record([hs(Double(i), resetIn: oneWeek, at: at)], into: slide, at: at) }
        check(slide[hk]?.periods.count == 1 && slide[hk]?.periods.first?.peak == 9, "history: a sliding reset is one period")
        // Capped at 26 periods.
        var many: UsageHistory.Store = [:]
        for i in 0..<30 { let at = t0.addingTimeInterval(Double(i) * oneWeek); many = UsageHistory.record([hs(Double(i), resetIn: oneWeek - 60, at: at)], into: many, at: at) }
        check(many[hk]?.periods.count == UsageHistory.maxPeriods && many[hk]?.periods.first?.peak == 4, "history keeps the last 26 periods")
        // Saved privately and read back.
        let htmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-h-\(getpid()).json")
        UsageHistory.save(hstore, to: htmp)
        let hback = UsageHistory.load(from: htmp)
        let hperm = ((try? FileManager.default.attributesOfItem(atPath: htmp.path))?[.posixPermissions] as? NSNumber)?.intValue
        try? FileManager.default.removeItem(at: htmp)
        check(hback[hk]?.periods.map(\.peak) == [35, 5] && hback[hk]?.windowSeconds == oneWeek && hperm == 0o600, "history file round trip, owner-only \(String(describing: hperm))")
        // Agents' view.
        let ho = UsageHistory.agentObject(hstore, enabled: true, at: t3)
        let hw = (ho["windows"] as? [[String: Any]])?.first
        check(hw?["provider_id"] as? String == "codex" && hw?["window"] as? String == "Weekly limit" && hw?["unit"] as? String == "week" && hw?["average_peak_percent"] as? Double == 35
              && (hw?["periods"] as? [[String: Any]])?.map { $0["finished"] as? Bool ?? false } == [true, false], "history for agents \(ho)")
        check(UsageHistory.agentObject([:], enabled: false)["note"] as? String != nil, "history says when it's turned off")
        let hcall = { (args: [String: Any]) in (MCPServer.handle(["jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": ["name": "get_usage_history", "arguments": args]], load: { Data() }, history: { ho })?["result"] as? [String: Any]) }
        check(((hcall(["provider": "codex"])?["structuredContent"] as? [String: Any])?["windows"] as? [Any])?.count == 1
              && ((hcall(["provider": "claude"])?["structuredContent"] as? [String: Any])?["windows"] as? [Any])?.count == 0, "mcp get_usage_history filters by provider")
        check(hcall(["provider": "nope"])?["isError"] as? Bool == true && hcall(["provider": 3])?["isError"] as? Bool == true, "mcp get_usage_history rejects unknown or mistyped providers")
        // Codex's earlier weeks from its logs: weekly readings only, grouped by reset time, a week reset early ends
        // where the next began, and only weeks before what Leeway recorded are added.
        func clog(_ ts: String, _ used: Double, _ resets: Double, minutes: Int = 10080, slot: String = "primary") -> Data {
            Data(#"{"timestamp":"\#(ts)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"\#(slot)":{"used_percent":\#(used),"window_minutes":\#(minutes),"resets_at":\#(Int(resets))}}}}"#.utf8)
        }
        let w1 = 1_900_000_000.0, w2 = w1 + 5 * oneDay   // the second week's reset is 5 days later: reset early
        let creadings = [clog("2030-03-10T10:00:00Z", 30, w1), clog("2030-03-11T10:00:00Z", 72, w1 + 1), clog("2030-03-11T11:00:00Z", 80, w1, minutes: 300),
                         clog("2030-03-16T10:00:00Z", 10, w2, slot: "secondary"), clog("2030-03-18T10:00:00Z", 44, w2), Data("not json".utf8)].compactMap(UsageHistory.codexWeeklyReading)
        let cweeks = UsageHistory.codexWeeks(creadings)
        check(creadings.count == 4 && cweeks.map(\.peak) == [72, 44] && cweeks[0].end == Date(timeIntervalSince1970: w2 - oneWeek) && cweeks.allSatisfy(\.fromLogs),
              "codex log weeks \(cweeks)")
        let cnow = Date(timeIntervalSince1970: w2 + oneDay)
        let filled = UsageHistory.backfill(cweeks, key: hk, into: [:], at: cnow)
        check(filled[hk]?.periods.map(\.peak) == [72, 44] && filled[hk]?.windowSeconds == oneWeek, "codex weeks fill an empty history")
        let recorded = UsageHistory.record([hs(5, resetIn: oneWeek - 3600, at: cnow)], into: [:], at: cnow)   // Leeway's own week began after w2
        check(UsageHistory.backfill(cweeks, key: hk, into: recorded, at: cnow)[hk]?.periods.map(\.peak) == [72, 44, 5], "codex weeks go before Leeway's own")
        let mid = UsageHistory.record([hs(50, resetIn: oneDay, at: Date(timeIntervalSince1970: w2 - oneDay))], into: [:], at: Date(timeIntervalSince1970: w2 - oneDay))   // Leeway saw the second week itself
        check(UsageHistory.backfill(cweeks, key: hk, into: mid, at: cnow)[hk]?.periods.map(\.peak) == [72, 50], "codex weeks never overlap Leeway's own")
        let ctmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("leeway-selftest-c-\(getpid())")
        try? FileManager.default.createDirectory(at: ctmp.appendingPathComponent("2030/03/11"), withIntermediateDirectories: true)
        try? (Data("{}\n".utf8) + clog("2030-03-11T10:00:00Z", 72, w1) + Data("\n{\"other\":1}\n".utf8) + clog("2030-03-18T10:00:00Z", 44, w2)).write(to: ctmp.appendingPathComponent("2030/03/11/rollout-x.jsonl"))
        let fromFiles = UsageHistory.codexLogReadings(dir: ctmp.path, at: Date())
        try? FileManager.default.removeItem(at: ctmp)
        check(fromFiles.map(\.used).sorted() == [44, 72], "codex log files are read \(fromFiles.map(\.used))")
        UsageHistory.save(filled, to: htmp)
        check(UsageHistory.load(from: htmp)[hk]?.periods.allSatisfy(\.fromLogs) == true, "weeks from Codex's logs stay marked")
        try? FileManager.default.removeItem(at: htmp)

        // The row: once something's recorded, saying when the first period shows until one has finished; under the
        // tool-wide allowance, not a per-model one.
        let hfirst = HistoryRowView.make(UsageHistory.Series(windowSeconds: oneWeek, periods: [.init(end: Date().addingTimeInterval(3600), peak: 9, lastSeen: Date())]))
        check(hfirst?.label == "Past weeks" && hfirst?.summary.hasPrefix("shown from ") == true, "history row before a week has finished \(hfirst?.summary ?? "nil")")
        check(HistoryRowView.make(UsageHistory.Series(windowSeconds: oneWeek, periods: [])) == nil && HistoryRowView.make(nil) == nil
              && HistoryRowView.make(UsageHistory.Series(windowSeconds: oneWeek, periods: [.init(end: Date().addingTimeInterval(oneWeek), peak: 0, lastSeen: Date())])) == nil,
              "no history row with nothing recorded or used")
        let hone = HistoryRowView.make(UsageHistory.Series(windowSeconds: oneWeek, periods: [.init(end: Date().addingTimeInterval(-60), peak: 79, lastSeen: Date().addingTimeInterval(-120)),
                                                                                            .init(end: Date().addingTimeInterval(oneWeek), peak: 0, lastSeen: Date())]))
        check(hone?.label == "Last week" && hone?.summary == (showRemaining ? "had 21% left" : "reached 79%"), "one past week isn't 'usually' \(hone?.summary ?? "nil")")
        let hnow = Date()
        let hser = UsageHistory.Series(windowSeconds: oneWeek, periods: [.init(end: hnow.addingTimeInterval(-oneWeek), peak: 60, lastSeen: hnow.addingTimeInterval(-oneWeek)),
                                                                        .init(end: hnow.addingTimeInterval(-60), peak: 80, lastSeen: hnow.addingTimeInterval(-120)),
                                                                        .init(end: hnow.addingTimeInterval(oneWeek), peak: 10, lastSeen: hnow)])
        let hrow = HistoryRowView.make(hser)
        check(hrow?.label == "Past 2 weeks" && hrow?.average == 70 && hrow?.current?.peak == 10, "history row \(hrow?.label ?? "nil")")
        var hc = blank("Claude")
        hc.windows = [UsageWindow(label: "Weekly (all)", usedPercent: 40, resetsAt: hnow.addingTimeInterval(oneDay)), UsageWindow(label: "Weekly Opus", usedPercent: 10, resetsAt: hnow.addingTimeInterval(oneDay), scoped: true)]
        let hrows = providerRows(hc, history: [UsageHistory.key("Claude", "Weekly (all)"): hser, UsageHistory.key("Claude", "Weekly Opus"): hser])
        check(hrows.count == 4 && hrows[2] is HistoryRowView, "history row under the tool-wide allowance only \(hrows.map { String(describing: type(of: $0)) })")
        // Before a first finished week, one line at the bottom of the menu instead of a row under each tool.
        let hwait = UsageHistory.Series(windowSeconds: oneWeek, periods: [.init(end: hnow.addingTimeInterval(oneDay), peak: 9, lastSeen: hnow)])
        let wstore = [UsageHistory.key("Claude", "Weekly (all)"): hwait]
        check(providerRows(hc, history: wstore).count == 3 && providerRows(hc, history: wstore, firstWeekRows: true).count == 4
              && historyAwaited([hc], history: wstore) && !historyAwaited([hc], history: [UsageHistory.key("Claude", "Weekly (all)"): hser]),
              "first-week history is one line in the menu, not a row per tool")
        check(UsageHistory.unit(oneDay) == "day" && UsageHistory.unit(30 * oneDay) == "month" && UsageHistory.unit(nil) == "period", "history units")

        print("selftest: \(passes) passed, \(failures) failed (\(ProcessInfo.processInfo.machineHardwareName))")
        return failures == 0 ? 0 : 1
    }
}

extension ProcessInfo {
    var machineHardwareName: String {
        var u = utsname(); uname(&u)
        return withUnsafePointer(to: &u.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    }
}

if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run()) }

if CommandLine.arguments.contains("--mcp") { MCPServer.serve() }

if CommandLine.arguments.contains("--json") {
    // Same JSON the MCP server returns. --live skips the menu bar app's snapshot.
    let d = CommandLine.arguments.contains("--live") ? UsageExport.data(fetchAll(), off: ToolChoice.off) : UsageExport.current()
    writeStdout(d + Data("\n".utf8))
    exit(0)
}

if CommandLine.arguments.contains("--mcp-config") { print(MCPServer.configJSON); exit(0) }

if CommandLine.arguments.contains("--history") {
    // Same JSON as the MCP tool get_usage_history.
    let d = (try? JSONSerialization.data(withJSONObject: UsageHistory.agentObject(UsageHistory.load()), options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    writeStdout(d + Data("\n".utf8)); exit(0)
}

if CommandLine.arguments.contains("--setup") {
    // Headless version of the Setup Check window.
    print(AppDelegate.setupReport(fetchAll()))
    exit(0)
}

if CommandLine.arguments.contains("--print") {
    // Headless check: fetch every provider (or just the letters/names given, e.g. `--print B M`) and print what the menu would show.
    let only = Set(CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }.map { $0.uppercased() })
    for p in allProviders where only.isEmpty || only.contains(p.short.uppercased()) || only.contains(p.name.uppercased()) {
        let s = p.fetch()
        print("[\(s.name)] plan=\(s.plan ?? "-") headline=\(s.headline.map { String(format: "%.0f%%", $0) } ?? "-")")
        for w in s.windows { print("   \(w.label): \(String(format: "%.0f", w.usedPercent))% \(w.resetsAt.map(UsageRowView.resetText) ?? "")") }
        if let m = s.missing { print("   not set up: \(m)") }
        if let e = s.error { print("   ERROR: \(e)") }
        if let n = s.note { print("   note: \(n)") }
    }
    exit(0)
}

// macOS fills the menu bar from the right and drops whatever doesn't fit beside a MacBook notch; a new item
// lands leftmost, i.e. first to go. Claim a slot well inside the right-hand area unless the user has dragged
// the item somewhere themselves (⌘-drag), which macOS stores under this same key.
/// "Launch at Login" is a classic launchd agent at ~/Library/LaunchAgents/<bundle id>.plist: RunAtLoad
/// starts it at login and KeepAlive relaunches it after a crash (a clean Quit, exit 0, stays quit).
/// An SMAppService agent was tried first, but launchd pins those to a code requirement that, for an ad-hoc
/// signed app, is the binary's hash: every rebuild made launchd refuse to spawn it (exit 78, EX_CONFIG) in a loop.

enum LoginAgent {
    static let label = bundleID
    static let plistPath = home("Library/LaunchAgents/\(label).plist")
    static var domain: String { "gui/\(getuid())" }
    static var target: String { "\(domain)/\(label)" }
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistPath) }
    static var isLoaded: Bool { run("/bin/launchctl", ["print", target]).0 == 0 }
    @discardableResult static func launchctl(_ args: [String]) -> (Int32, String) { run("/bin/launchctl", args) }

    /// Where the app is running from, if that's somewhere a login item can't sensibly point: macOS "translocates"
    /// quarantined apps opened straight from Downloads to a random read-only path, and a disk image unmounts.
    static var unsuitableLocation: String? {
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") { return "macOS is running Leeway from a temporary copy because it was opened where it was downloaded." }
        if path.hasPrefix("/Volumes/") { return "Leeway is running from a disk image." }
        return nil
    }
    /// The executable the installed launch agent starts, if any.
    static var installedProgram: String? {
        guard let d = FileManager.default.contents(atPath: plistPath),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return nil }
        return (p["ProgramArguments"] as? [String])?.first
    }

    static func enable() throws {
        if let why = unsuitableLocation {
            throw NSError(domain: "LoginAgent", code: 1, userInfo: [NSLocalizedDescriptionKey: why + " Move Leeway to your Applications folder, open it from there, then turn on Launch at Login."])
        }
        guard let exe = Bundle.main.executablePath else { return }
        let plist: [String: Any] = [
            "Label": label, "ProgramArguments": [exe], "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], "ProcessType": "Interactive", "ThrottleInterval": 5,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(atPath: home("Library/LaunchAgents"), withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        launchctl(["enable", target])
        if isLoaded { launchctl(["kickstart", target]) }
        else {
            let (c, out) = launchctl(["bootstrap", domain, plistPath])
            if c != 0 { throw NSError(domain: "LoginAgent", code: Int(c), userInfo: [NSLocalizedDescriptionKey: out.trimmingCharacters(in: .whitespacesAndNewlines)]) }
        }
    }
    /// Stops launching at login and crash-relaunching. The job stays loaded until logout, so this copy keeps running.
    static func disable() {
        try? FileManager.default.removeItem(atPath: plistPath)
        launchctl(["disable", target])
    }
}
let launchedByAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == LoginAgent.label
let headlessRun = ["--print", "--setup", "--selftest", "--json", "--history", "--mcp", "--mcp-config", "--login", "--render-marks", "--render-icon", "--render-preview", "--render-menubar"].contains { CommandLine.arguments.contains($0) }

// Must come after LoginAgent and its globals: top-level code runs in file order, and touching a global before its
// line has run crashes (this handler once sat above them and segfaulted).
if let i = CommandLine.arguments.firstIndex(of: "--login"), i + 1 < CommandLine.arguments.count {
    // `--login on|off`: toggle Launch at Login from the command line.
    do {
        switch CommandLine.arguments[i + 1] {
        case "on": try LoginAgent.enable()
        case "off": LoginAgent.disable()
        default: break   // "status"
        }
        print("Launch at Login: \(LoginAgent.isEnabled ? "enabled" : "disabled"), launchd job \(LoginAgent.isLoaded ? "loaded" : "not loaded")")
        exit(0)
    } catch { print("Failed: \(error)"); exit(1) }
}

// Single instance. The launchd-managed copy is the one that must survive, so it displaces any other;
// a manual launch defers to a running copy. Exit 0 so launchd doesn't count it as a crash.
if !headlessRun {
    let me = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { $0.processIdentifier != me }
    if !others.isEmpty {
        if launchedByAgent { others.forEach { $0.terminate() }; Thread.sleep(forTimeInterval: 0.5) }
        else { exit(0) }
    }
}

// The app was moved since Launch at Login was turned on: point the agent at where it lives now.
if !headlessRun && LoginAgent.isEnabled, LoginAgent.unsuitableLocation == nil,
   let exe = Bundle.main.executablePath, LoginAgent.installedProgram != exe {
    LoginAgent.launchctl(["bootout", LoginAgent.target])
    try? LoginAgent.enable()
}

// A manual launch (e.g. `open` after a rebuild) while the agent is enabled hands over to a launchd-managed copy,
// so the keep-alive covers whatever is running. Rate-limited in case the agent detection is ever wrong.
if !launchedByAgent && !headlessRun && LoginAgent.isEnabled {
    let key = "lastAgentHandover"
    let last = UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast
    if Date().timeIntervalSince(last) > 600 {
        UserDefaults.standard.set(Date(), forKey: key)
        if LoginAgent.isLoaded { LoginAgent.launchctl(["kickstart", LoginAgent.target]) } else { try? LoginAgent.enable() }
    }
}

let statusAutosaveName = "Leeway"
let positionKey = "NSStatusItem Preferred Position \(statusAutosaveName)"
if UserDefaults.standard.object(forKey: positionKey) == nil { UserDefaults.standard.set(330, forKey: positionKey) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
