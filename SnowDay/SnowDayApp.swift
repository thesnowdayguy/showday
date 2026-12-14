import SwiftUI
import AlarmKit
import AppIntents
import BackgroundTasks
import WebKit
import AVFoundation

struct SnowMeta: AlarmMetadata {}
struct Entry: Codable { var id: UUID; var date: Date; var title: String }
struct Config: Codable {
    var school = "", city = "", bus = "", url = ""
    var hour = 6, minute = 45
    var alarms: [Entry] = []
    var lastScheduled: Date?
}
enum Store {
    static var config: Config {
        get {
            guard let d = UserDefaults.standard.data(forKey: "cfg"),
                  let c = try? JSONDecoder().decode(Config.self, from: d) else { return Config() }
            return c
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "cfg") }
    }
}

enum Verdict: String {
    case closed, busOnly, open, unknown
    var title: String {
        switch self {
        case .busOnly: return "Your bus looks cancelled but school may be open. Check!"
        case .open: return "No closure found for your school or bus. Get up for school!"
        default: return "Not sure if it's a snow day. Get up and check!"
        }
    }
}

// Loads the page in a hidden browser so JavaScript-built pages show their real text.
@MainActor final class Renderer: NSObject, WKNavigationDelegate {
    private let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    private var cont: CheckedContinuation<String, Never>?
    func text(_ url: URL) async -> String {
        await withCheckedContinuation { c in
            cont = c; web.navigationDelegate = self; web.load(URLRequest(url: url))
            Task { try? await Task.sleep(for: .seconds(12)); self.finish() }
        }
    }
    func webView(_ w: WKWebView, didFinish _: WKNavigation!) {
        Task { try? await Task.sleep(for: .seconds(4)); self.finish() }
    }
    private func finish() {
        guard let c = cont else { return }
        cont = nil
        web.evaluateJavaScript("document.body.innerText + '@@FRAMES@@' + JSON.stringify([...document.querySelectorAll('iframe')].map(f => f.src))") { r, _ in c.resume(returning: (r as? String) ?? "") }
    }
}

