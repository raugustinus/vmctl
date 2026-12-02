import Foundation

/// The pieces of `vmctl status` that do not need the daemon, the disk or the guest: formatting,
/// and parsing what one SSH command reports from inside a running Linux guest.
public enum VMStatus {
    /// What the guest says about itself: its root file system, how long it has been up, its load.
    public struct Guest: Equatable {
        public let uptime: String
        public let rootSize: UInt64
        public let rootUsed: UInt64
        public let load: String
        public init(uptime: String, rootSize: UInt64, rootUsed: UInt64, load: String) {
            self.uptime = uptime; self.rootSize = rootSize; self.rootUsed = rootUsed; self.load = load
        }
    }

    /// Run in the guest as the --user account. Three lines: `up 1 hour, 56 minutes`, the size and
    /// used bytes of /, and the 1, 5 and 15 minute load averages.
    public static let guestCommand = "uptime -p; df -B1 --output=size,used / | tail -n 1; cut -d' ' -f1-3 /proc/loadavg"

    public static func parseGuest(_ output: String) -> Guest? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 3 else { return nil }
        let sizes = lines[1].split(separator: " ", omittingEmptySubsequences: true).compactMap { UInt64($0) }
        guard sizes.count == 2, lines[0].hasPrefix("up "), lines[2].split(separator: " ").count == 3 else { return nil }
        return Guest(uptime: String(lines[0].dropFirst(3)), rootSize: sizes[0], rootUsed: sizes[1], load: lines[2])
    }

    /// Binary units, one decimal below 100 when it is not whole: 512 MiB, 16 GiB, 6.2 GiB.
    public static func size(_ bytes: UInt64) -> String {
        let units = ["bytes", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes), unit = 0
        while value >= 1024, unit < units.count - 1 { value /= 1024; unit += 1 }
        if unit == 0 { return "\(bytes) bytes" }
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() || rounded >= 100 ? "\(Int(rounded.rounded())) \(units[unit])" : String(format: "%.1f %@", rounded, units[unit])
    }

    public static func kind(_ config: Configuration) -> String {
        if config.bootsKernel { return "Linux, direct kernel boot" }
        if config.isLinux { return "Linux (EFI)" }
        return config.guestMajorVersion.map { "macOS \($0)" } ?? "macOS"
    }

    /// `label  value` rows with the values in one column.
    public static func render(_ rows: [(String, String)]) -> String {
        let width = rows.map(\.0.count).max() ?? 0
        return rows.map { $0.0.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + $0.1 }.joined(separator: "\n")
    }
}
