//
//  VideoToolboxSessionDecode.swift
//  KSPlayer (JellyGo addition, not part of upstream)
//
//  What AV1VideoToolboxDecode and HEVCVideoToolboxDecode have in common: feeding a
//  VTDecompressionSession, putting the frames in order, replacing a lost session, and leaving to
//  FFmpeg what VideoToolbox cannot do.
//
//  - A few packets are in flight at a time. The results are picked up in decoding order on the
//    decoding thread (`pending`); VideoToolbox's callback only stores them. Nothing is in flight
//    when the thread goes to sleep: `drain` picks up the rest.
//  - Decoded frames pass through `reorder`, which holds back as many as the stream says it needs
//    (none for AV1), so they leave in presentation order.
//  - The packets that could still be needed are kept, GOP by GOP (`gops`). A GOP goes once the key
//    frame after it was handed out: until then, pictures that precede that key frame in
//    presentation order may still refer to the older GOP. When the session is lost (iOS takes it
//    away in the background) or has to be given up, these packets are decoded again, without
//    output for what was handed out before. Playback goes on with the next frame.
//  - `giveUp` hands over to `FFmpegDecode`, for good for this track.
//    HEVC skips a damaged GOP first: FFmpeg's decoder would only use the same hardware.
//

import CoreMedia
import FFmpegKit
import Libavcodec
import VideoToolbox
#if canImport(UIKit)
import UIKit
#endif

class VideoToolboxSessionDecode: DecodeProtocol {
    typealias Completion = (Result<MEFrame, Error>) -> Void

    /// All a session and its frames need to know about the stream.
    final class Format {
        let description: CMVideoFormatDescription
        let pixelFormat: OSType
        let specification: [CFString: Any]
        let sessionProperties: [CFString: Any]
        /// Frames to hold back until their order is certain.
        let reorderDepth: Int
        init(description: CMVideoFormatDescription, pixelFormat: OSType, specification: [CFString: Any] = [:], sessionProperties: [CFString: Any] = [:], reorderDepth: Int = 0) {
            self.description = description
            self.pixelFormat = pixelFormat
            self.specification = specification
            self.sessionProperties = sessionProperties
            self.reorderDepth = reorderDepth
        }
    }

    /// What a subclass finds out about a packet.
    struct AccessUnit {
        /// Decoding can start here.
        var isRandomAccess = false
        /// No later picture precedes this one or refers to anything before it.
        var startsSequence = false
        /// Needs pictures from before the last random access point (HEVC RASL).
        var dependsOnPreviousGOP = false
        /// `currentFormat` has to be made again before this packet.
        var changesFormat = false
        var hdrMetadata = StaticHDRMetadata()
    }

    fileprivate final class Item {
        let packet: Packet
        let unit: AccessUnit
        let format: Format
        init(packet: Packet, unit: AccessUnit, format: Format) {
            self.packet = packet
            self.unit = unit
            self.format = format
        }
    }

    fileprivate enum Output {
        case frame(CVPixelBuffer)
        /// Decoded, but not meant to be shown.
        case none
        case failure(OSStatus)
    }

    /// A packet handed to VideoToolbox. The callback holds on to it, and thereby to the packet's
    /// memory, until VideoToolbox is done with it.
    fileprivate final class Submission: @unchecked Sendable {
        let item: Item
        let completionHandler: Completion
        private let condition = NSCondition()
        private var output: Output?
        var isFinished: Bool {
            condition.lock()
            defer { condition.unlock() }
            return output != nil
        }

        init(item: Item, completionHandler: @escaping Completion) {
            self.item = item
            self.completionHandler = completionHandler
        }

        func finish(_ output: Output) {
            condition.lock()
            if self.output == nil {
                self.output = output
            }
            condition.signal()
            condition.unlock()
        }

        func wait() -> Output {
            condition.lock()
            defer { condition.unlock() }
            let limit = Date(timeIntervalSinceNow: 3)
            while output == nil {
                if !condition.wait(until: limit) {
                    break
                }
            }
            return output ?? .failure(kVTInvalidSessionErr)
        }
    }

