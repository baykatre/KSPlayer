//
//  HDRMetadata.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//

import CoreVideo
import Foundation
import Libavcodec
import Libavutil

/// Kinds of HDR metadata. The names are those of KSPlayer's current binary releases.
public enum HDRType: Sendable {
    case hdr10, hdr10Plus, dolby, vivid
}

extension CVPixelBuffer {
    /// The per-frame metadata VideoToolbox found in the stream and attached for the display.
    var dynamicHDR: Set<HDRType> {
        var types = Set<HDRType>()
        if CVBufferCopyAttachment(self, "DolbyVisionRPUData" as CFString, nil) != nil {
            types.insert(.dolby)
        }
        if CVBufferCopyAttachment(self, "HDR10PlusData" as CFString, nil) != nil {
            types.insert(.hdr10Plus)
        }
        return types
    }
}

/// Static HDR metadata in the byte layouts Apple uses for the format description extensions
/// and pixel buffer attachments (the HEVC SEI payloads, big endian).
struct StaticHDRMetadata: Equatable {
    /// MasteringDisplayColorVolume: G, B, R, white point (x, y in 0.00002), max/min luminance in 0.0001 cd/m².
    var masteringDisplay: Data?
    /// ContentLightLevelInfo: MaxCLL, MaxFALL in cd/m².
    var contentLight: Data?

    static func masteringDisplay(red: (Double, Double), green: (Double, Double), blue: (Double, Double), white: (Double, Double), maxLuminance: Double, minLuminance: Double) -> Data {
        var data = Data()
        for value in [green.0, green.1, blue.0, blue.1, red.0, red.1, white.0, white.1] {
            data.appendBigEndian(UInt16(clamping: Int((value * 50000).rounded())))
        }
        data.appendBigEndian(UInt32(clamping: Int((maxLuminance * 10000).rounded())))
        data.appendBigEndian(UInt32(clamping: Int((minLuminance * 10000).rounded())))
        return data
    }

    static func contentLight(maxCLL: UInt32, maxFALL: UInt32) -> Data {
        var data = Data()
        data.appendBigEndian(UInt16(clamping: maxCLL))
        data.appendBigEndian(UInt16(clamping: maxFALL))
        return data
    }

    init() {}

    /// Metadata the container carries (Matroska MasteringMetadata, MP4 mdcv/clli boxes).
    init(codecpar: AVCodecParameters) {
        guard let sideDatas = codecpar.coded_side_data else {
            return
        }
        func value(_ rational: AVRational) -> Double {
            rational.den == 0 ? 0 : Double(rational.num) / Double(rational.den)
        }
        for i in 0 ..< Int(codecpar.nb_coded_side_data) {
            guard let raw = UnsafeRawPointer(sideDatas[i].data) else {
                continue
            }
            if sideDatas[i].type == AV_PKT_DATA_MASTERING_DISPLAY_METADATA {
                let display = raw.assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
                guard display.has_primaries != 0, display.has_luminance != 0 else {
                    continue
                }
                let primaries = display.display_primaries
                masteringDisplay = Self.masteringDisplay(
                    red: (value(primaries.0.0), value(primaries.0.1)),
                    green: (value(primaries.1.0), value(primaries.1.1)),
                    blue: (value(primaries.2.0), value(primaries.2.1)),
                    white: (value(display.white_point.0), value(display.white_point.1)),
                    maxLuminance: value(display.max_luminance),
                    minLuminance: value(display.min_luminance)
                )
            } else if sideDatas[i].type == AV_PKT_DATA_CONTENT_LIGHT_LEVEL {
                let light = raw.assumingMemoryBound(to: AVContentLightMetadata.self).pointee
                contentLight = Self.contentLight(maxCLL: light.MaxCLL, maxFALL: light.MaxFALL)
            }
        }
    }

    /// Metadata found in the bitstream replaces what was known before.
    mutating func merge(_ other: StaticHDRMetadata) {
        masteringDisplay = other.masteringDisplay ?? masteringDisplay
        contentLight = other.contentLight ?? contentLight
    }

    /// The same values for KSPlayer's Metal renderer. Its structs are handed to Core Animation
    /// as raw bytes, so the fields are filled to keep the SEI byte layout (green, blue, red).
    var edrMetaData: EDRMetaData? {
        var metaData = EDRMetaData()
        if let masteringDisplay {
            metaData.displayData = masteringDisplay.withUnsafeBytes { bytes in
                func short(_ index: Int) -> UInt16 { bytes.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self) }
                return MasteringDisplayMetadata(
                    display_primaries_r_x: short(0), display_primaries_r_y: short(1),
                    display_primaries_g_x: short(2), display_primaries_g_y: short(3),
                    display_primaries_b_x: short(4), display_primaries_b_y: short(5),
                    white_point_x: short(6), white_point_y: short(7),
                    minLuminance: bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self),
                    maxLuminance: bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
                )
            }
        }
        if let contentLight {
            metaData.contentData = contentLight.withUnsafeBytes { bytes in
                ContentLightMetadata(MaxCLL: bytes.loadUnaligned(as: UInt16.self), MaxFALL: bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            }
        }
        return metaData.displayData == nil && metaData.contentData == nil ? nil : metaData
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
