import Foundation

extension DirectVideoReceiver {
    /// Read from one serial consumer. Cancelling a pending read closes the
    /// session so the Network.framework receive callback cannot outlive it.
    func nextPicture(over transport: DirectTransport) async throws -> Picture {
        try Task.checkCancellation()
        if let picture = takeReady() { return picture }
        return try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                let packet: Data = try await withCheckedThrowingContinuation { continuation in
                    transport.receiveDatagram { data, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let data { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: DirectError.unavailable) }
                    }
                }
                try Task.checkCancellation()
                if let picture = try receive(packet) { return picture }
            }
        } onCancel: {
            transport.stop()
        }
    }
}
