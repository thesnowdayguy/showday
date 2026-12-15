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

enum Log {
    static var lines: [String] { UserDefaults.standard.stringArray(forKey: "log") ?? [] }
    static func add(_ s: String) {
        let stamp = Date().formatted(.dateTime.month(.abbreviated).day().hour().minute())
        UserDefaults.standard.set(Array((["\(stamp): \(s)"] + lines).prefix(12)), forKey: "log")
    }
}

enum Checker {
    static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }
    // Returns the page as lines of text (rows/cells kept apart), from both the raw HTML and the JavaScript-rendered page.
    @MainActor static func pageText(_ c: Config) async -> String {
        guard let first = URL(string: c.url.trimmingCharacters(in: .whitespaces)), first.scheme?.hasPrefix("http") == true else { return "" }
        var all = "", queue = [first], seen = Set<URL>()
        while let u = queue.first, seen.count < 3 {
            queue.removeFirst()
            if !seen.insert(u).inserted { continue }
            var html = ""
            if let (d, _) = try? await URLSession.shared.data(from: u) { html = String(decoding: d, as: UTF8.self) }
            var p = html.replacingOccurrences(of: "<script[\\s\\S]*?</script>|<style[\\s\\S]*?</style>", with: " ", options: .regularExpression)
            p = p.replacingOccurrences(of: "</t[dh]>", with: "\t", options: .regularExpression)
            p = p.replacingOccurrences(of: "</(tr|p|div|li|h[1-6]|table|section|ul|ol)>|<br\\s*/?>", with: "\n", options: .regularExpression)
            p = p.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            let parts = (await Renderer().text(u)).components(separatedBy: "@@FRAMES@@")
            all += "\n" + p + "\n" + parts[0]
            if parts.count > 1, let data = parts[1].data(using: .utf8), let urls = try? JSONDecoder().decode([String].self, from: data) {
                queue += urls.compactMap { URL(string: $0) }.filter { $0.scheme?.hasPrefix("http") == true }
            }
        }
        return all
    }

    static func verdict(_ c: Config, _ raw: String) -> (Verdict, String) {
        let rawLines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let lines = rawLines.map { norm($0) }
        let all = " " + lines.joined(separator: " ") + " "
        guard all.count > 200 else { return (.unknown, "Couldn't read the website.") }
        // Freshness: if the page shows dates but not today's, don't trust it.
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX")
        var today = all.contains(" today ")
        for f in ["MMMM d", "MMM d", "d MMMM", "d MMM", "yyyy MM dd", "MM dd yyyy", "dd MM yyyy"] {
            df.dateFormat = f
            if all.range(of: "(?<!\\d)" + df.string(from: Date()).lowercased() + "(?!\\d)", options: .regularExpression) != nil { today = true }
        }
        let months = "(january|february|march|april|may|june|july|august|september|october|november|december|jan|feb|mar|apr|jun|jul|aug|sep|sept|oct|nov|dec)"
        if !today && all.range(of: months + " \\d{1,2}(?!\\d)", options: .regularExpression) != nil {
            return (.unknown, "The page only shows other dates, not today's.")
        }
        let toks = norm(c.school).split(separator: " ").map(String.init).filter { !["the", "of", "school"].contains($0) }
        let schoolRe: String? = toks.isEmpty ? nil : "(?<!\\w)" + toks.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "( \\w+){0,2} ") + "(?!\\w)"
        let bus = norm(c.bus)
        let busRe: String? = bus.isEmpty ? nil : "(?<!\\w)(bus|route|run)\\s*(no|number)?\\s*" + NSRegularExpression.escapedPattern(for: bus) + "(?!\\w)"
        let wide = ["(?<!\\w)(all|every)\\s+(\\w+\\s+){0,3}(buses|routes|zones|schools)(?!\\w)",
                    "(?<!\\w)(school buses|buses|bus service|schools)\\s+(\\w+\\s+){0,3}(cancelled|canceled|closed)"]
        func match(_ re: String?, _ t: String) -> Bool {
            guard let re = re else { return false }
            return t.range(of: re, options: .regularExpression) != nil
        }
        let hard = ["not cancel", "not closed", "no cancel", "no bus cancel", "none", "tomorrow", "yesterday", "delay"]
        let okay = ["running", "normal", "operating", "on time"]
        let status = ["cancelled", "canceled", "closed", "running", "normal", "operating", "open", "delay"]
        var hits: [Bool] = []          // true = school closed, false = bus cancelled only
        var mixed = false
        for (i, l) in lines.enumerated() {
            let cells = rawLines[i].components(separatedBy: "\t").map { norm($0) }
            let isSchool = match(schoolRe, l)
            let isBus = match(busRe, l) || (!bus.isEmpty && cells.contains { $0 == bus || $0 == "bus " + bus || $0 == "route " + bus })
            let isWide = wide.contains { match($0, l) }
            guard isSchool || isBus || isWide else { continue }
            let ownOnly = (isWide && !isSchool && !isBus) || status.contains { l.contains($0) }
            let w = " " + l + (ownOnly || i + 1 >= lines.count ? "" : " " + lines[i + 1]) + " "
            func has(_ a: [String]) -> Bool { a.contains { w.contains($0) } }
            let canc = w.contains("cancelled") || w.contains("canceled")
            let clos = w.contains(" closed")
            if !(canc || clos) { continue }
            if has(hard) || has(okay) { mixed = true; continue }
            if clos && isSchool && w.contains(" open") { mixed = true; continue }
            let busy = isBus || has([" bus", "route", "transport"])
            hits.append(clos || !busy)
        }
        if hits.isEmpty {
            return mixed ? (.unknown, "The page has mixed or unclear info about your school or bus.")
                         : (.open, "Your school and bus aren't listed as cancelled or closed.")
        }
        if hits.contains(true) { return (.closed, "School closure found.") }
        let busCounts = UserDefaults.standard.object(forKey: "busCounts") as? Bool ?? true
        return busCounts ? (.closed, "Bus cancellation found.") : (.busOnly, "Buses cancelled, but school isn't listed as closed.")
    }
}

