import Foundation
import AppKit
import EventKit

/// Hidden test: `CallNotes --selftest <ours.audio> <theirs.audio> [-outputFolder dir]`
/// Fakes a crashed two-track recording (their audio also leaks into the mic at
/// low level, like speakers without headphones), then runs recovery,
/// transcription and merging exactly as the app does, and prints transcript.md.
enum SelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        if args.contains("--install-update") {
            // dev/test hook: run the full self-update synchronously
            if let err = UpdateChecker.performUpdate() { print("update failed: \(err)"); exit(1) }
            print("update installed, new version launched"); exit(0)
        }
        if let i = args.firstIndex(of: "--import"), args.count > i + 1 {
            // Imports one recording like the inbox does (moves it) and prints the transcript.
            Prefs.register()
            let src = URL(fileURLWithPath: args[i + 1])
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                do {
                    let call = try await Importer.makeCall(from: src, move: true)
                    print("imported → \(call.folder.lastPathComponent), start \(call.meta.start), title \(call.meta.title)")
                    if let c = await AppState.shared.transcribeJob(call) {
                        print((try? String(contentsOf: c.transcriptURL, encoding: .utf8)) ?? "")
                    }
                } catch { print("IMPORT FAILED: \(error.localizedDescription)") }
                done.signal()
            }
            while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            exit(0)
        }
        if let i = args.firstIndex(of: "--prompt"), args.count > i + 1 {
            // Prints the summary prompt for a call folder (background included, transcript cut short).
            // Add --send to call Claude and write summary-test.md in that folder (summary.md is untouched).
            Prefs.register()
            let folder = URL(fileURLWithPath: args[i + 1])
            guard let meta = CallStore.readMeta(folder),
                  let t = try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)
            else { print("no meta.json or transcript.md in \(folder.path)"); exit(1) }
            let p = Summarizer.prompt(meta: meta, transcript: t)
            let cut = p.components(separatedBy: "<transcript>").first ?? p
            print(cut + "<transcript>… \(t.count) characters …</transcript>")
            print("\nPast calls used: " + WorkContext.pastCalls(for: meta).map { $0.folder.lastPathComponent }.joined(separator: ", "))
            if args.contains("--send") {
                let done = DispatchSemaphore(value: 0)
                Task {
                    do {
                        if case .done(let text) = try await Summarizer.summarise(meta: meta, transcript: t) {
                            try text.write(to: folder.appendingPathComponent("summary-test.md"), atomically: true, encoding: .utf8)
                            print("\nwrote summary-test.md")
                        } else { print("skipped (no key or network)") }
                    } catch { print("FAILED: \(error.localizedDescription)") }
                    done.signal()
                }
                done.wait()
            }
            exit(0)
        }
        if args.contains("--test-reminders") {
            // Checks which events get a reminder, using made-up events that are never saved.
            let now = Date()
            func ev(_ title: String, _ startsIn: Double, link: Bool = true, allDay: Bool = false) -> EKEvent {
                let e = EKEvent(eventStore: CalendarLink.store)
                e.title = title
                e.startDate = now.addingTimeInterval(startsIn)
                e.endDate = e.startDate.addingTimeInterval(1800)
                e.isAllDay = allDay
                if link { e.notes = "Join: https://meet.google.com/abc-defg-hij" }
                return e
            }
            let cases: [(EKEvent, Bool)] = [
                (ev("in 3 min", 180), false), (ev("in 2 min", 120), true), (ev("in 10 s", 10), true),
                (ev("4 min ago", -240), true), (ev("6 min ago", -360), false),
                (ev("no link or guests", 60, link: false), false), (ev("all day", 60, allDay: true), false),
            ]
            var ok = true
            for (e, want) in cases {
                let got = !CallReminder.due([e], now: now).isEmpty
                if got != want { ok = false }
                print("\(got == want ? "ok  " : "FAIL") \(e.title ?? ""): \(got ? "reminds" : "no reminder")")
            }
            if !MainActor.assumeIsolated({ testReminderPanels(snapshots: args.last) }) { ok = false }
            exit(ok ? 0 : 1)
        }
        if args.contains("--index") { Prefs.register(); WorkContext.writeIndex(); print("wrote _index.md"); exit(0) }
        if args.contains("--calendars") {
            // Writes which calendars and today's events the app can see (titles only).
            var out = "access: \(CalendarLink.status.rawValue) (3 = full)\n"
            for c in CalendarLink.store.calendars(for: .event) {
                out += "calendar: \(c.title) [\(c.source.title)]\n"
            }
            let start = Calendar.current.startOfDay(for: Date())
            let pred = CalendarLink.store.predicateForEvents(withStart: start, end: start.addingTimeInterval(86_400), calendars: nil)
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            for e in CalendarLink.store.events(matching: pred) {
                out += "event: \(f.string(from: e.startDate))–\(f.string(from: e.endDate)) \(e.isAllDay ? "(all day) " : "")\(e.title ?? "") [\(e.calendar.title)]\n"
            }
            try? out.write(to: AppPaths.support.appendingPathComponent("calendars.txt"), atomically: true, encoding: .utf8)
            exit(0)
        }
        if let i = args.firstIndex(of: "--dump"), args.count > i + 1 {
            Prefs.register()
            let file = URL(fileURLWithPath: args[i + 1])
            let done = DispatchSemaphore(value: 0)
            Task {
                let t0 = Date()
                let kit = try await Transcriber.shared.ensureModel(Prefs.whisperModel) { _ in }
                print("model loaded in \(Int(Date().timeIntervalSince(t0))) s")
                let audio = try AudioFiles.load16k(file)
                for u in Transcriber.utterances(audio) {
                    let d = try? await kit.detectLangauge(audioArray: Array(audio[u]))
                    let top = (d?.langProbs ?? [:]).sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \(String(format: "%.2f", $0.value))" }
                    print(String(format: "utt %.2f–%.2f", Double(u.lowerBound) / 16_000, Double(u.upperBound) / 16_000), d?.language ?? "nil", top)
                }
                let t1 = Date()
                let r = try await Transcriber.shared.transcribe(audio, kit: kit, language: nil) { _ in }
                print("transcribed \(audio.count / 16_000) s in \(Int(Date().timeIntervalSince(t1))) s, langs \(r.languages)")
                for s in r.segments {
                    print(String(format: "%.2f–%.2f rms %.4f  %@", s.0, s.1, AudioFiles.rms(audio, from: s.0, to: s.1), s.2))
                }
                done.signal()
            }
            while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            exit(0)
        }
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 2 else { return }
        let ours = URL(fileURLWithPath: args[i + 1]), theirs = URL(fileURLWithPath: args[i + 2])
        Prefs.register()
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            do { try await run(ours: ours, theirs: theirs) } catch { print("SELFTEST FAILED: \(error.localizedDescription)") ; exit(1) }
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        exit(0)
    }

    /// Shows both panels, clicks one, and checks when the stop reminder appears.
    /// If the last argument is a folder, pictures of the panels are saved there.
    @MainActor
    static func testReminderPanels(snapshots: String?) -> Bool {
        NSApplication.shared.setActivationPolicy(.accessory)
        let panel = ReminderPanel.shared
        var ok = true
        func check(_ name: String, _ pass: Bool) {
            if !pass { ok = false }
            print("\(pass ? "ok  " : "FAIL") \(name)")
        }
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func snapshot(_ name: String) {
            wait(0.5)
            var isDir: ObjCBool = false
            guard let dir = snapshots, FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
                  let v = panel.panel?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }

        let limit = Prefs.longCallMinutes * 60
        AppState.shared.remindToStop(limit - 1)
        check("no stop reminder just before \(Prefs.longCallMinutes) min", panel.panel == nil)
        AppState.shared.remindToStop(limit)
        check("stop reminder at \(Prefs.longCallMinutes) min", panel.panel != nil)
        snapshot("stop.png")
        panel.close()
        AppState.shared.remindToStop(limit + 1799)
        check("quiet for the next 30 min", panel.panel == nil)
        AppState.shared.remindToStop(limit + 1800)
        check("reminds again after 30 min", panel.panel != nil)

        CallReminder.shared.show(.init(title: "Maersk kickoff", theirLabel: "Maersk", eventTitle: "Maersk kickoff", start: Date()))
        snapshot("start.png")

        var clicked = false
        panel.show(icon: "record.circle", title: "Click test", text: "Test", action: "Start recording", dismiss: "Not this one") { clicked = true }
        wait(0.3)
        if let w = panel.panel {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: w.frame.width - 60, y: 28), modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
            }
            while let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.5), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
        }
        check("one click on the button works without focusing the app", clicked && panel.panel == nil && !NSApp.isActive)
        return ok
    }

    @MainActor
    static func run(ours: URL, theirs: URL) async throws {
        let a = try AudioFiles.load16k(ours, rate: 48_000)
        let b = try AudioFiles.load16k(theirs, rate: 48_000)
        let gapA = 48_000, theirStart = a.count + 2 * 48_000
        let n = theirStart + b.count + 48_000
        var mic = [Float](repeating: 0, count: n), sys = [Float](repeating: 0, count: n)
        for k in 0..<a.count { mic[gapA + k > n - 1 ? n - 1 : gapA + k] += a[k] }
        for k in 0..<b.count { sys[theirStart + k] += b[k]; mic[theirStart + k] += b[k] * 0.12 } // echo

        var w = try WorkSession.create(title: "Selftest", theirLabel: "Client")
        func raw(_ s: [Float]) -> Data {
            var d = Data(capacity: s.count * 2)
            for v in s { var x = Int16(clamping: Int(v * 32_767)); withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
            return d
        }
        try raw(mic).write(to: w.micRaw)
        try raw(sys).write(to: w.systemRaw)
        w.state = "recording"   // as if the app crashed mid-call
        try w.save()

        let found = WorkSession.loadAll().contains { $0.id == w.id }
        print("recovery found unfinished session: \(found)")
        let call = try CallStore.finalize(w)
        print("finalized → \(call.folder.path)")
        for f in ["mic.m4a", "system.m4a", "call.m4a"] {
            print("  \(f): \(String(format: "%.1f", AudioFiles.duration(call.folder.appendingPathComponent(f)))) s")
        }
        print("raw work folder removed: \(!FileManager.default.fileExists(atPath: w.dir.path))")
        let t0 = Date()
        guard let c = await AppState.shared.transcribeJob(call) else { throw CallNotesError("transcription failed: \(CallStore.readMeta(call.folder)?.transcriptStatus ?? "")") }
        print("transcribed in \(Int(Date().timeIntervalSince(t0))) s; languages: \(c.meta.detectedLanguages ?? [])")
        print("----- transcript.md -----")
        print((try? String(contentsOf: c.transcriptURL, encoding: .utf8)) ?? "")
    }
}
