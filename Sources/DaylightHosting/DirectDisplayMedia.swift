import Foundation

/// An explicit capability of direct media. A successful switch identifies
/// the first independently decodable picture of the new screen. Until
/// that point a failure leaves the current stream usable.
protocol DirectDisplayMedia: DirectHostMedia {
    func switchDisplay(to open: @escaping HostDesktop.Open,
                       completion: @escaping @Sendable (UInt32?) -> Void)
}