enum Checker {
    static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
    }
    @MainActor static func pageText(_ c: Config) async -> String {
        guard let first = URL(string: c.url.trimmingCharacters(in: .whitespaces)), first.scheme?.hasPrefix("http") == true else { return "" }
        var all = "", queue = [first], seen = Set<URL>()
        while let u = queue.first, seen.count < 3 {
            queue.removeFirst()
            if !seen.insert(u).inserted { continue }
            var html = ""
            if let (d, _) = try? await URLSession.shared.data(from: u) { html = String(decoding: d, as: UTF8.self) }
            let plain = html.replacingOccurrences(of: "<script[\\s\\S]*?</script>|<style[\\s\\S]*?</style>|<[^>]+>", with: " ", options: .regularExpression)
            let parts = (await Renderer().text(u)).components(separatedBy: "@@FRAMES@@")
            all += " " + plain + " " + parts[0]
            if parts.count > 1, let data = parts[1].data(using: .utf8), let urls = try? JSONDecoder().decode([String].self, from: data) {
                queue += urls.compactMap { URL(string: $0) }.filter { $0.scheme?.hasPrefix("http") == true }
            }
        }
        return norm(all)
    }

    // Only returns .closed when your school/bus (or "all schools") is clearly closed today. Anything murky = .unknown.
    static func verdict(_ c: Config, _ t: String) -> (Verdict, String) {
        guard t.count > 200 else { return (.unknown, "Couldn't read the website.") }
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX")
        var today = t.contains(" today ")
        for f in ["MMMM d", "MMM d", "d MMMM", "d MMM", "yyyy MM dd", "MM dd yyyy", "dd MM yyyy"] {
            df.dateFormat = f
            let p = "(?<!\\d)" + df.string(from: Date()).lowercased() + "(?!\\d)"
            if t.range(of: p, options: .regularExpression) != nil { today = true }
        }
        var keys = ["all (schools|school buses|buses) (are |will be |remain )?(closed|cancelled|canceled)"]
        let s = norm(c.school).trimmingCharacters(in: .whitespaces)
        let b = norm(c.bus).trimmingCharacters(in: .whitespaces)
        let toks = s.split(separator: " ").map(String.init).filter { !["the", "of", "school"].contains($0) }
        if !toks.isEmpty { keys.append("(?<!\\w)" + toks.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "( \\w+){0,2} ") + "(?!\\w)") }
        if !b.isEmpty { keys.append("(bus|route)\\s*(no|number)?\\s*" + NSRegularExpression.escapedPattern(for: b) + "(?!\\w)") }
        let neg = ["not closed", "not cancel", "no closure", "no cancel", "normal", "open", "delay", "tomorrow", "yesterday"]
        var hits: [Verdict] = []
        for k in keys {
            guard let re = try? NSRegularExpression(pattern: k) else { continue }
            for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                guard let r = Range(m.range, in: t) else { continue }
                let lo = t.index(r.lowerBound, offsetBy: -60, limitedBy: t.startIndex) ?? t.startIndex
                let hi = t.index(r.upperBound, offsetBy: 90, limitedBy: t.endIndex) ?? t.endIndex
                let w = String(t[lo..<hi])
                let has = { (a: [String]) in a.contains { w.contains($0) } }
                if has(neg) { hits.append(.unknown) }
                else if has(["closed", "closure"]) || (w.contains("cancel") && !has(["bus", "transport", "route"])) { hits.append(.closed) }
                else if w.contains("cancel") { hits.append(.busOnly) }
            }
        }
        if hits.contains(.unknown) { return (.unknown, "The page has mixed or unclear info.") }
        if hits.contains(.closed) { return today ? (.closed, "Closure found for today.") : (.unknown, "Closure found, but couldn't confirm it's today's.") }
        if hits.contains(.busOnly) { return today ? (.busOnly, "Bus cancellation found, school not listed as closed.") : (.unknown, "Bus notice found, couldn't confirm it's today's.") }
        return today ? (.open, "Page is current and your school/bus isn't listed as closed.") : (.unknown, "Couldn't confirm the page is up to date.")
    }
}

@MainActor enum Alarms {
    static func nextWake(_ c: Config, after ref: Date) -> Date {
        let cal = Calendar.current
        var d = cal.nextDate(after: ref, matching: DateComponents(hour: c.hour, minute: c.minute), matchingPolicy: .nextTime)!
        while cal.isDateInWeekend(d) { d = cal.date(byAdding: .day, value: 1, to: d)! }
        return d
    }
    static func add(_ c: inout Config, _ d: Date, _ title: String) async throws {
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title),
            stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill"))
        let attrs = AlarmAttributes<SnowMeta>(presentation: AlarmPresentation(alert: alert), tintColor: .blue)
        let id = UUID()
        _ = try await AlarmManager.shared.schedule(id: id, configuration: .alarm(schedule: .fixed(d), attributes: attrs))
        c.alarms.append(Entry(id: id, date: d, title: title))
    }
    // Keeps 7 school-day alarms scheduled. Default wording is "not sure", so a failed check never hides anything.
    static func fill(_ c: inout Config, rebuild: Bool) async throws {
        let m = AlarmManager.shared
        guard try await m.requestAuthorization() == .authorized else {
            throw NSError(domain: "SnowDay", code: 1, userInfo: [NSLocalizedDescriptionKey: "Alarm permission was denied."])
        }
        if rebuild { c.alarms.forEach { try? m.cancel(id: $0.id) }; c.alarms = []; c.lastScheduled = nil }
        c.alarms.removeAll { $0.date < Date() }
        var ref = max(c.lastScheduled ?? .distantPast, Date())
        while c.alarms.count < 7 {
            let d = nextWake(c, after: ref)
            try await add(&c, d, Verdict.unknown.title)
            c.lastScheduled = d; ref = d
        }
    }
}

