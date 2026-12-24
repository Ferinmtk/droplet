import Foundation

/// What arrives on the data channel, in order.
public enum ChannelEvent: Sendable {
    case text(String)
    case binary(Data)
    case closed
}

/// The one data channel to a device (id 0, "droplet", ordered and reliable). WebRTC lives
/// behind this, in the app, so the protocol can be tested with a fake.
public protocol DataChannel: AnyObject, Sendable {
    /// Every frame that arrives, in order; ends with `.closed`.
    var events: AsyncStream<ChannelEvent> { get }
    /// Bytes queued to send.
    var bufferedAmount: UInt64 { get }
    var isOpen: Bool { get }
    @discardableResult func send(text: String) -> Bool
    @discardableResult func send(binary: Data) -> Bool
    func close()
}

/// An open channel, and what the connection learned.
public struct OpenedChannel: Sendable {
    public let channel: DataChannel
    /// SHA-256 of this side's DTLS certificate, 64 lowercase hex (from our own offer)
    public let localFp: String
    /// the address that answered
    public let address: String
    public init(channel: DataChannel, localFp: String, address: String) {
        self.channel = channel
        self.localFp = localFp
        self.address = address
    }
}

/// Opens a channel to one address (WebRTC Direct, docs/iphone.md §1).
public protocol Connector: Sendable {
    func connect(address: String, port: Int, fp: String, timeout: TimeInterval) async throws -> OpenedChannel
}

public struct ConnectError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension Connector {
    /// Each address in turn, the first that answers (rtc.js connectAny).
    public func connectAny(addresses: [String], port: Int, fp: String, timeout: TimeInterval = 8) async throws -> OpenedChannel {
        var last: Error = ConnectError("no address to try")
        for a in addresses {
            if Task.isCancelled { throw CancellationError() }
            do { return try await connect(address: a, port: port, fp: fp, timeout: timeout) } catch { last = error }
        }
        throw last
    }
}
