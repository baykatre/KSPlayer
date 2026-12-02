//
//  HEVCBitstream.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//
//  The small part of the HEVC syntax that has to be understood to feed VideoToolbox with
//  length-prefixed access units (MP4, Matroska): NAL units, parameter sets, the hvcC record and the
//  HDR messages. Section numbers refer to ITU-T H.265.
//

import Foundation

struct HEVCNALUnit {
    static let vps = UInt8(32), sps = UInt8(33), pps = UInt8(34)
    static let prefixSEI = UInt8(39)
    /// Unspecified types that Dolby Vision uses for its metadata and its enhancement layer.
    static let dolbyVisionRPU = UInt8(62), dolbyVisionEL = UInt8(63)

    /// With the two byte header, without the length.
    let data: UnsafeBufferPointer<UInt8>
    var type: UInt8 { data[0] >> 1 & 0x3F }
    var layer: UInt8 { (data[0] & 1) << 5 | data[1] >> 3 }
    var isSlice: Bool { type < 32 }

    init?(_ data: UnsafeBufferPointer<UInt8>) {
        guard data.count > 2 else {
            return nil
        }
        self.data = data
    }

    /// The payload without emulation prevention bytes.
    var rbsp: [UInt8] {
        var result = [UInt8]()
        result.reserveCapacity(data.count)
        var zeros = 0
        for byte in data.dropFirst(2) {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            zeros = byte == 0 ? zeros + 1 : 0
            result.append(byte)
        }
        return result
    }

    /// The NAL units of an access unit, each with a length of `lengthSize` bytes in front.
    static func units(in data: UnsafeBufferPointer<UInt8>, lengthSize: Int) -> [HEVCNALUnit] {
        var units = [HEVCNALUnit]()
        var offset = 0
        while offset + lengthSize <= data.count {
            let size = data[offset ..< offset + lengthSize].reduce(0) { $0 << 8 | Int($1) }
            offset += lengthSize
            guard offset + size <= data.count else {
                break
            }
            if let unit = HEVCNALUnit(UnsafeBufferPointer(rebasing: data[offset ..< offset + size])) {
                units.append(unit)
            }
            offset += size
        }
        return units
    }
}

/// The beginning of a sequence parameter set (section 7.3.2.2).
struct HEVCSequenceParameterSet {
    /// The twelve bytes from profile_space to level_idc, which hvcC repeats.
    let profileTierLevel: [UInt8]
    let temporalLayers: UInt8
    let temporalIdNested: Bool
    let identifier: UInt32
    let chromaFormat: UInt32
    /// Size of the picture without what is cut off.
    let width: Int32
    let height: Int32
    let bitDepth: Int
    let chromaBitDepth: Int
    /// Pictures that can precede another one in decoding order and follow it in output order.
    let reorderDepth: Int

    init?(rbsp: [UInt8]) {
        guard rbsp.count > 13 else {
            return nil
        }
        profileTierLevel = Array(rbsp[1 ..< 13])
        var result: (UInt8, Bool, UInt32, UInt32, UInt32, UInt32, Int, Int, Int)?
        rbsp.withUnsafeBufferPointer { buffer in
            var bits = BitReader(buffer)
            _ = bits.read(4)
            let subLayers = Int(bits.read(3))
            let nested = bits.flag()
            _ = bits.read(32) // profile_tier_level(): 88 + 8 bits for the whole sequence
            _ = bits.read(32)
            _ = bits.read(32)
            let present = (0 ..< subLayers).map { _ in (profile: bits.flag(), level: bits.flag()) }
            if subLayers > 0 {
                _ = bits.read((8 - subLayers) * 2)
            }
            for layer in present {
                if layer.profile {
                    _ = bits.read(44)
                    _ = bits.read(44)
                }
                if layer.level {
                    _ = bits.read(8)
                }
            }
            let identifier = bits.readExpGolomb()
            let chromaFormat = bits.readExpGolomb()
            if chromaFormat == 3 {
                _ = bits.flag()
            }
            let width = bits.readExpGolomb(), height = bits.readExpGolomb()
            var crop = [UInt32](repeating: 0, count: 4)
            if bits.flag() { // conformance window: left, right, top, bottom in chroma samples
                crop = crop.map { _ in min(bits.readExpGolomb(), 8192) }
            }
            let cropX = (crop[0] + crop[1]) * (chromaFormat == 1 || chromaFormat == 2 ? 2 : 1)
            let cropY = (crop[2] + crop[3]) * (chromaFormat == 1 ? 2 : 1)
            let bitDepth = Int(min(bits.readExpGolomb(), 8)) + 8
            let chromaBitDepth = Int(min(bits.readExpGolomb(), 8)) + 8
            _ = bits.readExpGolomb() // log2_max_pic_order_cnt_lsb_minus4
            // With sub-layer information for all, the last entry is the one for the whole stream.
            var reorderDepth = 0
            for _ in 0 ..< (bits.flag() ? subLayers + 1 : 1) {
                _ = bits.readExpGolomb()
                reorderDepth = Int(min(bits.readExpGolomb(), 16))
                _ = bits.readExpGolomb()
            }
            if !bits.overrun, identifier < 16, (1 ... 16384).contains(width), (1 ... 16384).contains(height), cropX < width, cropY < height {
                result = (UInt8(subLayers + 1), nested, identifier, chromaFormat, width - cropX, height - cropY, bitDepth, chromaBitDepth, reorderDepth)
            }
        }
        guard let result else {
            return nil
        }
        (temporalLayers, temporalIdNested, identifier, chromaFormat) = (result.0, result.1, result.2, result.3)
        (width, height) = (Int32(result.4), Int32(result.5))
        (bitDepth, chromaBitDepth, reorderDepth) = (result.6, result.7, result.8)
    }
}