    /// Packets in flight.
    private static let maxPending = 4
    /// Packets that fail one after the other (after frames were decoded) before giving up.
    private static let maxFailures = 8
    /// Sessions lost in quick succession (fewer than `stableFrameCount` frames each) before giving up.
    private static let maxSessionLosses = 5
    private static let stableFrameCount = 60
    /// Damaged GOPs in quick succession before giving up, see `skipsDamagedGOPs`.
    private static let maxDamagedGOPs = 3
    /// Errors of FFmpeg's decoder, one after the other, that are passed over after the switch.
    /// Reporting one ends the track for good.
    private static let maxFallbackFailures = 300
    /// Errors that mean "this session is dead", as opposed to "this packet is bad".
    private static let sessionErrors: Set<OSStatus> = [
        kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr, kVTVideoDecoderNotAvailableNowErr,
        kVTVideoDecoderRemovedErr, kVTSessionMalfunctionErr,
    ]
    /// Limit for the packets kept for a replay.
    private static let maxReplayBytes = 64 << 20

    let assetTrack: FFmpegAssetTrack
    private let options: KSOptions
    /// For the log.
    private let codecName: String
    /// True when the track was flushed or closed, to leave a long replay early.
    private let isInterrupted: () -> Bool
    private(set) var hdrMetadata: StaticHDRMetadata {
        didSet {
            if hdrMetadata != oldValue {
                updateAttachments()
            }
        }
    }

    private var edrMetaData: EDRMetaData?
    private var attachments: CFDictionary?
    private(set) var session: VTDecompressionSession?
    private var sessionFormat: Format?
    private(set) var currentFormat: Format?
    private var formatIsStale = true
    /// FFmpeg's decoder, once this one has given up.
    private(set) var fallback: FFmpegDecode?
    /// Frames up to here were handed out before the switch to `fallback`.
    private var shownThrough: Int64?

    private var pending = [Submission]()
    private var reorder = [(item: Item, pixelBuffer: CVPixelBuffer)]()
    private var waitingForKeyFrame = true
    /// Decoding started at the last random access point, so pictures that depend on earlier ones are skipped.
    private var leadingPicturesAreLost = true
    private var gops = [[Item]]()
    private var replayBytes = 0
    /// Session was lost and could not be replaced yet (the app is in the background).
    private var needsRecovery = false
    private var failures = 0
    private var damagedGOPs = 0
    private var sessionLosses = 0
    private var framesSinceLoss = 0
    private var hasDecodedFrame = false
    /// Last frame handed out.
    private var lastTimestamp: Int64?
    /// For the frames in `reorder` at the end of the stream.
    private var lastCompletionHandler: Completion?

    init(assetTrack: FFmpegAssetTrack, options: KSOptions, codecName: String, hdrMetadata: StaticHDRMetadata = StaticHDRMetadata(), isInterrupted: @escaping () -> Bool) {
        self.assetTrack = assetTrack
        self.options = options
        self.codecName = codecName
        self.isInterrupted = isInterrupted
        var metadata = StaticHDRMetadata(codecpar: assetTrack.codecpar)
        metadata.merge(hdrMetadata)
        self.hdrMetadata = metadata
        edrMetaData = metadata.edrMetaData
        _ = AppActivity.shared
    }

    deinit {
        invalidateSession()
    }

    static func canDecode(assetTrack: FFmpegAssetTrack, options: KSOptions, codecType: CMVideoCodecType) -> Bool {
        options.hardwareDecode
            // Filters need FFmpeg's frames.
            && options.videoFilters.isEmpty && !options.autoDeInterlace
            && !assetTrack.sessionDecodeFailed
            && VTIsHardwareDecodeSupported(codecType)
    }

    // MARK: For subclasses

    /// After a damaged packet, go on at the next key frame instead of giving up. For codecs where
    /// FFmpeg would only use the same hardware.
    var skipsDamagedGOPs: Bool { false }

    /// Looks at a packet and takes over the parameter sets in it. Called once per packet, in order.
    func inspect(data _: UnsafeBufferPointer<UInt8>, packet _: Packet) -> AccessUnit {
        AccessUnit()
    }

    /// nil if VideoToolbox cannot decode the stream.
    func makeFormat() -> Format? {
        nil
    }

    /// Colour and shape of the picture; set on every frame.
    func makeAttachments() -> [CFString: Any] {
        [:]
    }

