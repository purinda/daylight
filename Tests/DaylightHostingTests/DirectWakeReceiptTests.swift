import Foundation
import XCTest
import os
@testable import DaylightHosting

final class DirectWakeReceiptTests: XCTestCase {
    func testAReceiptIsWithdrawnByWhicheverOfItsArrivalAndItsFailureComesSecond() {
        let id = UUID()
        let early = DirectConnector.WakeReceipt()
        XCTAssertFalse(early.arrive(id), "A receipt for an attempt still running was withdrawn")
        XCTAssertEqual(early.abandon(), id, "A receipt that arrived before its attempt failed was kept")
        XCTAssertNil(early.abandon(), "A receipt was withdrawn twice")
        XCTAssertFalse(early.arrive(id), "A receipt was withdrawn twice")

        let late = DirectConnector.WakeReceipt()
        XCTAssertNil(late.abandon())
        XCTAssertTrue(late.arrive(id), "A receipt that arrived after its attempt failed was kept")
        XCTAssertFalse(late.arrive(id), "A receipt was withdrawn twice")
        XCTAssertNil(late.abandon(), "A receipt was withdrawn twice")

        // An attempt that opens its link never abandons its receipt.
        XCTAssertFalse(DirectConnector.WakeReceipt().arrive(id))
    }

    func testAReceiptRacingItsAttemptsFailureIsWithdrawnExactlyOnce() {
        for round in 0..<500 {
            let receipt = DirectConnector.WakeReceipt()
            let id = UUID()
            let ready = OSAllocatedUnfairLock(initialState: 0)
            let withdrawals = OSAllocatedUnfairLock(initialState: 0)
            let finished = DispatchGroup()
            // Each side has its own thread and starts once both are running.
            for side in 0..<2 {
                finished.enter()
                Thread {
                    ready.withLock { $0 += 1 }
                    while ready.withLock({ $0 }) < 2 {}
                    let withdraw = side == 0 ? receipt.arrive(id) : receipt.abandon() == id
                    if withdraw { withdrawals.withLock { $0 += 1 } }
                    finished.leave()
                }.start()
            }
            finished.wait()
            let count = withdrawals.withLock { $0 }
            guard count == 1 else {
                return XCTFail("Round \(round) withdrew the receipt \(count) times")
            }
        }
    }
}
