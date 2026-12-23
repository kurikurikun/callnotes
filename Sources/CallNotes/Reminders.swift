import AppKit
import EventKit
import SwiftUI

/// Reminds the user to start recording 2 minutes before a call in the calendar.
/// (The reminder to stop a long recording is timed in AppState.tick.)
@MainActor
final class CallReminder {
    static let shared = CallReminder()

    static let lead = 120.0         // seconds before the start
    static let late = 5 * 60.0      // still worth reminding this long after it (Mac was asleep, previous call overran)

    private var handled = Set<String>()
    private var shownFor: Date?     // start of the call the panel is about

    func start() {
        // The setting is on by default, so ask once if calendar access was never asked for.
        if Prefs.remindBeforeCalls, Prefs.welcomeDone, CalendarLink.status == .notDetermined {
            Task { _ = await CalendarLink.requestAccess() }
        }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in CallReminder.shared.check() }
        }
        check()
    }

    func check(now: Date = Date()) {
        if let s = shownFor, AppState.shared.mode != .idle || now > s.addingTimeInterval(Self.late) {
            shownFor = nil
            ReminderPanel.shared.close()
        }
        guard Prefs.remindBeforeCalls, CalendarLink.status == .fullAccess, AppState.shared.mode == .idle else { return }
        let pred = CalendarLink.store.predicateForEvents(withStart: now.addingTimeInterval(-Self.late),
                                                         end: now.addingTimeInterval(Self.lead + 60), calendars: nil)
        let due = Self.due(CalendarLink.store.events(matching: pred), now: now)
            .filter { !handled.contains(Self.key($0)) }
        guard let e = due.first else { return }
        due.forEach { handled.insert(Self.key($0)) }
        show(CalendarLink.suggestion(e))
    }

    func show(_ s: CalendarLink.Suggestion) {
        shownFor = s.start
        ReminderPanel.shared.show(
            icon: "record.circle",
            title: s.eventTitle.isEmpty ? "Call at \(StartView.time.string(from: s.start))"
                                        : "\(StartView.time.string(from: s.start))  \(s.eventTitle)",
            text: "Record this call? Let participants know it is being recorded.",
            action: "Start recording", dismiss: "Not this one",
            onDismiss: { self.shownFor = nil }) {
                self.shownFor = nil
                Task { await AppState.shared.start(title: s.title, theirLabel: s.theirLabel ?? "") }
            }
        NSSound(named: "Glass")?.play()
    }

    /// Calls inside the reminder window, best match first.
    nonisolated static func due(_ events: [EKEvent], now: Date) -> [EKEvent] {
        events.filter { e in
            let wait = e.startDate.timeIntervalSince(now)
            return wait <= lead && wait > -late && e.endDate > now
                && !e.isAllDay && e.status != .canceled && CalendarLink.isCall(e)
        }
        .sorted { CalendarLink.score($0, now) > CalendarLink.score($1, now) }
    }

    /// Title + start, so the same meeting in two calendars reminds once and a moved one reminds again.
    nonisolated static func key(_ e: EKEvent) -> String { "\(e.title ?? "")|\(e.startDate.timeIntervalSince1970)" }
}

/// A small floating panel at the top right that stays until it is answered.
/// Used instead of a notification because banners vanish after a few seconds and
/// are muted by Focus and screen sharing. Never takes focus from the call.
@MainActor
final class ReminderPanel {
    static let shared = ReminderPanel()
    private(set) var panel: NSPanel?

    private final class ClickThroughHost<V: View>: NSHostingView<V> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func show(icon: String, title: String, text: String, action: String, dismiss: String,
              onDismiss: @escaping () -> Void = {}, onAction: @escaping () -> Void) {
        close()
        let host = ClickThroughHost(rootView: ReminderView(
            icon: icon, title: title, text: text, action: action, dismiss: dismiss,
            onAction: { [weak self] in self?.close(); onAction() },
            onDismiss: { [weak self] in self?.close(); onDismiss() }))
        let size = host.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.contentView = host
        if let f = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: f.maxX - size.width - 16, y: f.maxY - size.height - 12))
        }
        p.orderFrontRegardless()
        panel = p
    }

    func close() {
        panel?.close()
        panel = nil
    }
}

private struct ReminderView: View {
    let icon: String, title: String, text: String, action: String, dismiss: String
    let onAction: () -> Void, onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title).foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline).lineLimit(2)
                Text(text).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(dismiss, action: onDismiss)
                    Button(action, action: onAction).buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
    }
}
