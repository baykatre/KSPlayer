//
//  AV1VideoToolboxDecode.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//
//  AV1 in hardware. The FFmpeg that KSPlayer links (6.1) has no av1_videotoolbox hwaccel and
//  decodes AV1 with libdav1d on the CPU, so this decoder feeds VTDecompressionSession itself.
//
//  - An AV1 temporal unit (one packet) shows exactly one frame, and frames are shown in coding
//    order. Hidden frames and show_existing_frame stay inside VideoToolbox. One packet in, one
//    frame out, with the packet's timestamp: no reordering is needed.
//  - Several packets in flight matter here: film grain is applied after the decoding proper, and
//    one at a time 4K60 with film grain barely runs at full speed on an M3 Pro.
//  - Whatever VideoToolbox cannot do ends in libdav1d.
//

import CoreMedia
import Libavcodec
import VideoToolbox

final class AV1VideoToolboxDecode: VideoToolboxSessionDecode {
    var sequenceHeader: AV1SequenceHeader?

    static func canDecode(assetTrack: FFmpegAssetTrack, options: KSOptions) -> Bool {
        // The first chips with an AV1 decoder came with iOS 17.
        guard #available(iOS 17.0, tvOS 17.0, macOS 14.0, *) else {
            return false
        }
        return assetTrack.codecpar.codec_id == AV_CODEC_ID_AV1
            && canDecode(assetTrack: assetTrack, options: options, codecType: kCMVideoCodecType_AV1)
    }

    init(assetTrack: FFmpegAssetTrack, options: KSOptions, isInterrupted: @escaping () -> Bool) {
        sequenceHeader = AV1SequenceHeader(extradata: assetTrack.codecpar.extradata, size: Int(assetTrack.codecpar.extradata_size))
        super.init(assetTrack: assetTrack, options: options, codecName: "AV1", isInterrupted: isInterrupted)
    }

    override func inspect(data: UnsafeBufferPointer<UInt8>, packet: Packet) -> AccessUnit {
        let temporalUnit = AV1TemporalUnit(data: data)
        var unit = AccessUnit()
        unit.isRandomAccess = packet.isKeyFrame || temporalUnit.startsWithKeyFrame
        unit.startsSequence = unit.isRandomAccess
        unit.hdrMetadata = temporalUnit.hdrMetadata
        if let header = temporalUnit.sequenceHeader, header.payload != sequenceHeader?.payload {
            // New size, bit depth, colours...: the old session cannot decode it.
            sequenceHeader = header
            unit.changesFormat = true
        }
        return unit
    }

    override func blockBuffer(data: UnsafeMutableBufferPointer<UInt8>) -> CMBlockBuffer? {
        // A leading temporal delimiter: MP4 and Matroska leave it out and VideoToolbox expects that.
        let delimiterSize = AV1TemporalUnit.temporalDelimiterSize(UnsafeBufferPointer(data))
        return Self.noCopyBlockBuffer(data: UnsafeMutableBufferPointer(rebasing: data[delimiterSize...]))
    }

    override func makeFormat() -> Format? {
        guard let header = sequenceHeader,
              // Apple's decoders do the Main profile: 4:2:0 with 8 or 10 bits.
              header.profile == 0, !header.monochrome, !header.hasSpatialLayers
        else {
            return nil
        }
        var extensions = makeAttachments()
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["av1C": header.configurationRecord]
        extensions[kCMFormatDescriptionExtension_BitsPerComponent] = header.highBitDepth ? 10 : 8
        extensions[kCMFormatDescriptionExtension_FullRangeVideo] = header.isFullRange
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_AV1, width: header.maxWidth, height: header.maxHeight,
            extensions: extensions as CFDictionary, formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            KSLog("[video] AV1 format description error \(status)")
            return nil
        }
        return Format(description: description, pixelFormat: .biPlanar420(bitDepth: header.highBitDepth ? 10 : 8, isFullRange: header.isFullRange))
    }

    /// As in FFmpeg the bitstream wins over the container.
    override func makeAttachments() -> [CFString: Any] {
        guard let header = sequenceHeader else {
            return [:]
        }
        let codecpar = assetTrack.codecpar
        var dic = attachments(
            primaries: header.colorPrimaries == AVCOL_PRI_UNSPECIFIED ? codecpar.color_primaries : header.colorPrimaries,
            transfer: header.transferCharacteristic == AVCOL_TRC_UNSPECIFIED ? codecpar.color_trc : header.transferCharacteristic,
            matrix: header.colorSpace == AVCOL_SPC_UNSPECIFIED ? codecpar.color_space : header.colorSpace
        )
        // chroma_sample_position: 1 = CSP_VERTICAL (left), 2 = CSP_COLOCATED (top left)
        let chroma = header.chromaSamplePosition == 2 ? kCVImageBufferChromaLocation_TopLeft : kCVImageBufferChromaLocation_Left
        dic[kCVImageBufferChromaLocationTopFieldKey] = chroma
        dic[kCVImageBufferChromaLocationBottomFieldKey] = chroma
        return dic
    }
}
