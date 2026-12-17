import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

struct MessageTests {
    @Test(arguments: [
        ("PENDING", Message.Delivery.pending),
        ("COMPLETE", .delivered),
        ("FAILED", .failed),
    ])
    func deliveryMapsKnownStatuses(status: String, delivery: Message.Delivery) {
        #expect(Message.fixture(status: status).delivery == delivery)
    }

    @Test func deliveryIsNilForUnknownOrMissingStatus() {
        #expect(Message.fixture(status: nil).delivery == nil)
        #expect(Message.fixture(status: "complete").delivery == nil)
        #expect(Message.fixture(status: "SOMETHING").delivery == nil)
    }

    @Test func senderInfoDecodesTheCoreJSON() throws {
        let message = Message.fixture(sender: #"{"pubkey":"02ab","alias":"Ann","photo_url":"https://x/p.png","extra":1}"#)
        let info = try #require(message.senderInfo)
        #expect(info.pubkey == "02ab")
        #expect(info.alias == "Ann")
        #expect(info.photoURL == "https://x/p.png")
    }

    @Test(arguments: ["photo_url", "photoUrl", "sender_pic", "senderPic"])
    func senderInfoReadsThePhotoUnderItsAliases(key: String) throws {
        let json = #"{"pubkey":"02ab","alias":"Ann","\#(key)":"memes.sphinx.chat/public/abc"}"#
        let info = try #require(Message.fixture(sender: json).senderInfo)
        #expect(info.photoURL == "https://memes.sphinx.chat/public/abc")
    }

    @Test func senderInfoSurvivesOddlyTypedFields() throws {
        let json = #"{"pubkey":"02ab","alias":"Ann","role":"0","host":5,"photo_url":"http://x.io/p.png"}"#
        let info = try #require(Message.fixture(sender: json).senderInfo)
        #expect(info.alias == "Ann")
        #expect(info.role == 0)
        #expect(info.host == nil)
        #expect(info.photoURL == "https://x.io/p.png")
    }

    @Test(arguments: ["memes.sphinx.chat/public/abc", "http://memes.sphinx.chat/public/abc"])
    func tribeMessageSenderPhotoIsNormalised(photo: String) {
        let message = Message.fixture(chat: "tribe", sender: sender("02ab", alias: "Ann", photo: photo))
        #expect(message.senderPhotoURL == "https://memes.sphinx.chat/public/abc")
        #expect(message.senderDetails.photoURL == "https://memes.sphinx.chat/public/abc")
        #expect(message.senderDetails.alias == "Ann")
    }

    @Test func senderInfoToleratesMissingOptionalFields() throws {
        let info = try #require(Message.fixture(sender: #"{"pubkey":"02ab"}"#).senderInfo)
        #expect(info.alias == nil)
        #expect(info.photoURL == nil)
    }

    @Test func senderInfoIsNilForBadOrMissingJSON() {
        #expect(Message.fixture(sender: nil).senderInfo == nil)
        #expect(Message.fixture(sender: "not json").senderInfo == nil)
        #expect(Message.fixture(sender: #"{"alias":"no pubkey"}"#).senderInfo == nil)
    }

    @Test func bodyContent() {
        #expect(BodyFields.decode(#"{"content":"hello","amount":0}"#)?.content == "hello")
        #expect(BodyFields.decode(#"{"amount":0}"#)?.content == nil)
        #expect(BodyFields.decode("plain text") == nil)
        #expect(BodyFields.decode(nil) == nil)
    }

    @Test func blankIsATextOrCallWithNoWords() {
        #expect(Message.fixture(content: "").isBlank)
        #expect(Message.fixture(content: nil).isBlank)
        #expect(Message.fixture(content: " \n ").isBlank)
        #expect(Message.fixture(content: "\u{200B}\u{FEFF}").isBlank)
        // Ours, unsent: its row offers Retry and Discard.
        #expect(!Message.fixture(fromMe: true, content: "", status: "FAILED").isBlank)
        #expect(!Message.fixture(fromMe: true, content: "", status: "PENDING").isBlank)
        #expect(Message.fixture(fromMe: true, content: "", status: "COMPLETE").isBlank)
        #expect(Message.fixture(type: MessageType.call, content: "").isBlank)
        #expect(!Message.fixture(content: "hi").isBlank)
        // A call Peel cannot join still shows its link as text.
        #expect(!Message.fixture(type: MessageType.call, content: "https://meet.example/x").isBlank)
        // An attachment shows its file, a note and a payment their own lines.
        #expect(!Message.fixture(type: MessageType.attachment, content: "").isBlank)
        #expect(!Message.fixture(type: MessageType.groupJoin, content: "").isBlank)
        #expect(!Message.fixture(type: MessageType.directPayment, content: "").isBlank)
        var deleted = Message.fixture(content: "")
        deleted.deleted = true
        #expect(!deleted.isBlank)
    }

    /// The Mac app's `isBoostActionAllowed`: someone else's message with a
    /// uuid, not a payment, a request or a call.
    @Test func someoneElsesTextOrAttachmentIsBoostable() {
        #expect(Message.fixture().isBoostable)
        #expect(Message.fixture(type: MessageType.attachment, content: "").isBoostable)
        #expect(Message.fixture(type: MessageType.attachment, content: "look").isBoostable)
        // Only words that start with the link: the Mac app's rule.
        #expect(Message.fixture(content: "see https://x.example/sphinx.call.1").isBoostable)
        #expect(!Message.fixture(fromMe: true).isBoostable)
        #expect(!Message.fixture(type: MessageType.attachment, fromMe: true).isBoostable)
        #expect(!Message.fixture(uuid: nil).isBoostable)
        #expect(!Message.fixture(uuid: "").isBoostable)
        var deleted = Message.fixture(type: MessageType.attachment)
        deleted.deleted = true
        #expect(!deleted.isBoostable)
        for type in [MessageType.directPayment, MessageType.invoice, MessageType.call, MessageType.boost,
                     MessageType.groupJoin, MessageType.memberRequest] {
            #expect(!Message.fixture(type: type).isBoostable, "type \(type)")
        }
        // Words that are a call link, on any host, are a call to the Mac app,
        // an attachment's caption too.
        #expect(!Message.fixture(type: MessageType.attachment, content: "https://x.example/sphinx.call.1").isBoostable)
        #expect(!Message.fixture(content: " https://chat.sphinx.chat/rooms/sphinx.call.1 ").isBoostable)
        #expect(!Message.fixture(content: "HTTPS://jitsi.sphinx.chat/sphinx.call.781603422").isBoostable)
    }

    @Test func millisecondDates() {
        let date = Date(millisecondsSince1970: 1_700_000_000_123)
        #expect(date == Date(timeIntervalSince1970: 1_700_000_000.123))
        #expect(date.millisecondsSince1970 == 1_700_000_000_123)
        #expect(Message.fixture(timestamp: nil).date == Date(timeIntervalSince1970: 0))
    }

    @Test func threadReplyPreviewShowsFullText() {
        #expect(Message.fixture(content: "hello **there**").threadReplyPreview == "hello there")
        let long = Message.fixture(content: String(repeating: "a", count: 300)).threadReplyPreview
        #expect(long == String(repeating: "a", count: 300))
        #expect(!long.hasSuffix("…"))
        #expect(Message.fixture(content: String(repeating: "a", count: 120)).threadReplyPreview.count == 120)
    }

    @Test func threadReplyPreviewNamesWhatHasNoWords() {
        #expect(Message.fixture(type: MessageType.directPayment, content: nil).threadReplyPreview == "Payment")
        #expect(Message.fixture(type: MessageType.boost, content: nil).threadReplyPreview == "Payment")
        #expect(Message.fixture(type: MessageType.invoice, content: nil).threadReplyPreview == "Payment request")
        var photo = Message.fixture(type: MessageType.attachment, content: nil)
        photo.mediaType = "image/png"
        #expect(photo.threadReplyPreview == "Photo")
        photo.mediaType = "video/mp4"
        #expect(photo.threadReplyPreview == "Video")
        photo.mediaType = "audio/mpeg"
        #expect(photo.threadReplyPreview == "Voice message")
        photo.mediaType = "application/zip"
        #expect(photo.threadReplyPreview == "File")
        var gone = Message.fixture(content: "x")
        gone.deleted = true
        #expect(gone.threadReplyPreview == "Message deleted")
    }

    /// Any delivered user message (text, attachments of every kind, GIFs, calls)
    /// can be pinned; deleted, undelivered own, and non-user messages cannot.
    @Test func anyDeliveredUserMessageIsPinnable() {
        #expect(Message.fixture(type: MessageType.text).isPinnable)
        #expect(Message.fixture(type: MessageType.attachment, content: nil).isPinnable)
        var pdf = Message.fixture(type: MessageType.attachment, content: nil)
        pdf.mediaType = "application/pdf"
        pdf.fileName = "guide.pdf"
        #expect(pdf.isPinnable)
        var audio = Message.fixture(type: MessageType.attachment, content: nil)
        audio.mediaType = "audio/wav"
        #expect(audio.isPinnable)
        var video = Message.fixture(type: MessageType.attachment, content: nil)
        video.mediaType = "video/mp4"
        #expect(video.isPinnable)
        #expect(Message.fixture(type: MessageType.call, content: "https://meet.example/sphinx.call.1").isPinnable)
        // Own messages must be delivered by the tribe first.
        #expect(Message.fixture(type: MessageType.attachment, fromMe: true, status: "COMPLETE").isPinnable)
        #expect(!Message.fixture(type: MessageType.text, fromMe: true, status: "PENDING").isPinnable)
        #expect(!Message.fixture(type: MessageType.attachment, fromMe: true, status: "FAILED").isPinnable)
        #expect(!Message.fixture(type: MessageType.text, fromMe: true, status: nil).isPinnable)
        // Missing/empty uuid and deleted messages are never pinnable.
        #expect(!Message.fixture(uuid: nil).isPinnable)
        #expect(!Message.fixture(uuid: "").isPinnable)
        var deleted = Message.fixture(type: MessageType.attachment)
        deleted.deleted = true
        #expect(!deleted.isPinnable)
        // Membership notes, payments, boosts and requests are never pinnable.
        for type in [MessageType.groupJoin, MessageType.groupLeave, MessageType.groupKick,
                     MessageType.memberRequest, MessageType.memberApprove, MessageType.memberReject,
                     MessageType.tribeDelete, MessageType.directPayment, MessageType.boost,
                     MessageType.invoice, MessageType.tribeRecord] {
            #expect(!Message.fixture(type: type).isPinnable, "type \(type)")
        }
    }

    @Test func previewCoversEveryPinnableMessageType() {
        #expect(Message.fixture(type: MessageType.text, content: "Read **this**").preview == "Read this")
        var image = Message.fixture(type: MessageType.attachment, content: nil)
        image.mediaType = "image/png"
        #expect(image.preview == "Image")
        var video = Message.fixture(type: MessageType.attachment, content: nil)
        video.mediaType = "video/mp4"
        #expect(video.preview == "Video")
        var audio = Message.fixture(type: MessageType.attachment, content: nil)
        audio.mediaType = "audio/wav"
        #expect(audio.preview == "Audio")
        var pdf = Message.fixture(type: MessageType.attachment, content: nil)
        pdf.mediaType = "application/pdf"
        pdf.fileName = "handbook.pdf"
        #expect(pdf.preview == "File: handbook.pdf")
        #expect(Message.fixture(type: MessageType.call, content: nil).preview == "Call")
        #expect(Message.fixture(type: MessageType.call, content: "   ").preview == "Call")
        var gone = Message.fixture(type: MessageType.attachment, content: "handbook")
        gone.deleted = true
        #expect(gone.preview == "Message deleted")
    }
}
