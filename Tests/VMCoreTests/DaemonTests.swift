import XCTest
import Foundation
import Darwin
@testable import VMCore

final class DaemonTests: XCTestCase {
    /// The value of the first line of `vmctl status`, `state  <phase>`.
    static func state(_ output: String) -> String {
        let first = output.split(separator: "\n").first.map(String.init) ?? ""
        return first.hasPrefix("state ") ? first.dropFirst(6).trimmingCharacters(in: .whitespaces) : first
    }
    func testIndependentClientsAndExclusiveSupervisor() throws {
        guard let bin = ProcessInfo.processInfo.environment["VMCTL_TEST_BIN"] else {
            throw XCTSkip("Set VMCTL_TEST_BIN to the signed bin directory for daemon integration tests.")
        }
        let root = URL(fileURLWithPath: "/tmp/vmctl-test-\(UUID().uuidString.prefix(8))")
        let store = try Store(root: root)
        let dir = try store.vm("mac"); try Store.directory(dir)
        // If status opens the image, this FIFO blocks. No valid config exists either.
        XCTAssertEqual(mkfifo(dir.appendingPathComponent("disk.img").path, 0o600), 0)
        var environment = ProcessInfo.processInfo.environment; environment["VMCTL_HOME"] = root.path
        let daemon = Process(); daemon.executableURL = URL(fileURLWithPath: bin).appendingPathComponent("vmd")
        daemon.environment = environment; daemon.standardOutput = FileHandle.nullDevice
        let errors = Pipe(); daemon.standardError = errors
        try daemon.run()
        defer {
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
        }
        var ready = false
        for _ in 0..<100 {
            if let fd = try? Wire.connect(store.socketPath) { close(fd); ready = true; break }
            if !daemon.isRunning { break }; usleep(50_000)
        }
        if !ready {
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            XCTFail("Daemon failed: \(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
            return
        }
        func client(_ args: [String]) throws -> (Int32, String) {
            let process = Process(); process.executableURL = URL(fileURLWithPath: bin).appendingPathComponent("vmctl")
            process.arguments = args; process.environment = environment
            let output = Pipe(); process.standardOutput = output; process.standardError = output
            try process.run(); process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        for _ in 0..<3 {
            let result = try client(["status", "mac"])
            XCTAssertEqual(result.0, 0); XCTAssertEqual(Self.state(result.1), "stopped")
            XCTAssertTrue(daemon.isRunning)
        }
        XCTAssertEqual(try client(["stop", "mac"]).1, "stopped\n")
        XCTAssertEqual(try client(["stop", "mac", "--force"]).1, "stopped\n")
        XCTAssertEqual(try client(["stop", "mac", "--force", "extra"]).0, 1)
        XCTAssertEqual(try client(["usb", "on", "mac"]).0, 1)
        XCTAssertEqual(try client(["start", "mac"]).0, 1)
        XCTAssertEqual(Self.state(try client(["status", "mac"]).1), "stopped")
        XCTAssertEqual(try client(["status", "../escape"]).0, 1)
        XCTAssertEqual(try client(["ip", "mac"]).0, 1)
        let consoleResult = try client(["console", "mac"])
        XCTAssertEqual(consoleResult.0, 1)
        XCTAssertTrue(consoleResult.1.contains("not_running"))
        XCTAssertEqual(try client(["console", "mac", "extra"]).0, 1)
        XCTAssertTrue(daemon.isRunning)
        try Store.directory(try store.vm("dev"))
        XCTAssertEqual(symlink(dir.path, root.appendingPathComponent("vms/alias").path), 0)
        XCTAssertEqual(try client(["list"]).1, "NAME\tSTATE\tIP\ndev\tstopped\t-\nmac\tstopped\t-\n")
        XCTAssertEqual(try client(["list", "mac"]).0, 1)
        var booted = Configuration(name: "mac", cpuCount: 4, memorySize: 8_589_934_592, macAddress: "02:00:00:00:00:01", installed: true)
        booted.guestMajorVersion = 27; booted.firstBootAvailable = false
        try Store.write(JSONEncoder().encode(booted), to: dir.appendingPathComponent("config.json"))
        let provisionFD = try Wire.connect(store.socketPath)
        defer { close(provisionFD) }
        try Wire.send(Request(command: "provision", name: "mac", provisioning: Provisioning(username: "dev", fullName: "Developer", password: "test-only-secret")), to: provisionFD)
        let refusal = try Wire.receive(Reply.self, from: provisionFD)
        XCTAssertEqual(refusal.error?.code, "first_boot_required")
        XCTAssertFalse(String(decoding: try Store.read(dir.appendingPathComponent("config.json")), as: UTF8.self).contains("test-only-secret"))
        let second = Process(); second.executableURL = daemon.executableURL; second.environment = environment
        second.standardOutput = FileHandle.nullDevice; second.standardError = FileHandle.nullDevice
        try second.run(); second.waitUntilExit()
        XCTAssertNotEqual(second.terminationStatus, 0)
        let fd = try Wire.connect(store.socketPath); defer { close(fd) }
        try Wire.send(Request(command: "not-a-command", name: "mac"), to: fd)
        XCTAssertEqual(try Wire.receive(Reply.self, from: fd).error?.code, "invalid_command")
        var st = stat(); XCTAssertEqual(lstat(store.socketPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        daemon.terminate(); daemon.waitUntilExit()
        XCTAssertEqual(daemon.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.socketPath))
        // A crashed daemon leaves a socket/PID behind. The next client must
        // recover via the lock, auto-start a daemon, and survive client exit.
        let stale = try Wire.socket()
        try Wire.address(store.socketPath) { address, length in
            XCTAssertEqual(Darwin.bind(stale, address, length), 0)
        }
        close(stale)
        try Store.write(Data("999999\n".utf8), to: root.appendingPathComponent("daemon.pid"))
        XCTAssertEqual(Self.state(try client(["status", "mac"]).1), "stopped")
        let pidText = String(decoding: try Store.read(root.appendingPathComponent("daemon.pid")), as: UTF8.self)
        let spawnedPID = try XCTUnwrap(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { _ = kill(spawnedPID, SIGTERM) }
        XCTAssertNotEqual(spawnedPID, 999999)
        XCTAssertEqual(Self.state(try client(["status", "mac"]).1), "stopped")
        XCTAssertEqual(kill(spawnedPID, SIGTERM), 0)
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: store.socketPath) { break }
            usleep(20_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.socketPath))
    }

    /// Linux VMs need no guest image to exercise the EFI lifecycle: create, boot to firmware, stop.
    func testLinuxLifecycleWithoutGuestImage() throws {
        guard let bin = ProcessInfo.processInfo.environment["VMCTL_TEST_BIN"] else {
            throw XCTSkip("Set VMCTL_TEST_BIN to the signed bin directory for daemon integration tests.")
        }
        let root = URL(fileURLWithPath: "/tmp/vmctl-test-\(UUID().uuidString.prefix(8))")
        let store = try Store(root: root)
        var environment = ProcessInfo.processInfo.environment; environment["VMCTL_HOME"] = root.path
        let daemon = Process(); daemon.executableURL = URL(fileURLWithPath: bin).appendingPathComponent("vmd")
        daemon.environment = environment; daemon.standardOutput = FileHandle.nullDevice; daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer {
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
        }
        var ready = false
        for _ in 0..<100 {
            if let fd = try? Wire.connect(store.socketPath) { close(fd); ready = true; break }
            if !daemon.isRunning { break }; usleep(50_000)
        }
        XCTAssertTrue(ready, "daemon did not start")
        func client(_ args: [String]) throws -> (Int32, String) {
            let process = Process(); process.executableURL = URL(fileURLWithPath: bin).appendingPathComponent("vmctl")
            process.arguments = args; process.environment = environment
            let output = Pipe(); process.standardOutput = output; process.standardError = output
            try process.run(); process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        func run(_ tool: String, _ args: [String]) throws -> String {
            let process = Process(); process.executableURL = URL(fileURLWithPath: tool); process.arguments = args
            let output = Pipe(); process.standardOutput = output; process.standardError = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit(); return text
        }
        let key = CloudInitTests.key
        XCTAssertEqual(try client(["create", "lin"]).0, 1)
        XCTAssertEqual(try client(["create", "lin", "--linux", "--image"]).0, 1)
        XCTAssertEqual(try client(["create", "lin", "--linux", "--image", "relative.img"]).0, 1)
        let created = try client(["create", "lin", "--linux"])
        if created.1.contains("unsupported_host") { throw XCTSkip("Virtualization is unavailable in this environment.") }
        XCTAssertEqual(created.0, 0, created.1); XCTAssertEqual(created.1, "created\n")
        let dir = try store.existing("lin")
        for file in ["config.json", "machine-identifier", "efi-variable-store", "disk.img"] {
            XCTAssertNoThrow(try Store.check(dir.appendingPathComponent(file)), file)
        }
        var config = try JSONDecoder().decode(Configuration.self, from: Store.read(dir.appendingPathComponent("config.json")))
        XCTAssertTrue(config.isLinux); XCTAssertTrue(config.installed); XCTAssertEqual(config.firstBootAvailable, true)
        var defaultDisk = stat()
        XCTAssertEqual(stat(dir.appendingPathComponent("disk.img").path, &defaultDisk), 0)
        XCTAssertEqual(defaultDisk.st_size, 20 << 30) // Linux default; macOS keeps 64 GiB
        XCTAssertEqual(try client(["create", "lin", "--linux"]).0, 1) // never overwrite
        XCTAssertEqual(try client(["list"]).1, "NAME\tSTATE\tIP\nlin\tstopped\t-\n")
        let missing = try client(["start", "lin", "--iso", "/nonexistent/installer.iso"])
        XCTAssertEqual(missing.0, 1); XCTAssertTrue(missing.1.contains("not found"), missing.1)
        let wrongArch = root.appendingPathComponent("debian-13.7.0-amd64-netinst.iso")
        try Data(count: 4096).write(to: wrongArch)
        let rejected = try client(["start", "lin", "--iso", wrongArch.path])
        XCTAssertEqual(rejected.0, 1); XCTAssertTrue(rejected.1.contains("arm64"), rejected.1)
        XCTAssertEqual(try client(["create", "lin2", "--linux", "--image", wrongArch.path]).0, 1)
        XCTAssertEqual(try client(["create", "lin3", "--linux", "--disk"]).0, 1)
        XCTAssertEqual(try client(["create", "lin3", "--linux", "--disk", "0G"]).0, 1)
        XCTAssertEqual(try client(["create", "lin3", "--linux", "--disk", "20X"]).0, 1)
        let tooSmall = try client(["create", "lin3", "--linux", "--disk", "500M"])
        XCTAssertEqual(tooSmall.0, 1); XCTAssertTrue(tooSmall.1.contains("invalid_disk_size"), tooSmall.1)
        XCTAssertEqual(try client(["create", "lin3", "--linux", "--disk", "2G"]).1, "created\n")
        var diskInfo = stat()
        XCTAssertEqual(stat(try store.existing("lin3").appendingPathComponent("disk.img").path, &diskInfo), 0)
        XCTAssertEqual(diskInfo.st_size, 2 << 30)
        XCTAssertEqual(config.cpuCount, 4); XCTAssertEqual(config.memorySize, 8 << 30) // Linux defaults
        XCTAssertEqual(try client(["create", "lin5", "--linux", "--cpus"]).0, 1)
        XCTAssertEqual(try client(["create", "lin5", "--linux", "--cpus", "0"]).0, 1)
        XCTAssertEqual(try client(["create", "lin5", "--linux", "--cpus", "two"]).0, 1)
        XCTAssertEqual(try client(["create", "lin5", "--linux", "--memory", "lots"]).0, 1)
        XCTAssertEqual(try client(["create", "lin5", "--restore", "/x.ipsw", "--cpus", "2"]).0, 1) // Linux only
        let tooManyCPUs = try client(["create", "lin5", "--linux", "--cpus", "4096"])
        XCTAssertEqual(tooManyCPUs.0, 1); XCTAssertTrue(tooManyCPUs.1.contains("invalid_cpu_count"), tooManyCPUs.1)
        let tooMuchMemory = try client(["create", "lin5", "--linux", "--memory", "1024T"])
        XCTAssertEqual(tooMuchMemory.0, 1); XCTAssertTrue(tooMuchMemory.1.contains("invalid_memory_size"), tooMuchMemory.1)
        XCTAssertThrowsError(try store.existing("lin5")) // rejected before the directory is reserved
        let small = try client(["create", "lin5", "--linux", "--cpus", "1", "--memory", "512M"])
        XCTAssertEqual(small.0, 0, small.1); XCTAssertEqual(small.1, "created\n")
        let smallConfig = try JSONDecoder().decode(Configuration.self, from: Store.read(try store.existing("lin5").appendingPathComponent("config.json")))
        XCTAssertEqual(smallConfig.cpuCount, 1); XCTAssertEqual(smallConfig.memorySize, 512 << 20)
        XCTAssertEqual(try client(["rm", "lin5"]).1, "removed\n")
        // --share: an existing directory only, stored with its read-only flag, and attached at boot.
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let missingShare = try client(["create", "lin7", "--linux", "--share", root.appendingPathComponent("nope").path])
        XCTAssertEqual(missingShare.0, 1); XCTAssertTrue(missingShare.1.contains("not found"), missingShare.1)
        let fileShare = try client(["create", "lin7", "--linux", "--share", wrongArch.path])
        XCTAssertEqual(fileShare.0, 1); XCTAssertTrue(fileShare.1.contains("must be a directory"), fileShare.1)
        let homeShare = try client(["create", "lin7", "--linux", "--share", NSHomeDirectory()])
        XCTAssertEqual(homeShare.0, 1); XCTAssertTrue(homeShare.1.contains("whole home"), homeShare.1)
        XCTAssertEqual(try client(["create", "lin7", "--restore", "/x.ipsw", "--share", project.path]).0, 1) // Linux only
        XCTAssertThrowsError(try store.existing("lin7"))
        XCTAssertEqual(try client(["create", "lin7", "--linux", "--share", project.path + ":ro"]).1, "created\n")
        let shared = try JSONDecoder().decode(Configuration.self, from: Store.read(try store.existing("lin7").appendingPathComponent("config.json")))
        XCTAssertEqual(shared.share, project.standardizedFileURL.path); XCTAssertEqual(shared.shareReadOnly, true)
        let sharedStart = try client(["start", "lin7"])
        XCTAssertEqual(sharedStart.0, 0, sharedStart.1)
        XCTAssertEqual(try client(["stop", "lin7", "--force"]).1, "stopped\n")
        try FileManager.default.removeItem(at: project)
        let movedShare = try client(["start", "lin7"]) // a moved or deleted project fails the start, not the guest mount
        XCTAssertEqual(movedShare.0, 1); XCTAssertTrue(movedShare.1.contains("not found"), movedShare.1)
        XCTAssertEqual(try client(["rm", "lin7"]).1, "removed\n")
        // Direct kernel boot: only the header is checked at create time.
        let kernelFile = root.appendingPathComponent("Image")
        try (KernelBootTests.imageHeader() + Data(count: 4096)).write(to: kernelFile)
        let gzipKernel = root.appendingPathComponent("vmlinuz")
        try Data([0x1F, 0x8B] + [UInt8](repeating: 0, count: 62)).write(to: gzipKernel)
        let initrdFile = root.appendingPathComponent("initrd.img")
        try Data(count: 1024).write(to: initrdFile)
        XCTAssertEqual(try client(["create", "lin6", "--linux", "--initrd", initrdFile.path]).0, 1) // requires --kernel
        XCTAssertEqual(try client(["create", "lin6", "--linux", "--kernel", kernelFile.path, "--cmdline", ""]).0, 1)
        let compressed = try client(["create", "lin6", "--linux", "--kernel", gzipKernel.path])
        XCTAssertEqual(compressed.0, 1); XCTAssertTrue(compressed.1.contains("gunzip"), compressed.1)
        XCTAssertThrowsError(try store.existing("lin6"))
        let direct = try client(["create", "lin6", "--linux", "--kernel", kernelFile.path, "--initrd", initrdFile.path,
                                 "--cmdline", "console=hvc0 root=/dev/vda1 rw", "--cpus", "1", "--memory", "512M"])
        XCTAssertEqual(direct.0, 0, direct.1); XCTAssertEqual(direct.1, "created\n")
        let directDir = try store.existing("lin6")
        for file in ["kernel", "initrd", "disk.img"] { XCTAssertNoThrow(try Store.check(directDir.appendingPathComponent(file)), file) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directDir.appendingPathComponent("efi-variable-store").path))
        let directConfig = try JSONDecoder().decode(Configuration.self, from: Store.read(directDir.appendingPathComponent("config.json")))
        XCTAssertTrue(directConfig.bootsKernel); XCTAssertEqual(directConfig.kernelCommandLine, "console=hvc0 root=/dev/vda1 rw")
        let noConsole = try client(["console", "lin6"])
        XCTAssertEqual(noConsole.0, 1); XCTAssertTrue(noConsole.1.contains("console.log"), noConsole.1)
        let directISO = try client(["start", "lin6", "--iso", initrdFile.path])
        XCTAssertEqual(directISO.0, 1); XCTAssertTrue(directISO.1.contains("kernel-boot"), directISO.1)
        XCTAssertEqual(try client(["rm", "lin6"]).1, "removed\n")
        let bigImage = root.appendingPathComponent("big.raw")
        let bigHandle = try FileHandle(forWritingTo: { FileManager.default.createFile(atPath: bigImage.path, contents: nil); return bigImage }())
        try bigHandle.truncate(atOffset: 3 << 30); try bigHandle.close()
        let tooBig = try client(["create", "lin4", "--linux", "--image", bigImage.path, "--disk", "2G"])
        XCTAssertEqual(tooBig.0, 1); XCTAssertTrue(tooBig.1.contains("image_too_large"), tooBig.1)
        XCTAssertThrowsError(try store.existing("lin4"))
        XCTAssertEqual(try client(["start", "lin", "--ssh-key", key]).0, 1) // requires --user
        XCTAssertEqual(try client(["start", "lin", "--user", "dev", "--ssh-key", "ssh-ed25519 bogus"]).0, 1)
        XCTAssertEqual(try client(["start", "lin", "--user", "root", "--ssh-key", key]).0, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("cloud-init.img").path))
        let iso = root.appendingPathComponent("installer.iso")
        try Data(count: 1 << 20).write(to: iso)
        let keyFile = root.appendingPathComponent("id.pub")
        try Data("# comment\n\n\(key)\n".utf8).write(to: keyFile)
        let started = try client(["start", "lin", "--iso", iso.path, "--user", "dev", "--full-name", "Developer", "--ssh-key", keyFile.path])
        XCTAssertEqual(started.0, 0, started.1); XCTAssertTrue(started.1.hasPrefix("running\n") && started.1.contains("lin.vm"), started.1)
        XCTAssertNoThrow(try Store.check(dir.appendingPathComponent("cloud-init.img")))
        XCTAssertEqual(Self.state(try client(["status", "lin"]).1), "running")
        // EFI Linux VMs get the virtio console too. This firmware-only guest writes nothing to it.
        XCTAssertNoThrow(try Store.check(ConsoleLog.url(in: dir)))
        let consoleLog = try client(["logs", "lin", "--console"])
        XCTAssertEqual(consoleLog.0, 0, consoleLog.1)
        let busy = try client(["rm", "lin"])
        XCTAssertEqual(busy.0, 1); XCTAssertTrue(busy.1.contains("busy"), busy.1)
        XCTAssertEqual(try client(["start", "lin"]).1, "running\n")
        // A firmware-only guest never requests a lease, so the running row shows "-" rather than an address.
        XCTAssertEqual(try client(["list"]).1, "NAME\tSTATE\tIP\nlin\trunning\t-\nlin3\tstopped\t-\n")
        // Linux guests run side by side: a second start is not refused as busy, and each stops on its own.
        let second = try client(["start", "lin3"])
        XCTAssertEqual(second.0, 0, second.1); XCTAssertEqual(second.1, "running\n")
        let busySecond = try client(["rm", "lin3"])
        XCTAssertEqual(busySecond.0, 1); XCTAssertTrue(busySecond.1.contains("busy"), busySecond.1)
        XCTAssertEqual(try client(["stop", "lin3", "--force"]).1, "stopped\n")
        XCTAssertEqual(Self.state(try client(["status", "lin3"]).1), "stopped")
        XCTAssertEqual(try client(["stop", "lin", "--force"]).1, "stopped\n")
        XCTAssertEqual(Self.state(try client(["status", "lin"]).1), "stopped")
        // Provisioning pins a host key generated on the host and writes lin's ssh_config block.
        let seedBytes = try Data(contentsOf: dir.appendingPathComponent("cloud-init.img"))
        XCTAssertNotNil(seedBytes.range(of: Data("ed25519_private".utf8)))
        let pinned = String(decoding: try Store.read(try store.knownHosts("lin")), as: UTF8.self)
        XCTAssertTrue(pinned.hasPrefix("lin.vm ssh-ed25519 AAAA") && pinned.hasSuffix("\n"), pinned)
        XCTAssertNotNil(seedBytes.range(of: Data(pinned.split(separator: " ")[2].trimmingCharacters(in: .newlines).utf8)))
        var sshConfig = String(decoding: try Store.read(store.sshConfig), as: UTF8.self)
        XCTAssertTrue(sshConfig.contains("Host lin.vm\n  User dev\n"), sshConfig)
        XCTAssertTrue(sshConfig.contains("IdentityFile \"\(root.appendingPathComponent("id").path)\""), sshConfig)
        // ssh itself parses the block through an Include, the way ~/.ssh/config will.
        let includer = root.appendingPathComponent("includer")
        try Store.write(Data("Include \(store.sshConfig.path)\nHost *\n  ForwardAgent yes\n".utf8), to: includer)
        let resolved = try run("/usr/bin/ssh", ["-G", "-F", includer.path, "lin.vm"])
        let linKnownHosts = try store.knownHosts("lin").path
        XCTAssertTrue(resolved.contains("user dev\n") && resolved.contains("forwardagent no\n") && resolved.contains("stricthostkeychecking true\n")
                      && resolved.contains("userknownhostsfile \(linKnownHosts)") && resolved.contains(" ip lin)\" 22'"), resolved)
        // VMs vmctl did not provision need the user and a host key supplied.
        let noUser = try client(["ssh-config", "lin3"])
        XCTAssertEqual(noUser.0, 1); XCTAssertTrue(noUser.1.contains("ssh_user_unknown"), noUser.1)
        let noKey = try client(["ssh-config", "lin3", "--user", "dev"])
        XCTAssertEqual(noKey.0, 1); XCTAssertTrue(noKey.1.contains("host_key_unknown"), noKey.1)
        XCTAssertEqual(try client(["ssh-config", "lin3", "--host-key", "ssh-ed25519 bogus"]).0, 1)
        let manual = try client(["ssh-config", "lin3", "--host-key", key, "--identity", "/tmp/k"])
        XCTAssertEqual(manual.0, 0, manual.1); XCTAssertTrue(manual.1.hasPrefix("# BEGIN vmctl lin3\nHost lin3.vm\n  User dev\n"), manual.1)
        let all = try client(["ssh-config"])
        XCTAssertEqual(all.0, 0, all.1); XCTAssertTrue(all.1.contains("Host lin.vm") && all.1.contains("Host lin3.vm"), all.1)
        sshConfig = String(decoding: try Store.read(store.sshConfig), as: UTF8.self)
        XCTAssertEqual(sshConfig.components(separatedBy: "# BEGIN vmctl lin\n").count, 2, sshConfig) // regenerated in place, not duplicated
        config = try JSONDecoder().decode(Configuration.self, from: Store.read(dir.appendingPathComponent("config.json")))
        XCTAssertEqual(config.firstBootAvailable, false)
        let retry = try client(["start", "lin", "--user", "dev", "--ssh-key", key])
        XCTAssertEqual(retry.0, 1); XCTAssertTrue(retry.1.contains("first_boot_required"), retry.1)
        XCTAssertEqual(try client(["start", "lin"]).1, "running\n") // plain boot from disk, no installer
        XCTAssertEqual(try client(["stop", "lin", "--force"]).1, "stopped\n")
        XCTAssertEqual(try client(["rm"]).0, 1) // never defaults the name
        XCTAssertEqual(try client(["rm", "lin3"]).1, "removed\n")
        XCTAssertThrowsError(try store.existing("lin3"))
        sshConfig = String(decoding: try Store.read(store.sshConfig), as: UTF8.self)
        XCTAssertFalse(sshConfig.contains("lin3"), sshConfig); XCTAssertTrue(sshConfig.contains("Host lin.vm"), sshConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try store.knownHosts("lin3").path))
        XCTAssertEqual(try client(["rm", "lin3"]).0, 1)
        XCTAssertEqual(try client(["list"]).1, "NAME\tSTATE\tIP\nlin\tstopped\t-\n")
        let logs = try client(["logs", "lin"]).1
        XCTAssertTrue(logs.contains("linux_vm_created") && logs.contains("starting_with_provisioning") && logs.contains("forced_shutdown"), logs)
        // A widened ssh_config makes rm fail before anything is deleted, and says how to fix it.
        XCTAssertEqual(chmod(store.sshConfig.path, 0o644), 0)
        let refused = try client(["rm", "lin"])
        XCTAssertEqual(refused.0, 1); XCTAssertTrue(refused.1.contains("chmod 600"), refused.1)
        XCTAssertNoThrow(try store.existing("lin"))
        XCTAssertEqual(chmod(store.sshConfig.path, 0o600), 0)
        XCTAssertEqual(try client(["rm", "lin"]).1, "removed\n") // last active name, now stopped
        XCTAssertFalse(String(decoding: try Store.read(store.sshConfig), as: UTF8.self).contains("vmctl lin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try store.knownHosts("lin").path))
        XCTAssertEqual(try client(["status", "lin"]).0, 1)
        daemon.terminate(); daemon.waitUntilExit()
        XCTAssertEqual(daemon.terminationStatus, 0)
    }
}