/// The parameter sets in force, from the hvcC record and from the stream.
struct HEVCParameterSets {
    private(set) var lengthSize = 4
    private(set) var sequence: HEVCSequenceParameterSet?
    /// HDR messages in the hvcC record.
    private(set) var hdrMetadata = StaticHDRMetadata()
    /// Raw NAL units by type and identifier.
    private var sets = [UInt8: [UInt32: [UInt8]]]()

    /// nil unless `record` is an hvcC record (an Annex B stream has start codes there instead).
    init?(record: UnsafeBufferPointer<UInt8>) {
        guard record.count >= 23, record[0] == 1 else {
            return nil
        }
        lengthSize = Int(record[21] & 3) + 1
        var offset = 23
        for _ in 0 ..< record[22] {
            guard offset + 3 <= record.count else {
                return
            }
            let count = Int(record[offset + 1]) << 8 | Int(record[offset + 2])
            offset += 3
            for _ in 0 ..< count {
                guard offset + 2 <= record.count else {
                    return
                }
                let size = Int(record[offset]) << 8 | Int(record[offset + 1])
                offset += 2
                guard offset + size <= record.count else {
                    return
                }
                if let unit = HEVCNALUnit(UnsafeBufferPointer(rebasing: record[offset ..< offset + size])) {
                    _ = update(with: unit)
                    if unit.type == HEVCNALUnit.prefixSEI {
                        hdrMetadata.merge(HEVCSupplementalInformation(unit).hdrMetadata)
                    }
                }
                offset += size
            }
        }
    }

    enum Change {
        case none, picture, sequence
    }

    /// Takes over a parameter set.
    mutating func update(with unit: HEVCNALUnit) -> Change {
        guard unit.layer == 0, (HEVCNALUnit.vps ... HEVCNALUnit.pps).contains(unit.type) else {
            return .none
        }
        let identifier: UInt32
        var newSequence: HEVCSequenceParameterSet?
        switch unit.type {
        case HEVCNALUnit.vps:
            identifier = UInt32(unit.data[2] >> 4)
        case HEVCNALUnit.sps:
            if sets[unit.type]?.values.contains(where: { $0.elementsEqual(unit.data) }) == true {
                return .none
            }
            newSequence = HEVCSequenceParameterSet(rbsp: unit.rbsp)
            guard let newSequence else {
                return .none
            }
            identifier = newSequence.identifier
        default:
            identifier = unit.data.dropFirst(2).prefix(4).withContiguousStorageIfAvailable {
                var bits = BitReader($0)
                return bits.readExpGolomb()
            } ?? 0
        }
        if let old = sets[unit.type]?[identifier], old.elementsEqual(unit.data) {
            return .none
        }
        sets[unit.type, default: [:]][identifier] = Array(unit.data)
        if let newSequence {
            sequence = newSequence
        }
        return unit.type == HEVCNALUnit.pps ? .picture : .sequence
    }

    /// HEVCDecoderConfigurationRecord ("hvcC", ISO/IEC 14496-15) with 4 byte NAL lengths.
    var configurationRecord: Data? {
        guard let sequence, sets.count == 3 else {
            return nil
        }
        var data = Data([1])
        data.append(contentsOf: sequence.profileTierLevel)
        data.append(contentsOf: [
            0xF0, 0, 0xFC, // min_spatial_segmentation_idc and parallelismType unknown
            0xFC | UInt8(sequence.chromaFormat & 3), 0xF8 | UInt8(sequence.bitDepth - 8), 0xF8 | UInt8(sequence.chromaBitDepth - 8),
            0, 0, // average frame rate unknown
            (sequence.temporalLayers & 7) << 3 | (sequence.temporalIdNested ? 4 : 0) | 3,
            3,
        ])
        for type in [HEVCNALUnit.vps, HEVCNALUnit.sps, HEVCNALUnit.pps] {
            let units = (sets[type] ?? [:]).sorted { $0.key < $1.key }.map(\.value)
            data.append(contentsOf: [0x80 | type, UInt8(units.count >> 8), UInt8(units.count & 0xFF)])
            for unit in units {
                data.append(contentsOf: [UInt8(unit.count >> 8 & 0xFF), UInt8(unit.count & 0xFF)])
                data.append(contentsOf: unit)
            }
        }
        return data
    }
}

/// The HDR messages of an SEI NAL unit (annex D).
struct HEVCSupplementalInformation {
    private(set) var hdrMetadata = StaticHDRMetadata()
    private(set) var hasHDR10Plus = false

    init(_ unit: HEVCNALUnit) {
        let bytes = unit.rbsp
        var offset = 0
        func variableLength() -> Int? {
            var value = 0
            while offset < bytes.count {
                let byte = bytes[offset]
                offset += 1
                value += Int(byte)
                if byte != 0xFF {
                    return value
                }
            }
            return nil
        }
        while offset + 2 < bytes.count {
            guard let type = variableLength(), let size = variableLength(), offset + size <= bytes.count else {
                return
            }
            let payload = bytes[offset ..< offset + size]
            offset += size
            switch type {
            case 137 where size == 24: // mastering_display_colour_volume
                hdrMetadata.masteringDisplay = Data(payload)
            case 144 where size == 4: // content_light_level_info
                hdrMetadata.contentLight = Data(payload)
            case 4: // ITU-T T.35: USA, Samsung, provider oriented code 1, application 4 = SMPTE ST 2094-40
                hasHDR10Plus = hasHDR10Plus || payload.starts(with: [0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04])
            default:
                break
            }
        }
    }
}
