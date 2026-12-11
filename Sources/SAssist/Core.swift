// The help channel's core (core/src/help.rs) through its C interface (core/src/ffi.rs,
// core/include/sassist.h): the same code as the browser's and the Flutter package's.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation
import SAssistCore

/// One end of a help pair without I/O: frames in, actions out (help.rs).
public protocol HelpCore: AnyObject {
    /// One frame of the relay's socket; answers the packed actions.
    func relayIn(_ frame: Data) -> Data

    /// The sealed frame of one message, or nil when the channel is not secure.
    func send(_ message: Data) -> Data?

    func end()

    func dispose()
}

/// The values of a pair are not a pair, or the server pin is not one.
public struct HelpCoreError: Error, Equatable {
    public let reason: String
}

/// Makes the core of one pair end; throws `HelpCoreError` when the values are not a pair.
public typealias HelpCoreFactory = (_ serverKey: String, _ uuid: String, _ secret: String, _ serverPqPin: String?) throws -> HelpCore

/// One action of the core: 3 a frame for the relay, 20 secure, 21 a message, 22 closed.
public struct HelpAction: Equatable {
    public static let send: UInt8 = 3
    public static let secure: UInt8 = 20
    public static let message: UInt8 = 21
    public static let closed: UInt8 = 22

    public let kind: UInt8
    public let payload: Data

    public init(kind: UInt8, payload: Data) {
        self.kind = kind
        self.payload = payload
    }

    /// `[kind: u8][length: u32 LE][payload]`, one after another (help.rs `pack`).
    public static func unpack(_ packed: Data) -> [HelpAction] {
        let bytes = [UInt8](packed)
        var out: [HelpAction] = []
        var at = 0
        while at + 5 <= bytes.count {
            let kind = bytes[at]
            let len = Int(bytes[at + 1]) | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]) << 16 | Int(bytes[at + 4]) << 24
            at += 5
            if at + len > bytes.count { break }
            out.append(HelpAction(kind: kind, payload: Data(bytes[at..<at + len])))
            at += len
        }
        return out
    }

    /// The packing of `unpack`, for tests and fakes.
    public static func pack(_ actions: [HelpAction]) -> Data {
        var out = Data()
        for a in actions {
            out.append(a.kind)
            var len = UInt32(a.payload.count).littleEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(a.payload)
        }
        return out
    }
}

/// The core in the app's SAssistCore framework.
public final class NativeHelpCore: HelpCore {
    private var ch: OpaquePointer?

    private init(_ ch: OpaquePointer) {
        self.ch = ch
    }

    deinit {
        dispose()
    }

    /// The visitor's end of a pair; throws `HelpCoreError` when the values are not a pair.
    public static func create(serverKey: String, uuid: String, secret: String, serverPqPin: String?) throws -> HelpCore {
        try create("visitor", serverKey, uuid, secret, serverPqPin)
    }

    /// The staff member's end of a pair: it starts the exchange.
    public static func createStaff(serverKey: String, uuid: String, secret: String, serverPqPin: String?) throws -> HelpCore {
        try create("staff", serverKey, uuid, secret, serverPqPin)
    }

    private static func create(_ role: String, _ serverKey: String, _ uuid: String, _ secret: String, _ serverPqPin: String?) throws -> HelpCore {
        guard let made = sassist_new(serverKey, uuid, secret, role) else {
            throw HelpCoreError(reason: "not a help pair")
        }
        if let pin = serverPqPin, !pin.isEmpty, sassist_pin(made, pin) != 0 {
            sassist_free(made)
            throw HelpCoreError(reason: "not a server pin")
        }
        return NativeHelpCore(made)
    }

    private func io(_ data: Data, _ fn: (OpaquePointer?, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?) -> UnsafeMutablePointer<UInt8>?) -> Data? {
        guard let ch else { return nil }
        var outLen = 0
        let out: UnsafeMutablePointer<UInt8>? = data.withUnsafeBytes { raw in
            fn(ch, raw.bindMemory(to: UInt8.self).baseAddress, data.count, &outLen)
        }
        guard let out else { return nil }
        let copy = Data(bytes: out, count: outLen)
        sassist_buf_free(out, outLen)
        return copy
    }

    public func relayIn(_ frame: Data) -> Data {
        io(frame) { sassist_relay_in($0, $1, $2, $3) } ?? Data()
    }

    public func send(_ message: Data) -> Data? {
        io(message) { sassist_send($0, $1, $2, $3) }
    }

    public func end() {
        if let ch { sassist_end(ch) }
    }

    public func dispose() {
        if let ch {
            sassist_free(ch)
            self.ch = nil
        }
    }
}