@MainActor enum Alarms {
    static func nextWake(_ c: Config, after ref: Date) -> Date {
        let cal = Calendar.current
        var d = cal.nextDate(after: ref, matching: DateComponents(hour: c.hour, minute: c.minute), matchingPolicy: .nextTime)!
        while cal.isDateInWeekend(d) { d = cal.date(byAdding: .day, value: 1, to: d)! }
        return d
    }
    static func authorize() async throws {
        guard try await AlarmManager.shared.requestAuthorization() == .authorized else {
            throw NSError(domain: "SnowDay", code: 1, userInfo: [NSLocalizedDescriptionKey: "Alarm permission is off. Turn it on in Settings."])
        }
    }
    static func make(_ d: Date, _ title: String) async throws -> UUID {
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title),
            stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill"))
        let attrs = AlarmAttributes<SnowMeta>(presentation: AlarmPresentation(alert: alert), tintColor: .blue)
        let id = UUID()
        _ = try await AlarmManager.shared.schedule(id: id, configuration: .alarm(schedule: .fixed(d), attributes: attrs))
        return id
    }
    static func add(_ c: inout Config, _ d: Date, _ title: String) async throws {
        let id = try await make(d, title)
        c.alarms.append(Entry(id: id, date: d, title: title))
    }
    // Keeps 7 school-day alarms scheduled, and drops any the system no longer has so they get re-created.
    static func fill(_ c: inout Config, rebuild: Bool) async throws {
        try await authorize()
        let m = AlarmManager.shared
        if rebuild { c.alarms.forEach { try? m.cancel(id: $0.id) }; c.alarms = []; c.lastScheduled = nil }
        if let live = try? m.alarms { let ids = Set(live.map { $0.id }); c.alarms.removeAll { !ids.contains($0.id) } }
        c.alarms.removeAll { $0.date < Date() }
        var ref = max(c.lastScheduled ?? .distantPast, Date())
        while c.alarms.count < 7 {
            let d = nextWake(c, after: ref)
            try await add(&c, d, Verdict.unknown.title)
            c.lastScheduled = d; ref = d
        }
    }
    static func summary(_ c: Config) -> String {
        if AlarmManager.shared.authorizationState != .authorized { return "⚠️ Alarms are not allowed yet. Allow them when asked, or in Settings." }
        guard let next = c.alarms.map({ $0.date }).filter({ $0 > Date() }).min() else { return "⚠️ No alarm is set. Tap Rebuild alarms." }
        return "✅ \(c.alarms.count) alarms set. Next: \(next.formatted(date: .abbreviated, time: .shortened))"
    }
    // Optional backup alarm: rings later on a snow day so you're still up for events.
    static func backupToday() async -> String? {
        let ud = UserDefaults.standard
        guard ud.bool(forKey: "backupOn") else { return nil }
        let mins = ud.object(forKey: "backupMinutes") as? Int ?? 570
        var dc = Calendar.current.dateComponents([.year, .month, .day], from: Date()); dc.hour = mins / 60; dc.minute = mins % 60
        guard let d = Calendar.current.date(from: dc), d.timeIntervalSinceNow > 60 else { return nil }
        if let old = ud.object(forKey: "backupDate") as? Date, Calendar.current.isDateInToday(old), old > Date() { return nil }
        guard let id = try? await make(d, "Snow day backup alarm: time to get up!") else { return nil }
        ud.set(d, forKey: "backupDate"); ud.set(id.uuidString, forKey: "backupID")
        return "Backup alarm set for \(d.formatted(date: .omitted, time: .shortened))."
    }
    static func snowDay(_ c: inout Config, _ why: String) async -> String {
        var out = "❄️ Snow day! \(why)"
        if let e = c.alarms.first(where: { Calendar.current.isDateInToday($0.date) && $0.date.timeIntervalSinceNow > 30 }) {
            try? AlarmManager.shared.cancel(id: e.id); c.alarms.removeAll { $0.id == e.id }
            out += " Today's \(e.date.formatted(date: .omitted, time: .shortened)) alarm is cancelled."
        } else { out += " No alarm was left to cancel today." }
        if let b = await backupToday() { out += " " + b }
        try? await fill(&c, rebuild: false)
        return out
    }
}

