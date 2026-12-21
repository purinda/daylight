import DaylightHosts
import Foundation
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// Pair a fresh client with `run` by PIN on loopback, then save `access`.
func pairDirectClient(_ run: HostRun, access: HostAccess = .all,
                      store: IsolatedPairings = .init()) async throws -> (SunshineSessionClient, Data) {
    let client = SunshineSessionClient(store: store)
    let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
    try await client.pair(id: run.id, endpoint: endpoint) { pin in
        do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
    }
    let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
    if access != .all { try await saveAccess(access, for: der, on: run) }
    return (client, der)
}

/// Save `access` for one paired device, as the operator does in Paired Devices.
func saveAccess(_ access: HostAccess, for der: Data, on run: HostRun) async throws {
    let activity = await run.activity()
    let devices = try XCTUnwrap(activity).devices
    var permissions = devices.permissions
    permissions[der] = access
    _ = try run.updateAccess(permissions, devices)
}

/// Poll an asynchronous condition without blocking the caller's executor.
func until(_ timeout: Duration = .seconds(5), _ message: String = "Condition not met",
           file: StaticString = #filePath, line: UInt = #line,
           _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            XCTFail(message, file: file, line: line)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}
