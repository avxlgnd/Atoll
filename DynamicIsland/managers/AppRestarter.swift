//
//  AppRestarter.swift
//  DynamicIsland
//
//  Quits Atoll and starts it again.
//

import AppKit
import Foundation

enum AppRestarter {
    /// Starts a small helper that waits until this process has exited and then opens the app again,
    /// then quits. (Waiting for the exit avoids a second copy starting while this one is still running.)
    @MainActor
    static func restart() {
        let appPath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let quotedPath = "'" + appPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \(quotedPath)"

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script]
        do {
            try helper.run()
        } catch {
            // Fall back to starting a second copy first, then quitting this one.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
                Task { @MainActor in NSApp.terminate(nil) }
            }
            return
        }
        NSApp.terminate(nil)
    }
}
