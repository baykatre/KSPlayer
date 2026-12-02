//
//  HEVCVideoToolboxDecode.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//
//  HEVC with Dolby Vision or HDR10+. FFmpeg's hevc_videotoolbox hwaccel decodes such streams, but
//  its frames have lost the per-frame metadata. Here VideoToolbox gets the whole access units with
//  a sample description that says what is in them, and attaches the metadata to the frames, where
//  AVSampleBufferDisplayLayer finds it.
//
//  - Dolby Vision profiles 8.1 and 8.4: sample description 'dvh1' with hvcC and dvvC.
//  - Profile 7 (UHD Blu-ray): the metadata is made for base and enhancement layer together and
//    VideoToolbox decodes only the base layer, which is HDR10. Both kinds of Dolby NAL units are
//    left out and the stream is treated like one without Dolby Vision.
//  - HDR10+: plain 'hvc1', and the session is asked to pass the metadata on.
//
//  Everything else stays with FFmpeg's hwaccel, as does Annex B input (transport streams).
//

import CoreMedia
import Libavcodec
import VideoToolbox

final class HEVCVideoToolboxDecode: VideoToolboxSessionDecode {
    private var parameterSets: HEVCParameterSets
    private let dolbyVision: DOVIDecoderConfigurationRecord?
    private let dropsDolbyVision: Bool
    private var isAfterEndOfSequence = false

