//
//  BitReader.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//

import Foundation

/// MSB-first bit reader. Reading past the end returns 0 and sets `overrun`.
struct BitReader {
    private let data: UnsafeBufferPointer<UInt8>
    private var position = 0
    private(set) var overrun = false

    init(_ data: UnsafeBufferPointer<UInt8>) {
        self.data = data
    }

    mutating func read(_ count: Int) -> UInt32 {
        var value = UInt32(0)
        for _ in 0 ..< count {
            let byte = position >> 3
            guard byte < data.count else {
                overrun = true
                return 0
            }
            value = value << 1 | UInt32(data[byte] >> (7 - UInt8(position & 7)) & 1)
            position += 1
        }
        return value
    }

    mutating func flag() -> Bool {
        read(1) == 1
    }

    /// Exp-Golomb code: ue(v) in H.26x, uvlc() in AV1.
    mutating func readExpGolomb() -> UInt32 {
        var leadingZeros = 0
        while !overrun, !flag() {
            leadingZeros += 1
        }
        return leadingZeros < 32 ? read(leadingZeros) &+ (1 << UInt32(leadingZeros)) &- 1 : .max
    }
}