enum Checking { @MainActor static var busy = false }

@MainActor func runCheck() async -> String {
    if Checking.busy { return "Already checking…" }
    Checking.busy = true
    defer { Checking.busy = false }
    var c = Store.config
    guard !c.school.isEmpty || !c.url.isEmpty else { return "Fill in your school first." }
    try? await Alarms.fill(&c, rebuild: false)
    let (v, note) = Checker.verdict(c, await Checker.pageText(c))
    var msg: String
    if v == .closed {
        msg = await Alarms.snowDay(&c, note)
    } else {
        msg = "No snow day detected. \(note)"
        if v != .unknown, let e = c.alarms.first(where: { Calendar.current.isDateInToday($0.date) && $0.date.timeIntervalSinceNow > 90 }), e.title != v.title {
            let n = c.alarms.count
            try? await Alarms.add(&c, e.date, v.title)
            if c.alarms.count > n { try? AlarmManager.shared.cancel(id: e.id); c.alarms.removeAll { $0.id == e.id } }
        }
        msg += " Your alarm will still ring."
    }
    Store.config = c
    Log.add(msg)
    return msg
}

@MainActor func manualSnowDay() async -> String {
    var c = Store.config
    let m = await Alarms.snowDay(&c, "You cancelled it yourself.")
    Store.config = c
    Log.add(m)
    return m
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
    @State private var status = "Fill in your details below."
    @State private var alarmLine = ""
    @State private var log: [String] = []
    @AppStorage("overnight") private var overnight = true
    @AppStorage("busCounts") private var busCounts = true
    @AppStorage("backupOn") private var backupOn = false
    @AppStorage("backupMinutes") private var backupMinutes = 570
    @AppStorage("builtFor") private var builtFor = ""
    @Environment(\.scenePhase) private var phase

    private func timeBinding(_ get: @escaping () -> Int, _ set: @escaping (Int) -> Void) -> Binding<Date> {
        Binding(get: { Calendar.current.date(from: DateComponents(hour: get() / 60, minute: get() % 60))! },
                set: { let d = Calendar.current.dateComponents([.hour, .minute], from: $0); set(d.hour! * 60 + d.minute!) })
    }
    private var wake: Binding<Date> { timeBinding({ c.hour * 60 + c.minute }, { c.hour = $0 / 60; c.minute = $0 % 60 }) }
    private var backup: Binding<Date> { timeBinding({ backupMinutes }, { backupMinutes = $0 }) }
    private var fieldsKey: String { "\(c.school)|\(c.city)|\(c.bus)|\(c.url)|\(c.hour)|\(c.minute)" }
    private func saveFields() {
        var s = Store.config
        s.school = c.school; s.city = c.city; s.bus = c.bus; s.url = c.url; s.hour = c.hour; s.minute = c.minute
        Store.config = s
    }
    private func refresh() { c = Store.config; alarmLine = Alarms.summary(c); log = Log.lines }
    private func rebuild(_ force: Bool) async {
        saveFields()
        var t = Store.config
        let key = "\(t.hour):\(t.minute)"
        do {
            try await Alarms.fill(&t, rebuild: force || builtFor != key)
            Store.config = t; builtFor = key; scheduleRefresh()
        } catch { status = "Couldn't set alarms: \(error.localizedDescription)" }
        refresh()
    }
    private func field(_ icon: String, _ title: String, _ text: Binding<String>) -> some View {
        HStack(spacing: 10) { Image(systemName: icon).foregroundStyle(.blue).frame(width: 24); TextField(title, text: text) }
    }
    private func head(_ t: String) -> some View { Text(t).foregroundStyle(.white.opacity(0.9)) }
    private func foot(_ t: String) -> some View { Text(t).foregroundStyle(.white.opacity(0.8)) }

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
                    Text(alarmLine).font(.callout)
                    Button("Test alarm (rings in 1 minute)") {
                        Task {
                            do {
                                try await Alarms.authorize()
                                _ = try await Alarms.make(Date().addingTimeInterval(60), "Test alarm: your alarms work!")
                                status = "Test alarm set. Lock your phone and wait 1 minute."
                            } catch { status = "Couldn't set test alarm: \(error.localizedDescription)" }
                        }
                    }
                } header: { head("ALARM STATUS") }
                Section {
                    field("building.columns", "School name (as on the website)", $c.school)
                    field("mappin.and.ellipse", "City", $c.city)
                    field("bus", "Bus number", $c.bus)
                    field("link", "Bus cancellations website", $c.url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { head("YOUR SCHOOL") } footer: { foot("Saved automatically.") }
                Section {
                    DatePicker("Wake up at", selection: wake, displayedComponents: .hourAndMinute)
                    Toggle("Scan before my alarm", isOn: $overnight)
                    Toggle("Bus cancelled = snow day", isOn: $busCounts)
                    Toggle("Backup alarm on snow days", isOn: $backupOn)
                    if backupOn { DatePicker("Backup alarm at", selection: backup, displayedComponents: .hourAndMinute) }
                } header: { head("SETTINGS") } footer: {
                    foot("Scanning checks every 5 minutes starting 90 minutes before your alarm. If your bus or school is cancelled, that day's alarm is cancelled. The backup alarm still rings at its time on snow days. Turn it off to sleep in fully. Don't swipe the app away at night.")
                }
                Section {
                    Button("Check for a snow day now") { Task { saveFields(); status = "Checking…"; status = await runCheck(); refresh() } }
                    Button("It's a snow day: cancel today's alarm") { Task { status = await manualSnowDay(); refresh() } }
                    Button("Show what the app reads on the website") {
                        Task { status = "Loading…"; let t = await Checker.pageText(c); status = t.isEmpty ? "Couldn't load the page." : String(t.split(separator: "\n").prefix(25).joined(separator: " | ").prefix(700)) }
                    }
                    Button("Rebuild alarms") { Task { await rebuild(true) } }
                } header: { head("ACTIONS") }
                Section { Text(status).font(.callout) } header: { head("STATUS") }
                if !log.isEmpty {
                    Section { ForEach(log, id: \.self) { Text($0).font(.caption) } } header: { head("RECENT ACTIVITY") }
                }
            }
            .scrollContentBackground(.hidden)
            .background(LinearGradient(colors: [Color(red: 0.08, green: 0.14, blue: 0.40), Color(red: 0.36, green: 0.69, blue: 0.99)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: "\(c.hour):\(c.minute)") { try? await Task.sleep(for: .seconds(1)); await rebuild(false) }
        .onChange(of: fieldsKey) { _, _ in saveFields() }
        .onChange(of: phase) { _, p in
            if p == .background { scheduleRefresh() }
            if p == .active { refresh(); if !c.school.isEmpty { Task { status = await runCheck(); refresh() } } }
        }
        .onAppear { refresh(); Overnight.shared.onResult = { r in status = r; refresh() } }
    }
}