enum Checking { @MainActor static var busy = false }

@MainActor func runCheck() async -> String {
    if Checking.busy { return "Already checking…" }
    Checking.busy = true
    defer { Checking.busy = false }
    var c = Store.config
    guard !c.school.isEmpty else { return "Fill in your school first." }
    try? await Alarms.fill(&c, rebuild: false)
    let (v, note) = Checker.verdict(c, await Checker.pageText(c))
    let m = AlarmManager.shared
    guard let e = c.alarms.first(where: { Calendar.current.isDateInToday($0.date) && $0.date.timeIntervalSinceNow > 90 }) else {
        Store.config = c
        return "Result: \(v.rawValue). \(note) No alarm left to change today."
    }
    if v == .closed {
        try? m.cancel(id: e.id); c.alarms.removeAll { $0.id == e.id }
        try? await Alarms.fill(&c, rebuild: false)
        Store.config = c
        return "❄️ Snow day! Today's alarm is cancelled. \(note)"
    }
    if v != .unknown && e.title != v.title {
        let n = c.alarms.count
        try? await Alarms.add(&c, e.date, v.title)
        if c.alarms.count > n { try? m.cancel(id: e.id); c.alarms.removeAll { $0.id == e.id } }
    }
    Store.config = c
    return "No cancel. \(note) Alarm says: \"\(v.title)\""
}

@MainActor func scheduleRefresh() {
    var t = Alarms.nextWake(Store.config, after: Date()).addingTimeInterval(-75 * 60)
    if t < Date() { t = Date().addingTimeInterval(15 * 60) }
    let req = BGAppRefreshTaskRequest(identifier: "snowday.refresh")
    req.earliestBeginDate = t
    try? BGTaskScheduler.shared.submit(req)
}

// Lets the Shortcuts app run the check at an exact time (much more reliable than iOS background refresh).
struct CheckSnowDayIntent: AppIntent {
    static var title: LocalizedStringResource = "Check for a snow day"
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let msg = await runCheck()
        return .result(dialog: IntentDialog(stringLiteral: msg))
    }
}
struct SnowShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CheckSnowDayIntent(), phrases: ["Check snow day in \(.applicationName)"],
                    shortTitle: "Snow day check", systemImageName: "snowflake")
    }
}

// Keeps the app awake overnight with silent audio so it can scan for closures before the alarm.
@MainActor final class Overnight {
    static let shared = Overnight()
    var onResult: ((String) -> Void)?
    private var player: AVAudioPlayer?
    private var started = false
    func start() {
        guard !started else { return }
        started = true
        Task { await loop() }
    }
    private static func silence() -> Data {
        let rate: UInt32 = 8000
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(Data("RIFF".utf8)); u32(36 + rate * 2); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(rate * 2); d.append(Data(count: Int(rate) * 2))
        return d
    }
    private func keepAlive() {
        if player == nil {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            player = try? AVAudioPlayer(data: Overnight.silence())
            player?.numberOfLoops = -1
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        if player?.isPlaying != true { player?.play() }
    }
    private func loop() async {
        var last = Date.distantPast
        while true {
            let c = Store.config
            let on = UserDefaults.standard.object(forKey: "overnight") as? Bool ?? true
            if on && !c.school.isEmpty {
                keepAlive()
                let left = Alarms.nextWake(c, after: Date()).timeIntervalSinceNow
                if left < 90 * 60 && left > 120 && Date().timeIntervalSince(last) > 290 {
                    last = Date()
                    onResult?(await runCheck())
                }
            } else { player?.stop() }
            try? await Task.sleep(for: .seconds(30))
        }
    }
}

@main struct SnowDayApp: App {
    init() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: "snowday.refresh", using: nil) { task in
            Task { _ = await runCheck(); await scheduleRefresh(); task.setTaskCompleted(success: true) }
        }
    }
    var body: some Scene { WindowGroup { ContentView().task { Overnight.shared.start() } } }
}

