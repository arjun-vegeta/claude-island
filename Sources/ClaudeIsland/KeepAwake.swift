import Foundation
import IOKit

/// The two switches beside New chat that stop the Mac from sleeping.
final class KeepAwake: ObservableObject {
    /// `caffeinate -i` is running: the Mac won't sleep from being idle. Closing the lid still puts it to sleep.
    @Published private(set) var caffeinated = false
    /// `pmset disablesleep` is on: the Mac never sleeps, even with the lid closed. It's a system setting that
    /// outlives the island and can be changed elsewhere, so it's always read from the system, never saved here.
    @Published private(set) var sleepDisabled = KeepAwake.readSleepDisabled()

    /// The island's own caffeinate. Others (Claude Code runs some) are left alone.
    private var caffeinate: Process?
    private static let savedKey = "caffeinated"

    /// Turns caffeinate back on if it was on when the island last quit, for example to update.
    func start() {
        if Settings.defaults.bool(forKey: Self.savedKey) { try? setCaffeinated(true) }
    }

    func setCaffeinated(_ on: Bool) throws {
        if on, caffeinate == nil {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            // -w ends it when the island quits, however that happens.
            process.arguments = ["-i", "-w", String(ProcessInfo.processInfo.processIdentifier)]
            process.terminationHandler = { [weak self] ended in
                DispatchQueue.main.async {
                    // Stopped by something else, so the button shouldn't still say it's on.
                    guard let self, self.caffeinate === ended else { return }
                    self.caffeinate = nil
                    self.save(false)
                }
            }
            try process.run()
            caffeinate = process
        } else if !on {
            let process = caffeinate
            caffeinate = nil
            process?.terminate()
        }
        save(on)
    }

    private func save(_ on: Bool) {
        caffeinated = on
        Settings.defaults.set(on, forKey: Self.savedKey)
    }

    /// Lets this account run exactly the two commands below as root without a password. sudo ignores names
    /// with a dot in this folder, so the file isn't used until it has been checked and renamed.
    private static let rulePath = "/private/etc/sudoers.d/claude-island"
    private static var rule: String {
        "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
    }

    /// Changes it without a password, using the rule. False if the rule isn't there or doesn't work.
    static func setSleepDisabledWithRule(_ on: Bool) -> Bool {
        guard FileManager.default.fileExists(atPath: rulePath) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        waitUntilSleepDisabled(is: on)
        return true
    }

    /// Changes it with an administrator's password, and adds the rule so the next time doesn't need one.
    /// Waits for the answer; cancelling changes nothing and isn't an error.
    static func setSleepDisabledWithPassword(_ on: Bool) throws {
        let prompt = (on ? "Claude Island wants to keep your Mac awake, even with the lid closed."
                         : "Claude Island wants to let your Mac sleep again.")
            + " It also adds a rule (\(rulePath)) so switching this on or off won't need your password again."
        do {
            try TerminalBridge.run("""
            do shell script "\(installRuleScript); /usr/bin/pmset -a disablesleep \(on ? 1 : 0)" with prompt "\(prompt)" with administrator privileges
            """)
            waitUntilSleepDisabled(is: on)
        } catch TerminalError.failed(let message) where message.contains("(-128)") {}
    }

    /// Run as root. The rule only goes live if visudo accepts it; a broken one could stop sudo working.
    /// It's quoted inside AppleScript, so it has no double quotes or backslashes.
    private static var installRuleScript: String {
        let new = "/private/etc/sudoers.d/.claude-island.new"
        return "/bin/mkdir -p /private/etc/sudoers.d && /bin/echo '\(rule)' > \(new)"
            + " && /usr/sbin/chown root:wheel \(new) && /bin/chmod 440 \(new)"
            + " && /usr/sbin/visudo -cqf \(new) && /bin/mv -f \(new) \(rulePath) || /bin/rm -f \(new)"
    }

    /// pmset returns before the power manager has applied the change.
    private static func waitUntilSleepDisabled(is on: Bool) {
        for _ in 0..<20 where readSleepDisabled() != on { usleep(100_000) }
    }

    func refresh() {
        let now = Self.readSleepDisabled()
        if now != sleepDisabled { sleepDisabled = now }
    }

    /// What `pmset -g` shows as SleepDisabled, straight from the kernel's power manager.
    private static func readSleepDisabled() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? Bool ?? false
    }
}
