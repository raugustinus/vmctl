import XCTest
@testable import VMCore

final class VMStatusTests: XCTestCase {
    func testSizes() {
        XCTAssertEqual(VMStatus.size(512), "512 bytes")
        XCTAssertEqual(VMStatus.size(512 << 20), "512 MiB")
        XCTAssertEqual(VMStatus.size(16 << 30), "16 GiB")
        XCTAssertEqual(VMStatus.size(6_650_000_000), "6.2 GiB")
        XCTAssertEqual(VMStatus.size(60 << 30), "60 GiB")
        XCTAssertEqual(VMStatus.size(150 << 30 + 300 << 20), "150 GiB") // no decimals from 100 up
    }

    func testParseGuest() {
        let output = "up 1 hour, 56 minutes\n 63282155520 6442450944\n0.40 0.26 0.29\n"
        XCTAssertEqual(VMStatus.parseGuest(output),
                       VMStatus.Guest(uptime: "1 hour, 56 minutes", rootSize: 63282155520, rootUsed: 6442450944, load: "0.40 0.26 0.29"))
        XCTAssertNil(VMStatus.parseGuest(""))
        XCTAssertNil(VMStatus.parseGuest("up 2 minutes\nFilesystem\n0.1 0.1 0.1"))
        XCTAssertNil(VMStatus.parseGuest("Permission denied (publickey).\n"))
    }

    func testKindAndRender() {
        var config = Configuration(name: "a", cpuCount: 2, memorySize: 1 << 30, macAddress: "x", installed: true)
        XCTAssertEqual(VMStatus.kind(config), "macOS")
        config.guestMajorVersion = 27
        XCTAssertEqual(VMStatus.kind(config), "macOS 27")
        config.kind = "linux"
        XCTAssertEqual(VMStatus.kind(config), "Linux (EFI)")
        config.kernelCommandLine = "console=hvc0"
        XCTAssertEqual(VMStatus.kind(config), "Linux, direct kernel boot")
        XCTAssertEqual(VMStatus.render([("state", "running"), ("directory", "~/x")]), "state      running\ndirectory  ~/x")
    }
}
