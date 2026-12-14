import Foundation

/// Notices when the previous run ended without a normal quit.
///
/// Launch writes a marker; a normal quit removes it. A marker still present at
/// the next launch means the app crashed, was force quit, or was killed. This
/// needs no crash handler and records nothing about what was on screen.
struct UncleanExitMonitor {
    static let markerKey = "analyticsRunningVersion"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Starts this run and returns the version of the previous run if it did
    /// not quit normally.
    func beginRun(version: String) -> String? {
        let previous = defaults.string(forKey: Self.markerKey)
        defaults.set(version, forKey: Self.markerKey)
        return previous
    }

    func endRun() {
        defaults.removeObject(forKey: Self.markerKey)
    }
}
