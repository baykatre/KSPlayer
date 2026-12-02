//
//  VideoDecoderInfo.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//

import Foundation

/// How a video track is decoded. The case names are those of `VideoDecodeType` in KSPlayer's
/// current binary releases, so that callers survive a later move to upstream.
public enum VideoDecodeType: String, Sendable {
    /// FFmpeg's decoder with its VideoToolbox hwaccel.
    case hardware
    /// KSPlayer's own VTDecompressionSession.
    case asynchronousHardware
    case videotoolbox
    /// A decoder that runs on the CPU.
    case software
}

/// The decoder that produced the latest frame of a video track.
public struct VideoDecoderInfo: Equatable, Sendable {
    public let type: VideoDecodeType
    /// "VideoToolbox", or the FFmpeg decoder's name such as "libdav1d".
    public let name: String
    public var isHardware: Bool {
        type != .software
    }
}
