// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Compression
import Foundation

// zlib streams (a two-byte header, deflate data, the Adler-32) through Apple's Compression framework.
extension GitMirror {
    /// The most bytes one object can hold: what `inflate` will read back.
    static let largestObject = 1 << 30

    static func deflate(_ data: Data) throws -> Data {
        let capacity = data.count + data.count / 8 + 1024
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }
        let n = data.withUnsafeBytes { src -> Int in
            guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, capacity, base, data.count, nil, COMPRESSION_ZLIB)
        }
        if data.isEmpty { return Data([0x03, 0x00]) }        // an empty deflate stream
        guard n > 0 else { throw POSIXError(.EIO) }
        return Data(bytes: dst, count: n)
    }

    /// Nil if the stream is damaged or holds more than `largestObject`.
    static func inflate(_ data: Data) -> Data? {
        var capacity = min(max(1024, data.count * 8), largestObject)
        while true {
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { dst.deallocate() }
            let n = data.withUnsafeBytes { src -> Int in
                guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, capacity, base, data.count, nil, COMPRESSION_ZLIB)
            }
            if n > 0 && n < capacity { return Data(bytes: dst, count: n) }
            guard capacity < largestObject else { return nil }
            capacity = min(capacity * 4, largestObject)
        }
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        data.withUnsafeBytes { raw in
            var i = 0
            let bytes = raw.bindMemory(to: UInt8.self)
            while i < bytes.count {
                let end = min(i + 5552, bytes.count)           // the most bytes that cannot overflow before reducing
                while i < end { a &+= UInt32(bytes[i]); b &+= a; i += 1 }
                a %= 65521; b %= 65521
            }
        }
        return (b << 16) | a
    }
}
