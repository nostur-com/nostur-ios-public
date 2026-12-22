#if DEBUG
import UIKit
import MetricKit

/// Local-only diagnostics. A new process alone doesn't tell us why the old one exited.
final class RefreshDiagnostics: NSObject, MXMetricManagerSubscriber {
    private static let subscriber = RefreshDiagnostics()
    private static var defaults: UserDefaults { .standard }
    @MainActor private static var activation = "New process"
    @MainActor private static var activated = false
    @MainActor private static var wasBackgrounded = false

    @MainActor static func launch() {
        MXMetricManager.shared.add(subscriber)
        if UIApplication.shared.applicationState == .background { activation = "Background launch" }
    }

    @MainActor static func active() {
        if activated && wasBackgrounded { activation = "Warm resume" }
        if let ids = defaults.stringArray(forKey: "diag.preparedIDs"), !ids.isEmpty {
            defaults.removeObject(forKey: "diag.preparedIDs")
            let context = DataProvider.shared().newTaskContext()
            context.perform {
                guard let blocked = try? CloudBlocked.fetchBlockedPubkeys(context: context) else { return }
                let sample = BackgroundPostContext.inspect(Event.fetchEvents(ids, context: context), blocked: blocked, context: context)
                defaults.set("At reopen · \(sample.ready)/\(ids.count) · \(Date().formatted())", forKey: "diag.atReopen")
            }
        }
        activated = true
        wasBackgrounded = false
    }

    @MainActor static func background() {
        wasBackgrounded = true
        defaults.set(Date(), forKey: "diag.background")
        defaults.set(footprint(), forKey: "diag.before")
        defaults.removeObject(forKey: "diag.after")
    }

    static func trimmed() {
        defaults.set(footprint(), forKey: "diag.after")
    }

    private static func footprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "?" }
        return "\(info.phys_footprint / 1048576) MiB"
    }

    static func recordRefresh(isList: Bool, start: Date, finished: Bool, batches: Int) {
        let duration = String(format: "%.2fs", Date().timeIntervalSince(start))
        defaults.set("\(isList ? "List" : "Following") · \(start.formatted()) · \(finished ? "relay response" : "timeout") · \(duration) · \(batches) import signals",
                     forKey: "diag.feedRefresh")
    }

    static func recordContext(before: BackgroundPostContext, after: BackgroundPostContext) {
        defaults.set(after.postIDs, forKey: "diag.preparedIDs")
        defaults.set("Authors and references ready · \(before.ready)/\(before.total) → \(after.ready)/\(after.total) · \(Date().formatted())",
                     forKey: "diag.postContext")
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        guard let payload = payloads.last, let exits = payload.applicationExitMetrics?.backgroundExitData else { return }
        let peak = payload.memoryMetrics?.peakMemoryUsage.converted(to: .megabytes).value
        let peakText = peak.map { String(format: "%.0f MB", $0) } ?? "?"
        Self.defaults.set("MetricKit through \(payload.timeStampEnd.formatted()) · peak \(peakText) · background exits (pressure \(exits.cumulativeMemoryPressureExitCount), limit \(exits.cumulativeMemoryResourceLimitExitCount))", forKey: "diag.exits")
    }

    @MainActor static var summary: String {
        let before = defaults.string(forKey: "diag.before") ?? "–"
        let after = defaults.string(forKey: "diag.after") ?? "–"
        let refresh = defaults.string(forKey: "diag.feedRefresh") ?? "no run recorded"
        return "\(activation) · background \(before) → \(after)\nFeed · \(refresh)"
    }

    @MainActor static var report: String {
        let date = (defaults.object(forKey: "diag.background") as? Date)?.formatted() ?? "–"
        let context = defaults.string(forKey: "diag.postContext") ?? "No post preparation yet"
        let reopening = defaults.string(forKey: "diag.atReopen") ?? "No reopening sample yet"
        return "\(summary)\n\(context)\n\(reopening)\nLast background \(date) · now \(footprint())\n\(defaults.string(forKey: "diag.exits") ?? "No MetricKit report yet")"
    }
}
#endif
