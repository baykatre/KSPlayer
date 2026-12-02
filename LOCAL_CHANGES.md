# KSPlayer for JellyGo

Fork used by [JellyGo](https://github.com/baykatre/jellygo); the changes are on the branch `jellygo`. Modified by baykatre, December 2026.

Upstream: https://github.com/kingslay/KSPlayer, revision
`0947b3e4d755addcea04980fe7cb4a4d92810bf2` (2026-10-02), GPLv3 (see `LICENSE`).
No newer revision has different sources: the later commits with sources (`be7f60d` on `main`,
branch `GPLv3`) change only the README and the FFmpegKit version in `Package.swift`, and from
`072f6a2` (2026-10-08) on, `main` ships binaries without an iOS device build.

## Local changes

Two decoders feed VideoToolbox directly, because FFmpegKit's FFmpeg 6.1 cannot do it as needed:

- AV1: it has no VideoToolbox hwaccel and decodes with libdav1d on the CPU.
- HEVC with Dolby Vision 8.1/8.4 or HDR10+ in MP4/Matroska: its hwaccel loses the per-frame
  metadata (and the static metadata). Profile 7 is decoded here as its HDR10 base layer.

Everything else (other HEVC, Annex B input, profile 5 and 8.2) takes the same path as upstream.

New files in `Sources/KSPlayer/MEPlayer/`:

- `VideoToolboxSessionDecode.swift`: what both decoders share. Packets in flight, reordering,
  recovery of a lost session, the switch to `FFmpegDecode`. Design notes are at the top.
- `AV1VideoToolboxDecode.swift`, `HEVCVideoToolboxDecode.swift`: what is particular to the codec.
- `AV1Bitstream.swift`: OBUs, sequence header, `av1C`. `HEVCBitstream.swift`: NAL units, parameter
  sets, `hvcC`, SEI. `BitReader.swift`.
- `HDRMetadata.swift`: static HDR metadata, and public `HDRType`.
- `VideoDecoderInfo.swift`: public `VideoDecodeType` and `VideoDecoderInfo`.

`HDRType` and `VideoDecodeType` use the names of upstream's current binaries.

Changed files:

- `MEPlayerItemTrack.swift`: `makeDecode` takes the first packet and picks the new decoders; AV1
  never goes to `VideoToolboxDecode`. `DecodeProtocol` has a new `drain(endOfStream:)` (no-op by
  default), called when the packet queue is empty, at the end of the file and after each packet of
  a synchronous track. `isEndOfFile` wakes the decoding thread when it waits for packets.
- `CircularBuffer.swift`: `isComplete`, for that.
- `KSOptions.swift`: `preservesDynamicHDR` (default true) switches the HEVC decoder off.
- `FFmpegAssetTrack.swift`: public `videoDecoder` and `dynamicHDR`, internal `sessionDecodeFailed`;
  for AV1 the format description gets a clean `av1C`, and the `extradata[4] == 0xFE` hack is skipped.
- `AVFFmpegExtension.swift`: `AV_CODEC_ID_AV1` maps to `kCMVideoCodecType_AV1`.
- `VideoToolboxDecode.swift`: atom name `av1C`; reports `videoDecoder`.
- `FFmpegDecode.swift`: reports `videoDecoder` (FFmpeg's hwaccel or the software decoder's name).
- `Package.swift`: FFmpegKit pinned to
  `d7048037a2eb94a3b08113fbf43aa92bdcb332d9`, the revision the Xcode project pins.

`git diff 0947b3e4 jellygo` shows every change.