    /// Attachments for these colours, with the shape of the picture and the static HDR metadata.
    func attachments(primaries: AVColorPrimaries, transfer: AVColorTransferCharacteristic, matrix: AVColorSpace) -> [CFString: Any] {
        var dic = [CFString: Any]()
        dic[kCVImageBufferColorPrimariesKey] = primaries == AVCOL_PRI_UNSPECIFIED ? nil : primaries.colorPrimaries
        dic[kCVImageBufferTransferFunctionKey] = transfer == AVCOL_TRC_UNSPECIFIED ? nil : transfer.transferFunction
        dic[kCVImageBufferYCbCrMatrixKey] = matrix == AVCOL_SPC_UNSPECIFIED ? nil : matrix.ycbcrMatrix
        if transfer == AVCOL_TRC_GAMMA22 || transfer == AVCOL_TRC_GAMMA28 {
            dic[kCVImageBufferGammaLevelKey] = transfer == AVCOL_TRC_GAMMA22 ? 2.2 : 2.8
        }
        dic[kCVImageBufferPixelAspectRatioKey] = assetTrack.codecpar.sample_aspect_ratio.size.aspectRatio
        dic[kCVImageBufferMasteringDisplayColorVolumeKey] = hdrMetadata.masteringDisplay
        dic[kCVImageBufferContentLightLevelInfoKey] = hdrMetadata.contentLight
        return dic
    }

    /// The packet as VideoToolbox wants it. `noCopyBlockBuffer` is enough if it needs no change.
    func blockBuffer(data: UnsafeMutableBufferPointer<UInt8>) -> CMBlockBuffer? {
        Self.noCopyBlockBuffer(data: data)
    }

    static func noCopyBlockBuffer(data: UnsafeMutableBufferPointer<UInt8>) -> CMBlockBuffer? {
        var blockBuffer: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: data.baseAddress, blockLength: data.count, blockAllocator: kCFAllocatorNull,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &blockBuffer
        )
        return blockBuffer
    }

    // MARK: DecodeProtocol

    func decodeFrame(from packet: Packet, completionHandler: @escaping Completion) {
        guard fallback == nil else {
            decodeInFallback(packet, completionHandler: completionHandler)
            return
        }
        guard let corePacket = packet.corePacket?.pointee, let data = corePacket.data, corePacket.size > 0 else {
            return
        }
        let unit = inspect(data: UnsafeBufferPointer(start: data, count: Int(corePacket.size)), packet: packet)
        // Also when the packet itself is skipped below.
        formatIsStale = formatIsStale || unit.changesFormat
        if unit.isRandomAccess {
            if let lastTimestamp, packet.timestamp <= lastTimestamp {
                // The file starts over without a flush (loop playback).
                startOver()
                self.lastTimestamp = nil
            }
            leadingPicturesAreLost = waitingForKeyFrame || unit.startsSequence
            waitingForKeyFrame = false
        } else if waitingForKeyFrame || (unit.dependsOnPreviousGOP && leadingPicturesAreLost) {
            return
        }
        if formatIsStale {
            formatIsStale = false
            if unit.startsSequence {
                // The frames so far are complete, and a replay cannot reach back over the change.
                startOver()
            }
            currentFormat = makeFormat()
            updateAttachments()
        }
        if fallback == nil, currentFormat !== sessionFormat {
            // A picture parameter set can change between two pictures. The session usually takes it.
            drain(endOfStream: false)
        }
        guard fallback == nil else {
            decodeInFallback(packet, completionHandler: completionHandler)
            return
        }
        if waitingForKeyFrame {
            // An error turned up while draining.
            guard unit.isRandomAccess else {
                return
            }
            waitingForKeyFrame = false
            leadingPicturesAreLost = true
        }
        hdrMetadata.merge(unit.hdrMetadata)
        guard let currentFormat else {
            giveUp(reason: "the stream is not supported", lastPacket: packet, completionHandler: completionHandler)
            return
        }
        let item = Item(packet: packet, unit: unit, format: currentFormat)
        keepForReplay(item)
        if needsRecovery {
            // Still in the background: look again only now and then.
            if !AppActivity.shared.isInBackground || unit.isRandomAccess {
                recover(completionHandler: completionHandler)
            }
            return
        }
        guard prepareSession(for: currentFormat, isFirst: unit.startsSequence || gops.count == 1 && gops[0].count == 1) else {
            if AppActivity.shared.isInBackground {
                needsRecovery = true
            } else {
                giveUp(reason: "no hardware session", completionHandler: completionHandler)
            }
            return
        }
        pending.append(submit(item, completionHandler: completionHandler))
        while let first = pending.first, pending.count >= Self.maxPending || first.isFinished {
            handleFirstPending()
        }
    }

    func drain(endOfStream: Bool) {
        while !pending.isEmpty {
            handleFirstPending()
        }
        if endOfStream, let completionHandler = lastCompletionHandler {
            emitReordered(keeping: 0, completionHandler: completionHandler)
        }
    }

    func doFlushCodec() {
        reset()
        fallback?.doFlushCodec()
    }

    func decode() {
        reset()
        fallback?.decode()
    }

    func shutdown() {
        reset()
        invalidateSession()
        fallback?.shutdown()
        fallback = nil
    }

    private func reset() {
        // Whatever is in flight finishes on its own and is ignored.
        pending.removeAll()
        reorder.removeAll()
        waitingForKeyFrame = true
        gops.removeAll()
        replayBytes = 0
        lastTimestamp = nil
        shownThrough = nil
        lastCompletionHandler = nil
        failures = 0
    }

    private func keepForReplay(_ item: Item) {
        if item.unit.isRandomAccess {
            gops.append([])
        }
        guard !gops.isEmpty else {
            return
        }
        gops[gops.count - 1].append(item)
        replayBytes += Int(item.packet.size)
        while replayBytes > Self.maxReplayBytes, !gops.isEmpty {
            dropFirstGOP()
        }
    }

    private func dropFirstGOP() {
        replayBytes -= gops.removeFirst().reduce(0) { $0 + Int($1.packet.size) }
    }

    private func startOver() {
        drain(endOfStream: true)
        gops.removeAll()
        replayBytes = 0
    }

    private func updateAttachments() {
        attachments = makeAttachments() as CFDictionary
        edrMetaData = hdrMetadata.edrMetaData
    }
}

