//
//  SubtitleDecode.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/11.
//

import CoreGraphics
import Foundation
import FFmpegKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
class SubtitleDecode: DecodeProtocol {
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private let scale = VideoSwresample(dstFormat: AV_PIX_FMT_ARGB, isDovi: false)
    private var subtitle = AVSubtitle()
    private var startTime = TimeInterval(0)
    private let assParse = AssParse()
    private let assData: ASSSubtitleData?
    required init(assetTrack: FFmpegAssetTrack, options: KSOptions) {
        assData = ["ass", "ssa"].contains(assetTrack.codecName.lowercased()) ? assetTrack.assSubtitleData : nil
        startTime = assetTrack.subtitleTimelineOrigin ?? assetTrack.startTime.seconds
        do {
            codecContext = try assetTrack.createContext(options: options)
            codecContext?.pointee.pkt_timebase = assetTrack.timebase.rational
            if let pointer = codecContext?.pointee.subtitle_header {
                let subtitleHeader = String(cString: pointer)
                _ = assParse.canParse(scanner: Scanner(string: subtitleHeader))
                if let size = codecContext?.pointee.subtitle_header_size, size > 0 {
                    assData?.configure(header: Data(bytes: pointer, count: Int(size)))
                }
            }
        } catch {
            KSLog(error as CustomStringConvertible)
        }
    }

    func decode() {}

    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        guard let codecContext else {
            return
        }
        var gotsubtitle = Int32(0)
        _ = avcodec_decode_subtitle2(codecContext, &subtitle, &gotsubtitle, packet.corePacket)
        if gotsubtitle == 0 {
            return
        }
        defer { avsubtitle_free(&subtitle) }
        let timestamp = packet.timestamp
        // For PGS split across packets, FFmpeg keeps the composition time
        // even when the packet that completes the display has a different PTS.
        guard subtitle.pts != .min || timestamp != .min else { return }
        let presentationTime = subtitle.pts != .min ? Double(subtitle.pts) / Double(AV_TIME_BASE)
            : packet.assetTrack.timebase.cmtime(for: timestamp).seconds
        let start = presentationTime - startTime + TimeInterval(subtitle.start_display_time) / 1000
        var duration = 0.0
        if subtitle.end_display_time != UInt32.max, subtitle.end_display_time >= subtitle.start_display_time {
            duration = TimeInterval(subtitle.end_display_time - subtitle.start_display_time) / 1000.0
        }
        if duration == 0, packet.duration != 0 {
            duration = packet.assetTrack.timebase.cmtime(for: packet.duration).seconds
        }
        if let assData {
            for index in 0 ..< Int(subtitle.num_rects) {
                if let raw = subtitle.rects[index]?.pointee.ass {
                    assData.append(Data(bytes: raw, count: strlen(raw)), start: start,
                                   duration: duration > 0 ? duration : 10)
                }
            }
        }
        var parts = text(subtitle: subtitle)
        /// 不用preSubtitleFrame来进行更新end。而是插入一个空的字幕来更新字幕。
        /// 因为字幕有可能不按顺序解码。这样就会导致end比start小，然后这个字幕就不会被清空了。
        if parts.isEmpty {
            parts.append(SubtitlePart(0, 0, attributedString: nil))
        }
        for part in parts {
            part.start = start
            if duration == 0 {
                part.end = .infinity
            } else {
                part.end = start + duration
            }
            let frame = SubtitleFrame(part: part, timebase: packet.assetTrack.timebase)
            frame.timestamp = timestamp
            completionHandler(.success(frame))
        }
    }

    func doFlushCodec() { assData?.resetEvents() }

    func shutdown() {
        scale.shutdown()
        avsubtitle_free(&subtitle)
        // FFmpeg 8 closes the codec when its context is freed.
        avcodec_free_context(&codecContext)
    }

    private func text(subtitle: AVSubtitle) -> [SubtitlePart] {
        var parts = [SubtitlePart]()
        var images = [(CGRect, CGImage)]()
        var origin: CGPoint = .zero
        var attributedString: NSMutableAttributedString?
        for i in 0 ..< Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[i]?.pointee else {
                continue
            }
            if i == 0 {
                origin = CGPoint(x: Int(rect.x), y: Int(rect.y))
            }
            if let text = rect.text {
                if attributedString == nil {
                    attributedString = NSMutableAttributedString()
                }
                attributedString?.append(NSAttributedString(string: String(cString: text)))
            } else if let ass = rect.ass {
                let scanner = Scanner(string: String(cString: ass))
                if let group = assParse.parsePart(scanner: scanner) {
                    parts.append(group)
                }
            } else if rect.type == SUBTITLE_BITMAP {
                if let image = scale.transfer(format: AV_PIX_FMT_PAL8, width: rect.w, height: rect.h, data: Array(tuple: rect.data), linesize: Array(tuple: rect.linesize))?.cgImage() {
                    images.append((CGRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.w), height: Int(rect.h)), image))
                }
            }
        }
        if images.count > 0 {
            let part = SubtitlePart(0, 0, attributedString: nil)
            if images.count > 1 {
                // Combine in a tight local rectangle while keeping its authored origin.
                // A full transparent canvas would hide the real dialogue bounds from pairing.
                let bounds = images.reduce(CGRect.null) { $0.union($1.0) }
                origin = bounds.origin
                images = images.map { ($0.0.offsetBy(dx: -bounds.minX, dy: -bounds.minY), $0.1) }
            }
            var image: UIImage?
            // 因为字幕需要有透明度,所以不能用jpg；tif在iOS支持没有那么好，会有绿色背景； 用heic格式，展示的时候会卡主线程；所以最终用png。
            if let data = CGImage.combine(images: images)?.data(type: .png, quality: 0.2) {
                image = UIImage(data: data)
            }
            part.image = image
            part.origin = origin
            // PGS/DVD/DVB coordinates use the subtitle decoder canvas, which can differ
            // from the movie resolution (e.g. 1080p subtitles on a 4K video).
            if let codecContext, codecContext.pointee.width > 0, codecContext.pointee.height > 0 {
                part.canvasSize = CGSize(width: Int(codecContext.pointee.width), height: Int(codecContext.pointee.height))
            }
            parts.append(part)
        }
        if let attributedString {
            parts.append(SubtitlePart(0, 0, attributedString: attributedString))
        }
        return parts
    }
}
