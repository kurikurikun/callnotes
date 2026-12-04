import Foundation

/// Optional background for summaries, read from the output folder so nothing
/// personal lives in the app or the repo:
///   _context/work.md          – who we are, clients, people, glossary (kept by Claude or by hand)
///   _context/briefs/*.md      – per-meeting briefs named "YYYY-MM-DD_HHmm_<title>.md"
///   earlier summary.md files  – past calls with the same people or title
/// It also writes _index.md, a one-line-per-call list that Claude can read back.
enum WorkContext {
    static var enabled: Bool { Prefs.d.object(forKey: "useWorkContext") as? Bool ?? true }
    static var dir: URL { Prefs.outputFolder.appendingPathComponent("_context", isDirectory: true) }

    static func read(_ url: URL, max: Int) -> String? {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        return t.count > max ? String(t.prefix(max)) + "\n…(cut)" : t
    }

    static func work() -> String? { read(dir.appendingPathComponent("work.md"), max: 40_000) }

    /// The brief for this meeting: same day, start time within 2 hours, closest wins;
    /// a title match beats time alone.
    static func brief(for meta: CallMeta) -> String? {
        let folder = dir.appendingPathComponent("briefs", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HHmm"; df.locale = Locale(identifier: "en_US_POSIX")
        let title = words(meta.title)
        var best: (score: Double, url: URL)?
        for f in files where f.pathExtension == "md" {
            let name = f.deletingPathExtension().lastPathComponent
            guard name.count >= 15, let t = df.date(from: String(name.prefix(15))) else { continue }
            let gap = abs(t.timeIntervalSince(meta.start))
            guard gap < 2 * 3600 else { continue }
            let overlap = Double(title.intersection(words(String(name.dropFirst(16)))).count)
            let score = overlap * 10_000 - gap
            if best == nil || score > best!.score { best = (score, f) }
        }
        return best.flatMap { read($0.url, max: 20_000) }
    }

    static func words(_ s: String) -> Set<String> {
        let stop: Set<String> = ["call", "meeting", "the", "and", "with", "x", "for", "mtg", "打ち合わせ", "打合せ", "move-ment", "movement"]
        let parts = s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-")))
        var out = Set(parts.filter { $0.count >= 3 && !stop.contains($0) })
        // Japanese titles have no spaces: use each run of 2+ kanji/kana as a word.
        let cjk = s.unicodeScalars.split { !(0x3040...0x30FF ~= $0.value || 0x4E00...0x9FFF ~= $0.value) }
        for run in cjk where run.count >= 2 { out.insert(String(String.UnicodeScalarView(run))) }
        return out.subtracting(stop)
    }

    /// Summary text of a call, without the appended full transcript.
    static func summaryBody(_ c: CallInfo) -> String? {
        guard let s = try? String(contentsOf: c.summaryURL, encoding: .utf8) else { return nil }
        let body = s.components(separatedBy: "\n---\n\n## Full transcript").first ?? s
        // "both" summaries repeat everything in Japanese; the first language is enough here.
        return body.components(separatedBy: "\n# 日本語").first
    }

    /// Up to `n` earlier calls with the same other side or a shared title word.
    static func pastCalls(for meta: CallMeta, n: Int = 3) -> [CallInfo] {
        let them = (Prefs.nonEmpty(meta.theirLabel) ?? "").lowercased()
        let generic: Set<String> = ["", "client", "others", "others (not named)", "them"]
        let title = words(meta.title)
        return CallStore.allCalls().filter { c in
            guard c.meta.start < meta.start.addingTimeInterval(-60), c.meta.summaryStatus == "done" else { return false }
            let theirs = c.meta.theirLabel.lowercased()
            if !generic.contains(them) && theirs == them { return true }
            return !title.isEmpty && !title.intersection(words(c.meta.title)).isEmpty
        }.prefix(n).map { $0 }
    }

    /// The block added to the prompt, or "" when there is nothing to add.
    static func promptBlock(for meta: CallMeta) -> String {
        guard enabled else { return "" }
        var parts: [String] = []
        if let w = work() { parts.append("<work_context>\n\(w)\n</work_context>") }
        if let b = brief(for: meta) { parts.append("<meeting_brief>\n\(b)\n</meeting_brief>") }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let past = pastCalls(for: meta).compactMap { c -> String? in
            guard let s = summaryBody(c) else { return nil }
            let cut = s.count > 8_000 ? String(s.prefix(8_000)) + "\n…(cut)" : s
            return "<past_call date=\"\(df.string(from: c.meta.start))\" title=\"\(c.meta.title)\">\n\(cut)\n</past_call>"
        }
        if !past.isEmpty { parts.append("<past_calls>\n" + past.joined(separator: "\n") + "\n</past_calls>") }
        guard !parts.isEmpty else { return "" }
        return """


        Background you can use (not part of the call):
        \(parts.joined(separator: "\n\n"))

        How to use the background:
        - Spell people, companies, places and terms the way the background does. If the transcript clearly mishears one of them, use the right spelling.
        - Link the call to a known project or client only when it clearly matches. If unsure, say "possibly related to …".
        - What is said in the call wins over the background, especially money, dates and promises.
        - If past calls are given, add a short "## Since last time" section after the summary: what changed, and which earlier action items were done or are still open. Leave it out when nothing connects.
        - Don't copy the background into the summary. Use it only to make the summary more accurate and useful.
        """
    }

    // MARK: index for Claude

    static func gist(_ summary: String) -> String {
        let lines = summary.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.hasPrefix("## Summary") || $0.hasPrefix("## 概要") }) else { return "" }
        let para = lines[(i + 1)...].drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let text = para.joined(separator: " ")
        // first two sentences
        var out = "", count = 0
        for ch in text {
            out.append(ch)
            if ".。!?！？".contains(ch) { count += 1; if count == 2 { break } }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func actionItems(_ summary: String) -> [String] {
        let lines = summary.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.hasPrefix("## Action items") || $0.hasPrefix("## アクション") }) else { return [] }
        return lines[(i + 1)...].prefix { !$0.hasPrefix("#") }
            .filter { $0.hasPrefix("- ") && !$0.lowercased().contains("none stated") }
            .prefix(8).map { $0 }
    }

    /// Rewrites <output>/_index.md from every call folder. Newest first.
    static func writeIndex() {
        let calls = CallStore.allCalls()
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm"
        var md = """
        # Call notes index

        One entry per call, newest first. Written by CallNotes after each summary. Each call's folder has summary.md (summary plus full transcript), transcript.md and meta.json.


        """
        for c in calls {
            let s = summaryBody(c) ?? ""
            let who = Prefs.nonEmpty(c.meta.theirLabel) ?? "not named"
            md += "## \(df.string(from: c.meta.start)) – \(c.meta.title.isEmpty ? "Call" : c.meta.title)\n"
            md += "- With: \(who). Folder: `\(c.folder.lastPathComponent)`\n"
            let g = gist(s)
            if !g.isEmpty { md += "- Gist: \(g)\n" }
            let items = actionItems(s)
            if !items.isEmpty { md += "- Action items:\n" + items.map { "  \($0)" }.joined(separator: "\n") + "\n" }
            if s.isEmpty { md += "- Summary: \(c.meta.summaryStatus ?? "none yet")\n" }
            md += "\n"
        }
        try? md.write(to: Prefs.outputFolder.appendingPathComponent("_index.md"), atomically: true, encoding: .utf8)
    }
}