// MARK: - Results

fileprivate extension VideoToolboxSessionDecode {
    func handleFirstPending() {
        let submission = pending.removeFirst()
        handle(submission.wait(), of: submission.item, completionHandler: submission.completionHandler)
    }

    /// False when the session is gone (and was replaced, or replaced by `fallback`).
    @discardableResult
    func handle(_ output: Output, of item: Item, isReplay: Bool = false, completionHandler: @escaping Completion) -> Bool {
        switch output {
        case let .frame(pixelBuffer):
            failures = 0
            framesSinceLoss += 1
            if framesSinceLoss >= Self.stableFrameCount {
                sessionLosses = 0
                damagedGOPs = 0
            }
            hasDecodedFrame = true
            lastCompletionHandler = completionHandler
            if item.unit.startsSequence {
                emitReordered(keeping: 0, completionHandler: completionHandler)
            }
            let index = reorder.firstIndex { $0.item.packet.timestamp > item.packet.timestamp } ?? reorder.count
            reorder.insert((item, pixelBuffer), at: index)
            emitReordered(keeping: item.format.reorderDepth, completionHandler: completionHandler)
        case .none:
            hasDecodedFrame = true
        case let .failure(status) where Self.sessionErrors.contains(status) || AppActivity.shared.isInBackground:
            // In the background every error is put down to iOS having taken the decoder away.
            if !isReplay {
                KSLog("[video] \(codecName) VideoToolbox session lost: \(status)")
                recover(completionHandler: completionHandler)
            }
            return false
        case let .failure(status):
            failures += 1
            KSLog("[video] \(codecName) VideoToolbox error \(status), \(failures) in a row")
            // One damaged packet is no reason to leave the hardware, a stream it never decoded is.
            guard !hasDecodedFrame || failures >= Self.maxFailures else {
                break
            }
            if skipsDamagedGOPs, hasDecodedFrame || damagedGOPs > 0, damagedGOPs < Self.maxDamagedGOPs {
                damagedGOPs += 1
                KSLog("[video] \(codecName) waits for the next key frame")
                failures = 0
                emitReordered(keeping: 0, completionHandler: completionHandler)
                if let last = gops.last, !last.contains(where: { $0 === item }) {
                    // It is already there.
                    while gops.count > 1 {
                        dropFirstGOP()
                    }
                    if !isReplay {
                        recover(completionHandler: completionHandler)
                    }
                } else {
                    pending.removeAll()
                    gops.removeAll()
                    replayBytes = 0
                    waitingForKeyFrame = true
                    invalidateSession()
                }
            } else {
                giveUp(reason: "error \(status)", completionHandler: completionHandler)
            }
            return false
        }
        return true
    }

    func emitReordered(keeping count: Int, completionHandler: Completion) {
        while reorder.count > count {
            let (item, pixelBuffer) = reorder.removeFirst()
            let packet = item.packet
            if let attachments {
                CVBufferSetAttachments(pixelBuffer, attachments, .shouldPropagate)
            }
            let frame = VideoVTBFrame(fps: assetTrack.nominalFrameRate, isDovi: assetTrack.dovi != nil)
            frame.corePixelBuffer = pixelBuffer
            frame.edrMetaData = edrMetaData
            frame.timebase = assetTrack.timebase
            frame.position = packet.position
            frame.timestamp = packet.timestamp
            frame.duration = packet.duration
            frame.size = packet.size
            lastTimestamp = max(lastTimestamp ?? packet.timestamp, packet.timestamp)
            while gops.count > 1, let keyFrame = gops[1].first, keyFrame.packet.timestamp <= packet.timestamp {
                dropFirstGOP()
            }
            assetTrack.videoDecoder = VideoDecoderInfo(type: .videotoolbox, name: "VideoToolbox")
            assetTrack.dynamicHDR = pixelBuffer.dynamicHDR
            completionHandler(.success(frame))
        }
    }

    /// Replaces a lost session, brings it to where the old one was and decodes what was in flight.
    func recover(completionHandler: @escaping Completion) {
        pending.removeAll()
        replay: while true {
            invalidateSession()
            reorder.removeAll()
            if AppActivity.shared.isInBackground {
                // Expected there; it says nothing about the stream or the decoder.
                sessionLosses = 0
            } else {
                sessionLosses += 1
                framesSinceLoss = 0
                if sessionLosses > Self.maxSessionLosses {
                    giveUp(reason: "the session is lost again and again", completionHandler: completionHandler)
                    return
                }
            }
            guard !gops.isEmpty else {
                needsRecovery = false
                waitingForKeyFrame = true
                return
            }
            let shown = lastTimestamp
            for (index, gop) in gops.enumerated() {
                for item in gop where index > 0 || !item.unit.dependsOnPreviousGOP {
                    if isInterrupted() {
                        needsRecovery = false
                        waitingForKeyFrame = true
                        return
                    }
                    let wasShown = shown.map { item.packet.timestamp <= $0 } ?? false
                    let output = prepareSession(for: item.format, isFirst: session == nil)
                        ? submit(item, isPreroll: wasShown, completionHandler: completionHandler).wait()
                        : Output.failure(kVTInvalidSessionErr)
                    if !handle(output, of: item, isReplay: true, completionHandler: completionHandler) {
                        if fallback != nil || waitingForKeyFrame {
                            needsRecovery = false
                            return
                        }
                        if AppActivity.shared.isInBackground {
                            needsRecovery = true
                            return
                        }
                        continue replay
                    }
                }
            }
            needsRecovery = false
            return
        }
    }

    /// Goes on with FFmpeg's decoder, from the first packet that is still kept, without showing a
    /// frame twice.
    func giveUp(reason: String, lastPacket: Packet? = nil, completionHandler: @escaping Completion) {
        KSLog(level: .warning, "[video] \(codecName) switches to FFmpeg's decoder: \(reason)")
        invalidateSession()
        assetTrack.sessionDecodeFailed = true
        assetTrack.dynamicHDR = []
        needsRecovery = false
        let packets = gops.flatMap { $0.map(\.packet) } + (lastPacket.map { [$0] } ?? [])
        let lastTimestamp = lastTimestamp
        reset()
        shownThrough = lastTimestamp
        fallback = FFmpegDecode(assetTrack: assetTrack, options: options)
        for packet in packets {
            if isInterrupted() {
                return
            }
            decodeInFallback(packet, completionHandler: completionHandler)
        }
    }

    /// FFmpeg returns frames some packets late, so frames that were already shown can still
    /// arrive after the replay.
    func decodeInFallback(_ packet: Packet, completionHandler: @escaping Completion) {
        fallback?.decodeFrame(from: packet) { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case let .success(frame):
                self.failures = 0
                if let shownThrough = self.shownThrough {
                    if frame.timestamp <= shownThrough {
                        return
                    }
                    self.shownThrough = nil
                }
            case .failure:
                self.failures += 1
                if self.failures < Self.maxFallbackFailures {
                    return
                }
            }
            completionHandler(result)
        }
    }
}