struct ContentView: View {
    @State private var c = Store.config
    @State private var status = "Fill in your details and tap Save."
    @AppStorage("overnight") private var overnight = true
    @Environment(\.scenePhase) private var phase

    private var wake: Binding<Date> {
        Binding(get: { Calendar.current.date(from: DateComponents(hour: c.hour, minute: c.minute))! },
                set: { let d = Calendar.current.dateComponents([.hour, .minute], from: $0); c.hour = d.hour!; c.minute = d.minute! })
    }
    private var fieldsKey: String { "\(c.school)|\(c.city)|\(c.bus)|\(c.url)|\(c.hour)|\(c.minute)" }
    private func saveFields() {
        var s = Store.config
        s.school = c.school; s.city = c.city; s.bus = c.bus; s.url = c.url; s.hour = c.hour; s.minute = c.minute
        Store.config = s
    }
    private func field(_ icon: String, _ title: String, _ text: Binding<String>) -> some View {
        HStack(spacing: 10) { Image(systemName: icon).foregroundStyle(.blue).frame(width: 24); TextField(title, text: text) }
    }
    private func head(_ t: String) -> some View { Text(t).foregroundStyle(.white.opacity(0.9)) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        Image(systemName: "snowflake").font(.system(size: 46, weight: .semibold)).foregroundStyle(.white)
                        Text("Turnbies Snow Day Alarm").font(.title2.bold()).foregroundStyle(.white).multilineTextAlignment(.center)
                        Text("Sleeps in on snow days. Wakes you for school.").font(.footnote).foregroundStyle(.white.opacity(0.85))
                    }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
                }
                Section {
                    field("building.columns", "School name (as on the website)", $c.school)
                    field("mappin.and.ellipse", "City", $c.city)
                    field("bus", "Bus number", $c.bus)
                    field("link", "Bus cancellations website", $c.url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { head("YOUR SCHOOL") } footer: { Text("Saved automatically.").foregroundStyle(.white.opacity(0.8)) }
                Section {
                    DatePicker("Wake up at", selection: wake, displayedComponents: .hourAndMinute)
                    Toggle("Scan before my alarm", isOn: $overnight)
                    Button("Save & set alarms") {
                        Task {
                            var tmp = c
                            do {
                                try await Alarms.fill(&tmp, rebuild: true)
                                c = tmp; Store.config = c; scheduleRefresh()
                                status = "Alarms set for school days at \(String(format: "%d:%02d", c.hour, c.minute))."
                            } catch { status = "Couldn't set alarm: \(error.localizedDescription)" }
                        }
                    }
                    Button("Check for a snow day now") { Task { saveFields(); status = "Checking…"; status = await runCheck(); c = Store.config } }
                    Button("Show what the app reads on the website") {
                        Task { status = "Loading…"; let t = await Checker.pageText(c); status = t.isEmpty ? "Couldn't load the page." : String(t.prefix(600)) }
                    }
                } header: { head("ALARM") } footer: {
                    Text("With scanning on, the app checks every 5 minutes from 90 minutes before your alarm. If it finds a closure, the alarm is cancelled. Don't swipe the app away at night.").foregroundStyle(.white.opacity(0.8))
                }
                Section { Text(status).font(.callout) } header: { head("STATUS") }
            }
            .scrollContentBackground(.hidden)
            .background(LinearGradient(colors: [Color(red: 0.08, green: 0.14, blue: 0.40), Color(red: 0.36, green: 0.69, blue: 0.99)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: fieldsKey) { _, _ in saveFields() }
        .onChange(of: phase) { _, p in
            if p == .background { scheduleRefresh() }
            if p == .active, !c.school.isEmpty { Task { status = await runCheck(); c = Store.config } }
        }
        .onAppear { Overnight.shared.onResult = { r in status = r; c = Store.config } }
    }
}
