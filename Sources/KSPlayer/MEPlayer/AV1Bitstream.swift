//
//  AV1Bitstream.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//
//  The small part of the AV1 bitstream syntax that has to be understood to feed VideoToolbox:
//  walking the OBUs of a temporal unit, the sequence header, and the HDR metadata OBUs.
//  Section numbers refer to the "AV1 Bitstream & Decoding Process Specification".
//

import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavutil

/// Sequence header OBU (section 5.5).
struct AV1SequenceHeader {
    /// The OBU payload. Two sequence headers describe the same sequence when this is equal.
    let payload: [UInt8]
    private(set) var profile: UInt8 = 0
    private(set) var level: UInt8 = 0
    private(set) var tier: UInt8 = 0
    private(set) var maxWidth: Int32 = 0
    private(set) var maxHeight: Int32 = 0
    private(set) var highBitDepth = false
    private(set) var twelveBit = false
    private(set) var monochrome = false
    private(set) var subsamplingX = true
    private(set) var subsamplingY = true
    private(set) var chromaSamplePosition: UInt8 = 0
    private(set) var isFullRange = false
    private(set) var colorPrimaries = AVCOL_PRI_UNSPECIFIED
    private(set) var transferCharacteristic = AVCOL_TRC_UNSPECIFIED
    private(set) var colorSpace = AVCOL_SPC_UNSPECIFIED
    private(set) var hasFilmGrain = false
    /// More than one spatial layer: a temporal unit then carries several sizes of one picture.
    private(set) var hasSpatialLayers = false

    init?(payload data: UnsafeBufferPointer<UInt8>) {
        payload = Array(data)
        var bits = BitReader(data)
        profile = UInt8(bits.read(3))
        _ = bits.flag() // still_picture
        let reducedStillPicture = bits.flag()
        if reducedStillPicture {
            level = UInt8(bits.read(5))
        } else {
            parseOperatingPoints(&bits)
        }
        let widthBits = Int(bits.read(4)) + 1
        let heightBits = Int(bits.read(4)) + 1
        maxWidth = Int32(bits.read(widthBits)) + 1
        maxHeight = Int32(bits.read(heightBits)) + 1
        if !reducedStillPicture, bits.flag() { // frame_id_numbers_present_flag
            _ = bits.read(7)
        }
        _ = bits.read(3) // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter
        if !reducedStillPicture {
            parseInterTools(&bits)
        }
        _ = bits.read(3) // enable_superres, enable_cdef, enable_restoration
        parseColorConfig(&bits)
        hasFilmGrain = bits.flag()
        if bits.overrun || profile > 2 {
            return nil
        }
    }

    private mutating func parseOperatingPoints(_ bits: inout BitReader) {
        var decoderModelDelayBits = 0
        if bits.flag() { // timing_info_present_flag
            _ = bits.read(32)
            _ = bits.read(32)
            if bits.flag() { // equal_picture_interval
                _ = bits.readExpGolomb()
            }
            if bits.flag() { // decoder_model_info_present_flag
                decoderModelDelayBits = Int(bits.read(5)) + 1
                _ = bits.read(32)
                _ = bits.read(10)
            }
        }
        let displayDelayPresent = bits.flag()
        let count = Int(bits.read(5)) + 1
        for i in 0 ..< count {
            let idc = bits.read(12)
            let level = UInt8(bits.read(5))
            let tier = level > 7 ? UInt8(bits.read(1)) : 0
            if i == 0 {
                self.level = level
                self.tier = tier
                hasSpatialLayers = (idc >> 8).nonzeroBitCount > 1
            }
            if decoderModelDelayBits > 0, bits.flag() {
                _ = bits.read(decoderModelDelayBits)
                _ = bits.read(decoderModelDelayBits)
                _ = bits.flag()
            }
            if displayDelayPresent, bits.flag() {
                _ = bits.read(4)
            }
        }
    }

    private func parseInterTools(_ bits: inout BitReader) {
        _ = bits.read(4) // interintra, masked compound, warped motion, dual filter
        let orderHint = bits.flag()
        if orderHint {
            _ = bits.read(2) // jnt_comp, ref_frame_mvs
        }
        let screenContentTools = bits.flag() ? 2 : bits.read(1)
        if screenContentTools > 0, !bits.flag() { // seq_choose_integer_mv
            _ = bits.flag()
        }
        if orderHint {
            _ = bits.read(3)
        }
    }

    /// color_config(), section 5.5.2
    private mutating func parseColorConfig(_ bits: inout BitReader) {
        highBitDepth = bits.flag()
        if profile == 2, highBitDepth {
            twelveBit = bits.flag()
        }
        monochrome = profile == 1 ? false : bits.flag()
        if bits.flag() { // color_description_present_flag
            colorPrimaries = AVColorPrimaries(rawValue: bits.read(8))
            transferCharacteristic = AVColorTransferCharacteristic(rawValue: bits.read(8))
            colorSpace = AVColorSpace(rawValue: bits.read(8))
        }
        if monochrome {
            isFullRange = bits.flag()
            return
        }
        if colorPrimaries == AVCOL_PRI_BT709, transferCharacteristic == AVCOL_TRC_IEC61966_2_1, colorSpace == AVCOL_SPC_RGB {
            isFullRange = true
            subsamplingX = false
            subsamplingY = false
        } else {
            isFullRange = bits.flag()
            switch profile {
            case 0:
                break
            case 1:
                subsamplingX = false
                subsamplingY = false
            default:
                if twelveBit {
                    subsamplingX = bits.flag()
                    subsamplingY = subsamplingX ? bits.flag() : false
                } else {
                    subsamplingY = false
                }
            }
            if subsamplingX, subsamplingY {
                chromaSamplePosition = UInt8(bits.read(2))
            }
        }
        _ = bits.flag() // separate_uv_delta_q
    }