// MARK: - VideoToolbox

private extension VideoToolboxSessionDecode {
    func submit(_ item: Item, isPreroll: Bool = false, completionHandler: @escaping Completion) -> Submission {
        let submission = Submission(item: item, completionHandler: completionHandler)
        guard let session, let corePacket = item.packet.corePacket?.pointee, let data = corePacket.data else {
            submission.finish(.failure(kVTInvalidSessionErr))
            return submission
        }
        guard let blockBuffer = blockBuffer(data: UnsafeMutableBufferPointer(start: data, count: Int(corePacket.size))) else {
            submission.finish(.failure(kVTVideoDecoderBadDataErr))
            return submission
        }
        var sampleSize = CMBlockBufferGetDataLength(blockBuffer)
        guard sampleSize > 0 else {
            submission.finish(.none)
            return submission
        }
        var sampleBuffer: CMSampleBuffer?
        var status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: item.format.description, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            submission.finish(.failure(status))
            return submission
        }
        // AV_PKT_FLAG_DISCARD: needed as a reference, but cut off by an MP4 edit list.
        let isHidden = isPreroll || corePacket.flags & AV_PKT_FLAG_DISCARD != 0
        let flags: VTDecodeFrameFlags = isHidden ? [._EnableAsynchronousDecompression, ._DoNotOutputFrame] : ._EnableAsynchronousDecompression
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: flags, infoFlagsOut: nil) { status, _, imageBuffer, _, _ in
            if status != noErr {
                submission.finish(.failure(status))
            } else if isHidden {
                submission.finish(.none)
            } else if let imageBuffer {
                submission.finish(.frame(imageBuffer))
            } else {
                // Must count as an error, or the screen could stay black unnoticed.
                submission.finish(.failure(kVTVideoDecoderBadDataErr))
            }
        }
        if status != noErr {
            submission.finish(.failure(status))
        }
        return submission
    }

    func invalidateSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        sessionFormat = nil
        hasDecodedFrame = false
    }

    /// Makes sure that `session` can decode packets of this format. Only for the first packet of a
    /// sequence may it be another session, others refer to pictures in the old one.
    func prepareSession(for format: Format, isFirst: Bool) -> Bool {
        if let session, let sessionFormat {
            if sessionFormat === format {
                return true
            }
            if sessionFormat.pixelFormat == format.pixelFormat, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format.description) {
                self.sessionFormat = format
                return true
            }
            invalidateSession()
        }
        guard isFirst else {
            return false
        }
        // The size is left out on purpose: frames come as large as they were coded.
        let imageAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format.pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var specification = format.specification
        if #available(iOS 17.0, tvOS 17.0, *) {
            specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true
        }
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format.description, decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: imageAttributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            KSLog("[video] \(codecName) VideoToolbox session error \(status)")
            return false
        }
        for (key, value) in format.sessionProperties {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        self.session = session
        sessionFormat = format
        return true
    }
}

extension OSType {
    static func biPlanar420(bitDepth: Int, isFullRange: Bool) -> OSType {
        if bitDepth > 8 {
            return isFullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } else {
            return isFullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }
}

/// Tells the decoding thread whether the app is in the background, where iOS takes the
/// hardware decoder away.
private final class AppActivity: @unchecked Sendable {
    static let shared = AppActivity()
    private let lock = NSLock()
    private var background = false
    var isInBackground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return background
    }

    private init() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in self?.set(true) }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in self?.set(false) }
        DispatchQueue.main.async {
            self.set(UIApplication.shared.applicationState == .background)
        }
        #endif
    }

    private func set(_ value: Bool) {
        lock.lock()
        background = value
        lock.unlock()
    }
}
