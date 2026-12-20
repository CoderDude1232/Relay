//
//  ReportContent.swift
//  Relay
//
//  What a report forwards when the reporter includes recent messages: the
//  last ten messages the reported account sent in the 1:1 chat, and their
//  attachments. Each attachment is described (type, size, SHA-256 and MD5
//  of the original file, and a PDQ perceptual hash of a photo, which the
//  relay checks against known child abuse and terrorist material); a copy
//  goes too unless it's a child-safety report, with
//  photos shrunk and a video's first frame standing in for the video.
//

import AVFoundation
import CryptoKit
import Foundation
import RelayKit
import SecureStorage
import UIKit

extension MessagingService {
    /// Copies sent with one report: each at most 2 MiB, 4 MiB in all.
    private static let reportFileLimit = 2 << 20
    private static let reportFilesLimit = 4 << 20

    /// The newest incoming messages from `account` in the 1:1 chat, oldest
    /// first, with their attachments. Skips unsent tombstones, internal
    /// control payloads (`__relay_…`), stickers and Relay's own lines in the
    /// chat (call records, notices), so a run of calls can't push real
    /// messages out of the report.
    func recentIncomingReportContent(
        from account: String, limit: Int = 10, includeFiles: Bool
    ) async -> ([String], [RelayAPIClient.ReportAttachment]) {
        guard let conversation = conversations.first(where: { $0.peerAccount == account && $0.groupId == nil }),
              let all = try? allMessages(in: conversation.id) else { return ([], []) }
        let picked = all.filter { message in
            let body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
            return !message.isOutgoing && !message.isDeleted && message.senderAccount != Self.systemSender
                && !body.hasPrefix("__relay_") && body != Self.stickerMarker
                && (!body.isEmpty || !message.attachments.isEmpty)
        }.suffix(limit)

        var texts: [String] = []
        var attachments: [RelayAPIClient.ReportAttachment] = []
        var filesBytes = 0
        for message in picked {
            let index = texts.count
            texts.append(String(Self.reportText(message).prefix(4000)))
            for attachment in message.attachments where attachments.count < 10 {
                if !attachment.isDownloaded { await downloadAttachment(attachment, in: conversation.id) }
                let plaintext = attachmentPlaintext(attachment)
                var contentType = attachment.contentType.lowercased()
                var filename = attachment.filename
                var copy: Data?
                if includeFiles, let plaintext {
                    (copy, contentType, filename) = await Self.reportCopy(of: plaintext, attachment: attachment)
                    if let data = copy, data.count > Self.reportFileLimit || filesBytes + data.count > Self.reportFilesLimit {
                        copy = nil
                        contentType = attachment.contentType.lowercased()
                        filename = attachment.filename
                    }
                    filesBytes += copy?.count ?? 0
                }
                let pdq = await Self.reportPDQ(plaintext, attachment: attachment)
                attachments.append(RelayAPIClient.ReportAttachment(
                    message: index,
                    contentType: Self.validContentType(contentType),
                    size: attachment.size,
                    sha256: plaintext.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
                    md5: plaintext.map { Insecure.MD5.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
                    pdq: pdq?.hex,
                    pdqCrops: pdq.flatMap { $0.crops.isEmpty ? nil : $0.crops },
                    filename: filename.map { String($0.prefix(255)) },
                    data: copy))
            }
        }
        return (texts, attachments)
    }

    /// A photo's PDQ hash and its centre crops' hashes, off the main actor;
    /// nil for other files and for near-blank images whose hash would match
    /// too much.
    private static func reportPDQ(_ plaintext: Data?, attachment: StoredAttachment) async -> (hex: String, crops: [String])? {
        guard let plaintext, attachment.isImage else { return nil }
        return await Task.detached(priority: .userInitiated) {
            PDQHash.hashWithCrops(imageData: plaintext)
        }.value
    }

    /// The message as the report shows it: its text, or what it holds.
    private static func reportText(_ message: StoredMessage) -> String {
        var body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        var label = ""
        if body.hasPrefix(viewOncePrefix) {
            body = String(body.dropFirst(viewOncePrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            label = "(view-once) "
        }
        if body.isEmpty, let first = message.attachments.first {
            let kind = first.isImage ? "photo" : first.isVideo ? "video" : first.isAudio ? "voice message" : "file"
            return label + "(\(kind)\(message.attachments.count > 1 ? " and \(message.attachments.count - 1) more" : ""))"
        }
        return label + body
    }

    /// What's sent of an attachment: a shrunk JPEG of a photo, a video's
    /// first frame, or the file itself.
    private static func reportCopy(
        of plaintext: Data, attachment: StoredAttachment
    ) async -> (Data?, String, String?) {
        if attachment.isImage, let image = UIImage(data: plaintext) {
            return (shrunkJPEG(image), "image/jpeg", attachment.filename)
        }
        if attachment.isVideo {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            defer { try? FileManager.default.removeItem(at: url) }
            guard (try? plaintext.write(to: url, options: .completeFileProtection)) != nil else {
                return (nil, attachment.contentType, attachment.filename)
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1600, height: 1600)
            if let (frame, _) = try? await generator.image(at: .zero) {
                return (shrunkJPEG(UIImage(cgImage: frame)), "image/jpeg", "First frame of a video")
            }
            return (nil, attachment.contentType, attachment.filename)
        }
        return (plaintext, attachment.contentType, attachment.filename)
    }

    private static func shrunkJPEG(_ image: UIImage) -> Data? {
        let longest = max(image.size.width, image.size.height)
        let scale = longest > 1600 ? 1600 / longest : 1
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: 0.7)
    }

    /// The relay accepts a plain "type/subtype".
    private static func validContentType(_ type: String) -> String {
        let pattern = #"^[a-z0-9][a-z0-9.+-]{0,40}/[a-z0-9][a-z0-9.+-]{0,60}$"#
        return type.range(of: pattern, options: .regularExpression) != nil ? type : "application/octet-stream"
    }
}