    /// AV1CodecConfigurationRecord ("av1C" box) for this sequence, as defined by
    /// "AV1 Codec ISO Media File Format Binding", with the sequence header as its only OBU.
    var configurationRecord: Data {
        var data = Data([
            0x81,
            profile << 5 | level,
            tier << 7 | (highBitDepth ? 0x40 : 0) | (twelveBit ? 0x20 : 0) | (monochrome ? 0x10 : 0)
                | (subsamplingX ? 8 : 0) | (subsamplingY ? 4 : 0) | chromaSamplePosition,
            0,
            0x0A, // OBU header: sequence header with a size field
        ])
        var size = payload.count
        repeat {
            data.append(UInt8(size & 0x7F) | (size > 0x7F ? 0x80 : 0))
            size >>= 7
        } while size > 0
        data.append(contentsOf: payload)
        return data
    }

    /// Finds the sequence header in codec extradata, which is an av1C record (MP4, Matroska)
    /// or bare OBUs (what FFmpeg extracts from raw OBU and similar streams).
    init?(extradata: UnsafePointer<UInt8>?, size: Int) {
        guard let extradata, size > 0 else {
            return nil
        }
        // marker bit + version 1. As an OBU header this byte would have its forbidden bit set.
        let isRecord = extradata[0] == 0x81 && size >= 4
        let offset = isRecord ? 4 : 0
        let unit = AV1TemporalUnit(data: UnsafeBufferPointer(start: extradata + offset, count: size - offset))
        guard let header = unit.sequenceHeader else {
            return nil
        }
        self = header
    }
}

/// One packet's worth of OBUs (section 7.5).
struct AV1TemporalUnit {
    private(set) var sequenceHeader: AV1SequenceHeader?
    private(set) var hdrMetadata = StaticHDRMetadata()
    /// The first frame is a key frame that is shown: decoding can start here.
    private(set) var startsWithKeyFrame = false
    init(data: UnsafeBufferPointer<UInt8>) {
        var offset = 0
        var sawFrameHeader = false
        while offset < data.count {
            let header = data[offset]
            let type = header >> 3 & 0x0F
            offset += header & 4 != 0 ? 2 : 1 // extension byte
            var size = data.count - offset
            if header & 2 != 0 { // obu_has_size_field
                guard let (value, length) = Self.leb128(data, at: offset) else {
                    return
                }
                offset += length
                size = value
            }
            guard header & 0x80 == 0, size >= 0, offset + size <= data.count else {
                return
            }
            let payload = UnsafeBufferPointer(rebasing: data[offset ..< offset + size])
            offset += size
            switch type {
            case 1:
                sequenceHeader = AV1SequenceHeader(payload: payload) ?? sequenceHeader
            case 3, 6: // frame header, frame
                if !sawFrameHeader, let first = payload.first {
                    sawFrameHeader = true
                    // show_existing_frame = 0, frame_type = KEY_FRAME, show_frame = 1
                    startsWithKeyFrame = first >> 4 == 0b0001
                }
            case 5:
                parseMetadata(payload)
            default:
                break
            }
        }
    }

    /// Length of a leading temporal delimiter OBU, which has no payload.
    static func temporalDelimiterSize(_ data: UnsafeBufferPointer<UInt8>) -> Int {
        guard let header = data.first, header >> 3 & 0x0F == 2 else {
            return 0
        }
        return min(data.count, 1 + (header & 4 != 0 ? 1 : 0) + (header & 2 != 0 ? 1 : 0))
    }

    /// metadata_obu(), section 5.8
    private mutating func parseMetadata(_ payload: UnsafeBufferPointer<UInt8>) {
        guard let (type, length) = Self.leb128(payload, at: 0) else {
            return
        }
        var bits = BitReader(UnsafeBufferPointer(rebasing: payload[length...]))
        if type == 1 { // METADATA_TYPE_HDR_CLL
            let maxCLL = bits.read(16)
            let maxFALL = bits.read(16)
            if !bits.overrun {
                hdrMetadata.contentLight = StaticHDRMetadata.contentLight(maxCLL: maxCLL, maxFALL: maxFALL)
            }
        } else if type == 2 { // METADATA_TYPE_HDR_MDCV: 0.16, 24.8 and 18.14 fixed point
            let chroma = (0 ..< 8).map { _ in Double(bits.read(16)) / 65536 }
            let maxLuminance = Double(bits.read(32)) / 256
            let minLuminance = Double(bits.read(32)) / 16384
            if !bits.overrun {
                hdrMetadata.masteringDisplay = StaticHDRMetadata.masteringDisplay(
                    red: (chroma[0], chroma[1]), green: (chroma[2], chroma[3]), blue: (chroma[4], chroma[5]),
                    white: (chroma[6], chroma[7]), maxLuminance: maxLuminance, minLuminance: minLuminance
                )
            }
        }
    }

    /// leb128(), section 4.10.5
    private static func leb128(_ data: UnsafeBufferPointer<UInt8>, at offset: Int) -> (value: Int, length: Int)? {
        var value = 0
        for i in 0 ..< 8 {
            guard offset + i < data.count else {
                return nil
            }
            let byte = data[offset + i]
            value |= Int(byte & 0x7F) << (7 * i)
            if byte & 0x80 == 0 {
                return (value, i + 1)
            }
        }
        return nil
    }
}
