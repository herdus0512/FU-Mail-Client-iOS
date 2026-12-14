@_exported import FUShared

public extension CopyableAddresses {
    init(_ message: EmailMessage) {
        self.init(from: message.from, to: message.to, cc: message.cc)
    }
}