    /// `packet` is the first one that is to be decoded; HDR10+ shows only in the stream itself.
    static func canDecode(assetTrack: FFmpegAssetTrack, options: KSOptions, packet: Packet) -> Bool {
        guard #available(iOS 17.0, tvOS 17.0, macOS 14.0, *) else {
            return false
        }
        let codecpar = assetTrack.codecpar
        guard options.preservesDynamicHDR, !options.syncDecodeVideo, codecpar.codec_id == AV_CODEC_ID_HEVC,
              canDecode(assetTrack: assetTrack, options: options, codecType: kCMVideoCodecType_HEVC),
              let extradata = codecpar.extradata,
              let parameterSets = HEVCParameterSets(record: UnsafeBufferPointer(start: extradata, count: Int(codecpar.extradata_size)))
        else {
            return false
        }
        switch assetTrack.dovi?.dv_profile {
        case 8, 7:
            return rendersDolbyVision(assetTrack.dovi) || assetTrack.dovi?.dv_profile == 7
        case nil:
            guard let corePacket = packet.corePacket?.pointee, let data = corePacket.data, corePacket.size > 0 else {
                return false
            }
            return HEVCNALUnit.units(in: UnsafeBufferPointer(start: data, count: Int(corePacket.size)), lengthSize: parameterSets.lengthSize)
                .contains { $0.type == HEVCNALUnit.prefixSEI && HEVCSupplementalInformation($0).hasHDR10Plus }
        default:
            // Profile 5 has no base layer that can be shown without the metadata.
            return false
        }
    }

    /// Profile 8 with an HDR10 (8.1) or HLG (8.4) base layer, as Apple's devices play it.
    /// VideoToolbox fails on profile 8.2, whose SDR base layer is best shown as it is.
    private static func rendersDolbyVision(_ dovi: DOVIDecoderConfigurationRecord?) -> Bool {
        guard let dovi else {
            return false
        }
        return dovi.dv_profile == 8 && [1, 4].contains(dovi.dv_bl_signal_compatibility_id) && dovi.rpu_present_flag == 1
            && VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)
    }

    init?(assetTrack: FFmpegAssetTrack, options: KSOptions, isInterrupted: @escaping () -> Bool) {
        guard let extradata = assetTrack.codecpar.extradata,
              let parameterSets = HEVCParameterSets(record: UnsafeBufferPointer(start: extradata, count: Int(assetTrack.codecpar.extradata_size)))
        else {
            return nil
        }
        self.parameterSets = parameterSets
        dolbyVision = Self.rendersDolbyVision(assetTrack.dovi) ? assetTrack.dovi : nil
        dropsDolbyVision = assetTrack.dovi != nil && dolbyVision == nil
        super.init(assetTrack: assetTrack, options: options, codecName: "HEVC", hdrMetadata: parameterSets.hdrMetadata, isInterrupted: isInterrupted)
    }

    /// FFmpeg's hwaccel can stay without a picture for the rest of the file after an error.
    override var skipsDamagedGOPs: Bool { true }

    override func inspect(data: UnsafeBufferPointer<UInt8>, packet: Packet) -> AccessUnit {
        var unit = AccessUnit()
        let nalUnits = HEVCNALUnit.units(in: data, lengthSize: parameterSets.lengthSize)
        let pictureType = nalUnits.first { $0.isSlice && $0.layer == 0 }?.type
        // 16 ... 18 BLA, 19 and 20 IDR, 21 CRA. Files without any of them start at what the container calls a key frame.
        let isIRAP = pictureType.map { (16 ... 21).contains($0) } ?? false
        unit.isRandomAccess = isIRAP || packet.isKeyFrame
        unit.startsSequence = isIRAP && (pictureType != 21 || isAfterEndOfSequence)
        unit.dependsOnPreviousGOP = pictureType == 8 || pictureType == 9 // RASL
        for nalUnit in nalUnits {
            switch parameterSets.update(with: nalUnit) {
            case .none:
                break
            case .picture:
                unit.changesFormat = true
            case .sequence:
                unit.changesFormat = true
                unit.startsSequence = unit.startsSequence || unit.isRandomAccess
            }
            if unit.isRandomAccess, nalUnit.type == HEVCNALUnit.prefixSEI {
                unit.hdrMetadata.merge(HEVCSupplementalInformation(nalUnit).hdrMetadata)
            }
        }
        if pictureType != nil {
            isAfterEndOfSequence = false
        }
        // End of sequence, end of bitstream. They follow the picture.
        if nalUnits.last.map({ $0.type == 36 || $0.type == 37 }) ?? false {
            isAfterEndOfSequence = true
        }
        return unit
    }

    override func blockBuffer(data: UnsafeMutableBufferPointer<UInt8>) -> CMBlockBuffer? {
        guard parameterSets.lengthSize != 4 || dropsDolbyVision else {
            return Self.noCopyBlockBuffer(data: data)
        }
        let nalUnits = HEVCNALUnit.units(in: UnsafeBufferPointer(data), lengthSize: parameterSets.lengthSize).filter {
            !dropsDolbyVision || ($0.type != HEVCNALUnit.dolbyVisionRPU && $0.type != HEVCNALUnit.dolbyVisionEL)
        }
        let size = nalUnits.reduce(0) { $0 + 4 + $1.data.count }
        var blockBuffer: CMBlockBuffer?
        guard size > 0, CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            return nil
        }
        var offset = 0
        for nalUnit in nalUnits {
            var length = UInt32(nalUnit.data.count).bigEndian
            CMBlockBufferReplaceDataBytes(with: &length, blockBuffer: blockBuffer, offsetIntoDestination: offset, dataLength: 4)
            CMBlockBufferReplaceDataBytes(with: nalUnit.data.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: offset + 4, dataLength: nalUnit.data.count)
            offset += 4 + nalUnit.data.count
        }
        return blockBuffer
    }

    override func makeFormat() -> Format? {
        guard let sequence = parameterSets.sequence, let record = parameterSets.configurationRecord,
              sequence.chromaFormat == 1, sequence.bitDepth == sequence.chromaBitDepth, [8, 10].contains(sequence.bitDepth)
        else {
            return nil
        }
        var atoms = ["hvcC": record]
        if let dolbyVision {
            // dvvC is the name of the box for profiles above 7
            atoms["dvvC"] = dolbyVision.configurationRecord
        }
        var extensions = makeAttachments()
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms
        var description: CMVideoFormatDescription?
        let codecpar = assetTrack.codecpar
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: dolbyVision == nil ? kCMVideoCodecType_HEVC : kCMVideoCodecType_DolbyVisionHEVC,
            width: sequence.width, height: sequence.height, extensions: extensions as CFDictionary, formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            KSLog("[video] HEVC format description error \(status)")
            return nil
        }
        return Format(
            description: description,
            pixelFormat: .biPlanar420(bitDepth: sequence.bitDepth, isFullRange: codecpar.color_range == AVCOL_RANGE_JPEG),
            sessionProperties: [kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata: kCFBooleanTrue as Any],
            reorderDepth: sequence.reorderDepth
        )
    }

    override func makeAttachments() -> [CFString: Any] {
        let codecpar = assetTrack.codecpar
        var dic = attachments(primaries: codecpar.color_primaries, transfer: codecpar.color_trc, matrix: codecpar.color_space)
        if let chroma = codecpar.chroma_location.chroma {
            dic[kCVImageBufferChromaLocationTopFieldKey] = chroma
            dic[kCVImageBufferChromaLocationBottomFieldKey] = chroma
        }
        return dic
    }
}

extension DOVIDecoderConfigurationRecord {
    /// DOVIDecoderConfigurationRecord as in the dvcC and dvvC boxes ("Dolby Vision Streams Within
    /// the ISO Base Media File Format").
    var configurationRecord: Data {
        var data = Data(count: 24)
        data[0] = dv_version_major
        data[1] = dv_version_minor
        data[2] = dv_profile << 1 | dv_level >> 5
        data[3] = (dv_level & 0x1F) << 3 | rpu_present_flag << 2 | el_present_flag << 1 | bl_present_flag
        data[4] = dv_bl_signal_compatibility_id << 4
        return data
    }
}
