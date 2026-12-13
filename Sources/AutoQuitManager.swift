import AppKit
import ApplicationServices
import OSLog

// Mutable state is confined to pollQueue; the singleton reference itself is immutable.
final class AutoQuitManager: @unchecked Sendable {
    static let shared = AutoQuitManager()

    static func parseExclusions(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private let alwaysProtected: Set<String> = ["com.apple.finder"]
    private let gracePeriod: TimeInterval = 30
    private let pollInterval: TimeInterval = 10
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "InternalDisplayOff", category: "AutoQuit")

    // All mutable state below is confined to pollQueue.
    private let pollQueue = DispatchQueue(label: "com.internalDisplayOff.autoquit", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var emptySince: [pid_t: Date] = [:]

    func setEnabled(_ enabled: Bool) {
        pollQueue.sync {
            if enabled {
                guard timer == nil else { return }
                let source = DispatchSource.makeTimerSource(queue: pollQueue)
                source.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .seconds(2))
                source.setEventHandler { [weak self] in self?.poll() }
                source.resume()
                timer = source
                logger.info("Auto-quit enabled.")
            } else {
                timer?.cancel()
                timer = nil
                emptySince.removeAll()
                logger.info("Auto-quit disabled.")
            }
        }
    }

    private func poll() {
        guard AXIsProcessTrusted() else { return }

        let exclusions = Set(Self.parseExclusions(UserDefaults.standard.string(forKey: DefaultsKey.autoQuitExclusions) ?? ""))
        let now = Date()
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let livePIDs = Set(apps.map(\.processIdentifier))
        let windowedPIDs = pidsWithStandardWindows()

        for app in apps {
            let pid = app.processIdentifier
            guard let bundleID = app.bundleIdentifier,
                  !alwaysProtected.contains(bundleID),
                  !exclusions.contains(bundleID) else { continue }

            // Cheap window-server check first; the AX check only confirms apps it reports as windowless.
            if windowedPIDs.contains(pid) {
                emptySince[pid] = nil
                continue
            }
            guard let count = openWindowCount(pid: pid) else { continue }
            if count > 0 {
                emptySince[pid] = nil
                continue
            }

            guard let since = emptySince[pid] else {
                emptySince[pid] = now
                continue
            }

            if now.timeIntervalSince(since) >= gracePeriod {
                logger.info("Quitting \(bundleID, privacy: .public): no windows for \(Int(self.gracePeriod)) s.")
                app.terminate()
                emptySince[pid] = nil
            }
        }

        emptySince = emptySince.filter { livePIDs.contains($0.key) }
    }

    /// PIDs owning at least one layer-0 window, from a single window-server query.
    private func pidsWithStandardWindows() -> Set<pid_t> {
        let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var pids = Set<pid_t>()
        for window in info {
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            pids.insert(pid)
        }
        return pids
    }

    private func openWindowCount(pid: pid_t) -> Int? {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.filter(isStandardWindow).count
    }

    private func isStandardWindow(_ window: AXUIElement) -> Bool {
        var subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole) == .success else {
            return false
        }
        return (subrole as? String) == (kAXStandardWindowSubrole as String)
    }
}
