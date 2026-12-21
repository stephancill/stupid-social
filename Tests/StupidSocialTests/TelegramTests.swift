import Foundation
@testable import StupidSocialCore
import StupidSocialPush
import UIKit
import XCTest

/// Vectors come from `scripts/telegram-client.py`, whose handshake and calls are checked against Telegram.
final class TelegramTests: XCTestCase {
    // MARK: Crypto

    func testIGEMatchesProbe() {
        let key = Data(hex: "a819408ce5010ca2e09ef59ac3d89f5ff8595d02b524e61bf8afa894a95d594f")
        let iv = Data(hex: "36710664d61b9295e5425ff00d65fbfa9071f3626c27b24f1189c014a6f531f5")
        let plain = Data(hex: "c198671ca5cdebca0e40db1f542340d4643a1fd2e1b99cc96451061d51fe0f3f42ef22f3a614ee7ee8066f001fd3a0d98569454f7915a771a3d08e0a8ea2ebf9")
        let cipher = Data(hex: "500a396e8cfd484d1b5d826095ed118bb080440757a73bb450f49e55bc0776acea7529eddd3789fd644604aacda2dbafbb5c5b88b5afae95a542e09eb79bd67b")
        XCTAssertEqual(TelegramCrypto.ige(plain, key: key, iv: iv, encrypt: true), cipher)
        XCTAssertEqual(TelegramCrypto.ige(cipher, key: key, iv: iv, encrypt: false), plain)
    }

    func testModularPowerMatchesProbe() {
        let base = BigUInt(bytes: Data(hex: "1d51f70f74c2566d8c1492f33d2b231f912e60c8935ed1309b0f223313865795c2d0da0251f952aa0a61276406d4a48ae94fd7eca84c0fddf94c89471790708cf80f514a2af03e24e1d757c6affdadd104f02e45aab583beac2c783810fa6e9833feb24d41c2abce69d6f0a2b032990c01a5f6fd9cfc469f39b1dbf526ec13be3422dac53a049e6f9983edca909d2ea76b9c8b416cc9e5649aff5f0485dd895d162b09dca80355fe965f1bdc82081dd43fb9d017ed92626f12f15ee05adaa9f0f20427b7be0001ad"))
        let exponent = BigUInt(bytes: Data(hex: "c6dfc9d7201815ff2c9437197c550a6c993793dad602ca67094cc648ef103e543c907cae300581207f0af176bb5ddcd0fafa9e0794090153df83d61b33efaed7c93b800807f4d75fe17e8b6fad23d54869e2f1735fe80a15b88a2e9400baa72244c69cd0a9c4b82ce3d68700227afd8e7d95bc2153556fe93e23104422d73e37b7953d9cbb49370a05b31a933e87b3cb09722ff2b2e1a9f802a7a876da776e221affa3cc88cc5f0e47344b7fc6affccff15f820dbe7ea2ca1db7ae482d04854b3b465a45e712273f8ef41dec434a80c1d5f76f3fd532b4ad4663dfb22d7052f694d409883b6453f459b655307810876baca4f86f7cb133755ca45e30d9585953"))
        let expected = Data(hex: "890d916b0703c36a14058a75e1d63c16d916d9bb486e27c4dfcb844119bef08224bd507efdca0a57cff26e6fb3a8cf143653ea01a687a4f90897f75535e72b4db96dcd5c4bbb73c37af9521a590fcc4f7466392fc847b00050ed39764096ffd008095f7a044ef789ce6f54c17449a6212637698e6ba97d168bb889d426fc88463bfef27e7ae6d5758a602ce9246a9e07a3749322c036aad9dce5525d2e6dd9735a9643eefc1de8c1a6347086e6698877d6fd7fe8be118e1eefd587c2fcfc86a8c5189c2938fc6ed52ce3e6f7d6915cdb7fd4a18fa15c59f88bb474ee24c033e021484431eed6034fb306733fd687e4a1d1de9ef10e485a856a52c1a3ce32132f")
        XCTAssertEqual(Montgomery(modulus: TelegramCrypto.dhPrime).power(base, exponent).bytes(length: 256), expected)
    }

    func testBigUIntArithmetic() {
        let a = BigUInt(bytes: Data(hex: "ffffffffffffffffffffffffffffffff"))
        let b = BigUInt(1)
        XCTAssertEqual((a + b).bytes(), Data(hex: "0100000000000000000000000000000000"))
        XCTAssertEqual(a + b - b, a)
        XCTAssertEqual((a * a).bytes(), Data(hex: "fffffffffffffffffffffffffffffffe00000000000000000000000000000001"))
        XCTAssertEqual(BigUInt(bytes: Data([0, 0, 5])).bytes(length: 4), Data([0, 0, 0, 5]))
    }

    func testSRPMatchesProbe() throws {
        let check = try TelegramCrypto.srp(
            password: "hunter2",
            salt1: Data(hex: "c4fa968a1f153361523d4a5b24ccbfc65747789d765326faddecfcc0ac5881c6d109b006e6d7f49e"),
            salt2: Data(hex: "47edb4d13b026f76a1310c950012810e"),
            g: 3,
            p: TelegramCrypto.dhPrime.bytes(length: 256),
            srpB: Data(hex: "780d5118a8d157b6f3f5c0e462d69ff82531799e7f323593e65e7af17cf55db6f29f3beb6827bd949ea89039aa6c4def1bdf945c62bb07e5bc3b2baca902e1e74c3270d386d5f57c5d7bbe3be45289bdda0b4ac2e3a5183cf62aaee42f2e1bd575511fa776717ba8ada3a291fd281f0578db8687acf92e94ae85e39a1824ce6b626520c960c0bd0a7aba307a9f1b841cf8d9f320697a450960826ebf34ece5f826b7f58fd068c2fa63340fa690a59804dfc6458479fbb8e5e48f703da657513744d9a87784a8101dc997b638c9259a6ab21383d8bdae3a0010ad7e3a53170cfe39a64fffdbc1dae17400e620bb754f799ec557ab813176c70f8ce6e9e5e03f"),
            secret: Data(hex: "97699b7cc0a0ed83b78b2002f0e57046ee561be6942bec256fe201abba552a9e5b11618c2e44027877d0cd0921ed166b9f176f50587fc91e7534dd2946db77d635224d0d3465d74e855f8d69a136e79c744ea35a675d3393360a327cbf6359a2e0d9ac7d3719d04d3d68bc463498b0889723c4e70c3549d43681dd8996b7177ffe2d033fef7942ed06d418992d35ca98feb53943d452f5994f96934d754e15cb19aa8a9a65d501367caed454cfe1c6fce944dc26df6b20f6fdbec80fd747312d9557483ec0b5979e7f07ff55f2bde181e6fa60473cb322bf429a444080660b845c5b5202833fb1b8653184f73b2b4e40ac7b7e6ebab843a157c9bf992755be42"),
        )
        XCTAssertEqual(check.a, Data(hex: "3df49fef9a6b9c1709558b7bcc34740ccbd62610aa2a9f8fe774a88bda9aa45a9ea07d509bdb98ddb0b4163256d5def389c5444d0dc755284e38646322f759640b636415660da9bb098b21ccd548c6b4eef44140c1897c40f728698e655b3f44915e1f48dff31b6c8fb43c4a537f4628a43e52ed6b42ab4ae420e44b1ddabf6055a18125c6ca47e049824e89f093026d65a72ebe2f04b81ead0f0bd3ef51727895903dff263c1b37843c50a222a9af973159a7918836a1a4300597bfa2c380bd41976d70a65a1df1c0974af7e194814239a3d7623947c17344efec1011da5656e4b1e80a4d024807a6fd6c08a885bd5aa0ea817f2b6fbf8326b77195b9111fa9"))
        XCTAssertEqual(check.m1, Data(hex: "1ad01014368e20a2ce6e7b12f9ddb0eba3a352b05d86b320ed9c6c9b1d26e553"))
    }

    /// Service messages name their people from the response's users, as Telegram words them.
    func testServiceMessagesNameTheirUsers() {
        func service(_ action: TLObject, from: Int64) -> String {
            TelegramClient.message(
                TLObject("messageService", ["id": .int(12), "date": .int(0), "from_id": .object(TLObject("peerUser", ["user_id": .long(from)])), "action": .object(action)]),
                selfId: 1,
                names: [1: "Stephan", 2: "Aho", 3: "Mat"],
            ).text
        }
        XCTAssertEqual(service(TLObject("messageActionChatJoinedByLink", ["inviter_id": .long(1)]), from: 2), "Aho joined the group via invite link")
        XCTAssertEqual(service(TLObject("messageActionChatAddUser", ["users": .vector([.long(2)])]), from: 2), "Aho joined the group")
        XCTAssertEqual(service(TLObject("messageActionChatAddUser", ["users": .vector([.long(2), .long(3)])]), from: 1), "You added Aho and Mat")
        XCTAssertEqual(service(TLObject("messageActionChatDeleteUser", ["user_id": .long(3)]), from: 3), "Mat left the group")
        XCTAssertEqual(service(TLObject("messageActionChatDeleteUser", ["user_id": .long(3)]), from: 2), "Aho removed Mat")
        XCTAssertEqual(service(TLObject("messageActionPinMessage"), from: 9), "Someone pinned a message")
    }

    func testFactorizesPQ() {
        let (p, q) = TelegramCrypto.factorize(0x17ED_4894_1A08_F981)
        XCTAssertEqual(p, 0x494C_553B)
        XCTAssertEqual(q, 0x5391_1073)
    }

    // MARK: TL

    func testEncodesMethodLikeProbe() throws {
        var writer = TLWriter()
        try writer.object(TLObject("messages.sendMessage", [
            "peer": .object(TLObject("inputPeerUser", ["user_id": .long(123_456_789_012), "access_hash": .long(-987_654_321)])),
            "message": .string("héllo"),
            "random_id": .long(42),
            "reply_to": .object(TLObject("inputReplyToMessage", ["reply_to_msg_id": .int(7)])),
            "silent": .bool(true),
        ]))
        XCTAssertEqual(writer.data, Data(hex: "5ad15c54210000004ca5e8dd141a99be1c0000004f9721c5ffffffffc2b7d43b00000000070000000668c3a96c6c6f002a00000000000000"))
    }

    func testRoundTripsFlagsAndVectors() throws {
        let object = TLObject("messages.sendMessage", [
            "peer": .object(TLObject("inputPeerSelf")),
            "message": .string(String(repeating: "x", count: 300)),
            "random_id": .long(-1),
            "entities": .vector([.object(TLObject("messageEntityBold", ["offset": .int(0), "length": .int(3)]))]),
        ])
        var writer = TLWriter()
        try writer.object(object)
        var reader = TLReader(writer.data)
        let decoded = try reader.value(.boxed("Object")).object
        XCTAssertEqual(decoded, object)
        XCTAssertEqual(reader.remaining, 0)
    }

    func testDecodesGzipPackedResult() throws {
        let gzip = Data(hex: "1f8b08000000000002ff2b49cd494d2f4acc2d19a4340054e342d8a0000000")
        XCTAssertEqual(try TLReader.gunzip(gzip), Data(String(repeating: "telegram", count: 20).utf8))
    }

    func testSchemaHasLayerAndMethods() throws {
        let schema = TLSchema.shared
        XCTAssertGreaterThan(schema.layer, 200)
        XCTAssertEqual(try schema.resultType(of: TLObject("invokeWithLayer", ["query": .object(TLObject("help.getConfig"))])), .boxed("Config"))
        XCTAssertEqual(try schema.resultType(of: TLObject("messages.getHistory")), .boxed("messages.Messages"))
    }

    // MARK: Messages

    /// `messageFwdHeader` as forwards carry it (probe `forwards`, observed 2026-11-07): a channel or user in
    /// `from_id`, named from the same response, else only `from_name` from someone who hides their account.
    func testForwardHeadersNameWhereTheyCameFrom() {
        func forwarded(_ header: [String: TLValue]) -> TelegramMessage {
            TelegramClient.message(TLObject("message", [
                "id": .int(8), "date": .int(0), "message": .string("hi"),
                "peer_id": .object(TLObject("peerUser", ["user_id": .long(9)])),
                "fwd_from": .object(TLObject("messageFwdHeader", header.merging(["date": .int(0)]) { $1 })),
            ]), names: [77: "News", 3: "Ada"])
        }
        XCTAssertEqual(forwarded(["from_id": .object(TLObject("peerChannel", ["channel_id": .long(77)])), "channel_post": .int(5)]).forward, TelegramForward(fromId: 77, name: "News"))
        XCTAssertEqual(forwarded(["from_id": .object(TLObject("peerUser", ["user_id": .long(3)]))]).forward, TelegramForward(fromId: 3, name: "Ada"))
        XCTAssertEqual(forwarded(["from_name": .string("Hidden")]).forward, TelegramForward(fromId: nil, name: "Hidden"))
        XCTAssertNil(TelegramClient.message(TLObject("message", ["id": .int(9), "date": .int(0), "message": .string("plain")])).forward)
    }

    func testPreviewsMediaAndService() {
        let voice = TelegramClient.message(TLObject("message", [
            "id": .int(5), "date": .int(1_700_000_000), "message": .string(""), "out": .bool(true),
            "peer_id": .object(TLObject("peerUser", ["user_id": .long(9)])),
            "media": .object(TLObject("messageMediaDocument", ["document": .object(TLObject("document", [
                "attributes": .vector([.object(TLObject("documentAttributeAudio", ["voice": .bool(true), "duration": .int(3)]))]),
            ]))])),
        ]))
        XCTAssertEqual(voice.text, "Voice message")
        XCTAssertTrue(voice.isOutgoing)
        XCTAssertEqual(voice.senderId, 9)

        let caption = TelegramClient.message(TLObject("message", [
            "id": .int(6), "date": .int(0), "message": .string("look"),
            "from_id": .object(TLObject("peerUser", ["user_id": .long(3)])),
            "peer_id": .object(TLObject("peerChat", ["chat_id": .long(4)])),
            "media": .object(TLObject("messageMediaPhoto")),
            "reply_to": .object(TLObject("messageReplyHeader", ["reply_to_msg_id": .int(2)])),
        ]))
        XCTAssertEqual(caption.text, "Photo · look")
        XCTAssertEqual(caption.senderId, 3)
        XCTAssertEqual(caption.replyToId, 2)

        let service = TelegramClient.message(TLObject("messageService", [
            "id": .int(7), "date": .int(0), "peer_id": .object(TLObject("peerChat", ["chat_id": .long(4)])),
            "action": .object(TLObject("messageActionChatEditTitle", ["title": .string("Friends")])),
        ]))
        XCTAssertTrue(service.isService)
        // Without a sender, the actor is "Someone", as in Telegram.
        XCTAssertEqual(service.text, "Someone changed the group name to “Friends”")
    }

    /// The inline keyboard of a bot's message, as in the probe's `buttons`.
    func testInlineKeyboardParses() {
        func button(_ name: String, _ fields: [String: TLValue]) -> TLValue {
            .object(TLObject(name, ["text": .string(name)].merging(fields) { _, new in new }))
        }
        func message(_ markup: TLObject?) -> TelegramMessage {
            var fields: [String: TLValue] = ["id": .int(5), "date": .int(0), "message": .string("prices"), "peer_id": .object(TLObject("peerChat", ["chat_id": .long(4)]))]
            fields["reply_markup"] = markup.map { .object($0) }
            return TelegramClient.message(TLObject("message", fields))
        }
        let markup = TLObject("replyInlineMarkup", ["rows": .vector([
            .object(TLObject("keyboardButtonRow", ["buttons": .vector([
                button("keyboardButtonCallback", ["data": .bytes(Data("p".utf8))]),
                button("keyboardButtonUrl", ["url": .string("https://example.com")]),
            ])])),
            .object(TLObject("keyboardButtonRow", ["buttons": .vector([
                button("keyboardButtonCopy", ["copy_text": .string("code")]),
                button("keyboardButtonCallback", ["data": .bytes(Data()), "requires_password": .bool(true)]),
                button("keyboardButtonWebView", ["url": .string("https://example.com/app")]),
            ])])),
            .object(TLObject("keyboardButtonRow", ["buttons": .vector([])])),
        ])])
        XCTAssertEqual(message(markup).buttons, [
            [.init(text: "keyboardButtonCallback", kind: .callback(Data("p".utf8))), .init(text: "keyboardButtonUrl", kind: .url("https://example.com"))],
            [.init(text: "keyboardButtonCopy", kind: .copy("code")), .init(text: "keyboardButtonCallback", kind: .unsupported), .init(text: "keyboardButtonWebView", kind: .unsupported)],
        ])
        XCTAssertNil(message(TLObject("replyKeyboardMarkup", ["rows": .vector([])])).buttons, "a custom keyboard isn't on the message")
        XCTAssertNil(message(nil).buttons)
    }

    func testEditsAndWhatAnEditKeepsParse() {
        func message(_ fields: [String: TLValue]) -> TelegramMessage {
            TelegramClient.message(TLObject("message", [
                "id": .int(5), "date": .int(0), "message": .string("hi @ada https://example.com"), "out": .bool(true),
                "peer_id": .object(TLObject("peerUser", ["user_id": .long(9)])),
            ].merging(fields) { _, new in new }))
        }
        func entity(_ name: String) -> TLValue {
            .object(TLObject(name, ["offset": .int(0), "length": .int(2), "user_id": .long(3)]))
        }
        let edited = message(["edit_date": .int(1_700_000_000), "entities": .vector([entity("messageEntityMention"), entity("messageEntityUrl"), entity("messageEntityMentionName")])])
        XCTAssertEqual(edited.editDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(edited.isEditable, true, "Telegram marks these again, and name mentions are sent again")
        XCTAssertNil(message(["edit_date": .int(1), "edit_hide": .bool(true)]).editDate)
        XCTAssertEqual(message(["entities": .vector([entity("messageEntityBold")])]).isEditable, false, "an edit would drop the bold")
        XCTAssertEqual(message(["fwd_from": .object(TLObject("messageFwdHeader"))]).isEditable, false)
        XCTAssertEqual(message(["media": .object(TLObject("messageMediaPhoto"))]).isEditable, true, "captions can be edited")
        let sticker = TLObject("messageMediaDocument", ["document": .object(TLObject("document", [
            "attributes": .vector([.object(TLObject("documentAttributeSticker"))]),
        ]))])
        XCTAssertEqual(message(["media": .object(sticker)]).isEditable, false)
        XCTAssertEqual(message(["media": .object(TLObject("messageMediaPoll"))]).isEditable, false)
    }

    func testMediaURLRoundTripsItsLocation() throws {
        let location = TLObject("inputPhotoFileLocation", [
            "id": .long(42), "access_hash": .long(-7), "file_reference": .bytes(Data([1, 2, 3, 255])), "thumb_size": .string("y"),
        ])
        let url = try XCTUnwrap(TelegramMediaURL.make(key: "photo-42-y", dc: 4, location: location))
        XCTAssertEqual(url.scheme, "tgfile")
        let parsed = try XCTUnwrap(TelegramMediaURL.parse(url))
        XCTAssertEqual(parsed.key, "photo-42-y")
        XCTAssertEqual(parsed.dc, 4)
        XCTAssertEqual(parsed.location, location)
    }

    /// Size shapes from a Saved Messages photo read with the probe.
    func testPicksLargestPhotoSizeWithinLimit() {
        let sizes = [
            TLObject("photoStrippedSize", ["type": .string("i"), "bytes": .bytes(Data())]),
            TLObject("photoSize", ["type": .string("m"), "w": .int(148), "h": .int(320), "size": .int(1)]),
            TLObject("photoSize", ["type": .string("y"), "w": .int(590), "h": .int(1280), "size": .int(1)]),
            TLObject("photoSizeProgressive", ["type": .string("w"), "w": .int(1179), "h": .int(2556), "sizes": .vector([])]),
        ]
        XCTAssertEqual(TelegramMediaParser.bestSize(sizes)?.type, "y")
        XCTAssertEqual(TelegramMediaParser.bestSize(sizes, maxSide: 100)?.type, "m")
    }

    func testParsesReactions() {
        let message = TLObject("message", ["reactions": .object(TLObject("messageReactions", [
            "results": .vector([
                .object(TLObject("reactionCount", ["reaction": .object(TLObject("reactionEmoji", ["emoticon": .string("👍")])), "count": .int(3), "chosen_order": .int(0)])),
                .object(TLObject("reactionCount", ["reaction": .object(TLObject("reactionCustomEmoji", ["document_id": .long(1)])), "count": .int(1)])),
                .object(TLObject("reactionCount", ["reaction": .object(TLObject("reactionPaid")), "count": .int(5)])),
            ]),
        ]))])
        let parsed = TelegramMediaParser.reactions(of: message)
        XCTAssertEqual(parsed.totals, [
            TelegramReaction(emoji: "👍", count: 3, isMine: true),
            TelegramReaction(emoji: ":1:", count: 1, isMine: false),
            TelegramReaction(emoji: "⭐️", count: 5, isMine: false),
        ])
        XCTAssertEqual(TelegramCustomEmoji.documentId(fromKey: ":1:"), 1)
        XCTAssertNil(TelegramCustomEmoji.documentId(fromKey: "👍"))
    }

    private func document(id: Int64, mime: String, size: Int64, attributes: [TLObject]) -> TLObject {
        TLObject("messageMediaDocument", ["document": .object(TLObject("document", [
            "id": .long(id), "access_hash": .long(7), "file_reference": .bytes(Data([1])), "dc_id": .int(4),
            "mime_type": .string(mime), "size": .long(size), "attributes": .vector(attributes.map { .object($0) }),
        ]))])
    }

    /// Attribute shapes from stickers the probe listed (`stickers`): TGS, WebM and WebP, 512×512.
    func testStickersLoadWholeInTheirFormat() throws {
        func sticker(_ mime: String, _ size: TLObject) -> TLObject {
            document(id: 9, mime: mime, size: 34792, attributes: [
                TLObject("documentAttributeSticker", ["alt": .string("😘"), "stickerset": .object(TLObject("inputStickerSetEmpty"))]),
                size,
            ])
        }
        let imageSize = TLObject("documentAttributeImageSize", ["w": .int(512), "h": .int(512)])
        let animated = TelegramMediaParser.content(of: sticker("application/x-tgsticker", imageSize))
        XCTAssertEqual(animated.label, "😘 Sticker")
        guard case let .sticker(tgs) = try XCTUnwrap(animated.embeds.first) else { return XCTFail("\(animated)") }
        XCTAssertEqual(tgs.format, .lottie)
        XCTAssertEqual(tgs.id, "9")
        XCTAssertEqual(tgs.alt, "😘")
        XCTAssertEqual(tgs.aspectRatio, 1)
        XCTAssertEqual(try XCTUnwrap(TelegramMediaURL.parse(tgs.url)).key, "document-9-full")
        let video = TelegramMediaParser.content(of: sticker("video/webm", TLObject("documentAttributeVideo", ["w": .int(512), "h": .int(256), "duration": .double(3)])))
        guard case let .sticker(webm) = try XCTUnwrap(video.embeds.first) else { return XCTFail("\(video)") }
        XCTAssertEqual(webm.format, .video)
        XCTAssertEqual(webm.aspectRatio, 2)
        let still = TelegramMediaParser.content(of: sticker("image/webp", imageSize))
        guard case let .sticker(webp) = try XCTUnwrap(still.embeds.first) else { return XCTFail("\(still)") }
        XCTAssertEqual(webp.format, .image)
        XCTAssertNil(webp.posterURL, "a still needs no poster")
    }

    /// Attribute shapes from a video, a GIF, a voice message and a PDF read with the probe (`history --json`).
    func testVideosVoiceAndFilesLoadWhole() throws {
        let video = TelegramMediaParser.content(of: document(id: 1, mime: "video/mp4", size: 3_417_577, attributes: [
            TLObject("documentAttributeVideo", ["duration": .double(65), "w": .int(1280), "h": .int(720)]),
        ]))
        guard case let .video(url, _, aspect, duration, isGIF) = try XCTUnwrap(video.embeds.first) else { return XCTFail("\(video)") }
        XCTAssertEqual(url.lastPathComponent, "video.mp4")
        XCTAssertEqual(TelegramMediaURL.maxSize(of: url), TelegramMediaURL.maxWholeDownloadSize)
        XCTAssertEqual(try XCTUnwrap(TelegramMediaURL.parse(url)).location["thumb_size"]?.string, "")
        XCTAssertEqual(aspect ?? 0, 16.0 / 9, accuracy: 0.001)
        XCTAssertEqual(duration, "1:05")
        XCTAssertFalse(isGIF)

        let gif = TelegramMediaParser.content(of: document(id: 2, mime: "video/mp4", size: 72727, attributes: [
            TLObject("documentAttributeVideo", ["duration": .double(2), "w": .int(320), "h": .int(320)]),
            TLObject("documentAttributeAnimated"),
            TLObject("documentAttributeFilename", ["file_name": .string("clip.mp4")]),
        ]))
        guard case let .video(gifURL, _, _, nil, true) = try XCTUnwrap(gif.embeds.first) else { return XCTFail("\(gif)") }
        XCTAssertEqual(gifURL.lastPathComponent, "clip.mp4")
        XCTAssertEqual(gif.label, "GIF")

        let voice = TelegramMediaParser.content(of: document(id: 3, mime: "audio/ogg", size: 14440, attributes: [
            TLObject("documentAttributeAudio", ["voice": .bool(true), "duration": .int(4)]),
        ]))
        XCTAssertEqual(voice.embeds.count, 1)
        guard case let .voice(voiceURL, 4, nil) = try XCTUnwrap(voice.embeds.first) else { return XCTFail("\(voice)") }
        XCTAssertEqual(voiceURL.lastPathComponent, "voice.ogg")

        let pdf = TelegramMediaParser.content(of: document(id: 4, mime: "application/pdf", size: 156_547, attributes: [
            TLObject("documentAttributeFilename", ["file_name": .string("deck.pdf")]),
        ]))
        guard case let .file(pdfURL, "deck.pdf", _, nil) = try XCTUnwrap(pdf.embeds.first) else { return XCTFail("\(pdf)") }
        XCTAssertEqual(pdfURL.lastPathComponent, "deck.pdf")

        // Larger than the app downloads: still a card.
        let huge = TelegramMediaParser.content(of: document(id: 5, mime: "video/mp4", size: 900_000_000, attributes: [
            TLObject("documentAttributeVideo", ["duration": .double(600), "w": .int(1920), "h": .int(1080)]),
        ]))
        guard case .card = try XCTUnwrap(huge.embeds.first) else { return XCTFail("\(huge)") }
    }

    /// Link preview shapes from the probe's `webpage-preview` (fxtwitter posts, observed 2026-11-09).
    func testLargeMediaLinkPreviewsCarryTheirMedia() throws {
        func photo(_ id: Int64, _ w: Int32, _ h: Int32) -> TLValue {
            .object(TLObject("photo", [
                "id": .long(id), "access_hash": .long(7), "file_reference": .bytes(Data([1])), "dc_id": .int(4),
                "sizes": .vector([.object(TLObject("photoSize", ["type": .string("y"), "w": .int(w), "h": .int(h), "size": .int(1000)]))]),
            ]))
        }
        func page(_ fields: [String: TLValue]) -> TLObject {
            var page = TLObject("webPage", [
                "url": .string("https://fxtwitter.com/a/status/1"), "site_name": .string("FxTwitter"),
                "title": .string("Ally (@a)"), "description": .string("last hour of the day"),
            ])
            for (key, value) in fields {
                page[key] = value
            }
            return TLObject("messageMediaWebPage", ["webpage": .object(page)])
        }

        // Several photos: the Instant View page's, in page order; the footer after the divider (the author's
        // photo) is left out, and so is the preview's own photo, a collage of them.
        let block = { (id: Int64) in TLValue.object(TLObject("pageBlockPhoto", ["photo_id": .long(id)])) }
        let photos = TelegramMediaParser.content(of: page([
            "has_large_media": .bool(true),
            "photo": photo(1, 944, 1280),
            "cached_page": .object(TLObject("page", [
                "blocks": .vector([block(11), .object(TLObject("pageBlockCollage", ["items": .vector([block(12), block(13)])])), .object(TLObject("pageBlockDivider")), block(14)]),
                "photos": .vector([photo(11, 960, 1280), photo(12, 960, 1280), photo(13, 892, 1280), photo(14, 400, 400)]),
                "documents": .vector([]),
            ])),
        ]))
        guard case let .linkPreview(title, subtitle, link, media) = try XCTUnwrap(photos.embeds.first) else { return XCTFail("\(photos)") }
        XCTAssertEqual(title, "Ally (@a)")
        XCTAssertEqual(subtitle, "last hour of the day")
        XCTAssertEqual(link?.absoluteString, "https://fxtwitter.com/a/status/1")
        XCTAssertEqual(media.compactMap { embed -> String? in
            guard case let .image(url, _) = embed else { return nil }
            return try? XCTUnwrap(TelegramMediaURL.parse(url)).key
        }, ["photo-11-y", "photo-12-y", "photo-13-y"])

        // A video: the whole document, with the page's larger photo as its poster.
        let video = TelegramMediaParser.content(of: page([
            "has_large_media": .bool(true),
            "photo": photo(2, 640, 360),
            "document": .object(TLObject("document", [
                "id": .long(3), "access_hash": .long(7), "file_reference": .bytes(Data([1])), "dc_id": .int(4),
                "mime_type": .string("video/mp4"), "size": .long(7_404_048),
                "attributes": .vector([.object(TLObject("documentAttributeVideo", ["duration": .double(258.787), "w": .int(640), "h": .int(360)]))]),
            ])),
        ]))
        guard case let .linkPreview(_, _, _, videoMedia) = try XCTUnwrap(video.embeds.first),
              case let .video(url, poster?, _, "4:19", false) = try XCTUnwrap(videoMedia.first)
        else { return XCTFail("\(video)") }
        XCTAssertEqual(TelegramMediaURL.maxSize(of: url), TelegramMediaURL.maxWholeDownloadSize)
        XCTAssertEqual(try XCTUnwrap(TelegramMediaURL.parse(poster)).key, "photo-2-y")

        // Without large media, a card with a thumbnail as before.
        let small = TelegramMediaParser.content(of: page(["photo": photo(4, 400, 400)]))
        guard case .card = try XCTUnwrap(small.embeds.first) else { return XCTFail("\(small)") }
    }

    /// 5-bit levels, least significant bit first, as the probe decodes a voice message's `waveform`.
    func testDecodesVoiceWaveform() {
        // 31, 0, 16 and 1 at bits 0, 5, 10 and 15: 0xC01F, little-endian.
        let levels = TelegramMediaParser.waveform(Data([0x1F, 0xC0, 0x00]))
        XCTAssertEqual(levels.map { Int(($0 * 31).rounded()) }, [31, 0, 16, 1])
        XCTAssertEqual(TelegramMediaParser.waveform(Data(count: 63)).count, 100)
    }

    /// What a sent voice message carries reads back as the same levels, to Telegram's 5 bits.
    func testPacksVoiceWaveformAsItsDecoderReadsIt() {
        XCTAssertEqual(TelegramMediaParser.packedWaveform([1, 0, 16.0 / 31, 1.0 / 31]), Data([0x1F, 0xC0, 0x00]))
        let levels = (0 ..< 100).map { Double($0 % 32) / 31 }
        let packed = TelegramMediaParser.packedWaveform(levels)
        XCTAssertEqual(packed.count, 63)
        XCTAssertEqual(TelegramMediaParser.waveform(packed).map { Int(($0 * 31).rounded()) }, levels.map { Int(($0 * 31).rounded()) })
    }

    /// Ogg pages as RFC 7845 lays them out: the header pages, then audio ending at the trimmed sample count.
    func testOggOpusStreamPages() {
        let packets = (0 ..< 120).map { Data(repeating: UInt8($0), count: $0 == 5 ? 300 : 40) }
        let stream = OggOpusEncoder.pages(packets: packets, preSkip: 312, samples: 115_000)
        var pages: [(flags: UInt8, granule: Int64, sequence: UInt32, body: Data)] = []
        var offset = 0
        while offset < stream.count {
            let page = stream.subdata(in: offset ..< stream.count)
            XCTAssertEqual(page.prefix(4), Data("OggS".utf8))
            let segments = Int(page[26])
            let bodyLength = page[27 ..< 27 + segments].reduce(0) { $0 + Int($1) }
            let length = 27 + segments + bodyLength
            var unchecked = page.prefix(length)
            let checksum = unchecked[22 ..< 26].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
            unchecked.replaceSubrange(22 ..< 26, with: Data(count: 4))
            XCTAssertEqual(OggPage.crc(Data(unchecked)), checksum)
            let granule = page[6 ..< 14].enumerated().reduce(Int64(0)) { $0 | Int64($1.element) << (8 * $1.offset) }
            let sequence = page[18 ..< 22].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
            pages.append((page[5], granule, sequence, page.subdata(in: 27 + segments ..< length)))
            offset += length
        }
        XCTAssertEqual(pages.map(\.sequence), Array(0 ..< UInt32(pages.count)))
        XCTAssertEqual(pages.first?.flags, 0x02)
        XCTAssertEqual(pages.first?.body.prefix(8), Data("OpusHead".utf8))
        XCTAssertEqual(pages[0].body[10 ..< 12], Data([0x38, 0x01]), "pre-skip 312")
        XCTAssertEqual(pages[1].body.prefix(8), Data("OpusTags".utf8))
        XCTAssertEqual(pages.count, 5, "120 packets, 50 to a page")
        XCTAssertEqual(pages[2].granule, 50 * 960)
        XCTAssertEqual(pages.last?.flags, 0x04)
        XCTAssertEqual(pages.last?.granule, 312 + 115_000)
        XCTAssertEqual(pages[2...].reduce(0) { $0 + $1.body.count }, packets.reduce(0) { $0 + $1.count })
    }

    func testCustomEmojiEntitiesAndAlbumIdsParse() {
        let message = TelegramClient.message(TLObject("message", [
            "id": .int(9), "date": .int(0), "message": .string("hi 💙"), "grouped_id": .long(77),
            "peer_id": .object(TLObject("peerUser", ["user_id": .long(9)])),
            "entities": .vector([.object(TLObject("messageEntityCustomEmoji", ["offset": .int(3), "length": .int(2), "document_id": .long(5_449_759_615_346_548_186)]))]),
        ]))
        XCTAssertEqual(message.customEmojis, [TelegramCustomEmoji(offset: 3, length: 2, documentId: 5_449_759_615_346_548_186)])
        XCTAssertEqual(message.groupedId, 77)
    }

    func testAlbumsShowAsOneMessageWithTheCaption() {
        func item(_ id: Int32, group: Int64?, caption: String = "", sender: Int64 = 1) -> TelegramMessage {
            var message = TelegramMessage(id: id, date: Date(), text: caption, caption: caption, groupedId: group, senderId: sender, isOutgoing: false, replyToId: nil, isService: false)
            message.embeds = [.image(url: URL(string: "tgfile://file/\(id)")!, aspectRatio: 1)]
            return message
        }
        let shown = TelegramChatAdapter.albums([
            item(1, group: nil),
            item(2, group: 5), item(3, group: 5, caption: "trip"), item(4, group: 5),
            item(5, group: 6), item(6, group: 6, sender: 2),
        ])
        XCTAssertEqual(shown.messages.map(\.id), [1, 3, 5, 6])
        XCTAssertEqual(shown.messages[1].embeds.count, 3)
        XCTAssertEqual(shown.messages[1].caption, "trip")
        XCTAssertEqual(shown.albumIds, [2: 3, 4: 3])
    }

    /// Shapes seen with `scripts/telegram-client.py listen`.
    func testUpdatesConcernOnlyTheirChat() {
        let group = TelegramPeer(kind: .channel, id: 2_009_589_709, accessHash: 1)
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let channelMessage = TLObject("updates", ["updates": .vector([.object(TLObject("updateNewChannelMessage", [
            "message": .object(TLObject("message", ["id": .int(92290), "peer_id": .object(TLObject("peerChannel", ["channel_id": .long(2_009_589_709)]))])),
        ]))])])
        let status = TLObject("updateShort", ["update": .object(TLObject("updateUserStatus", ["user_id": .long(185_733_531)]))])
        let shortMessage = TLObject("updateShortMessage", ["user_id": .long(185_733_531), "id": .int(5)])

        XCTAssertTrue(TelegramClient.update(channelMessage, concerns: group))
        XCTAssertFalse(TelegramClient.update(channelMessage, concerns: dm))
        XCTAssertFalse(TelegramClient.update(status, concerns: dm))
        XCTAssertTrue(TelegramClient.update(shortMessage, concerns: dm))
        XCTAssertFalse(TelegramClient.update(shortMessage, concerns: group))
    }

    /// Read on another device, the chat's read position comes with the update; a forum topic's read isn't the chat's.
    func testReadInboxUpdatesNameTheirChatsReadPosition() {
        let group = TelegramPeer(kind: .channel, id: 2_009_589_709, accessHash: 1)
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let dmRead = TLObject("updates", ["updates": .vector([.object(TLObject("updateReadHistoryInbox", [
            "peer": .object(TLObject("peerUser", ["user_id": .long(185_733_531)])), "max_id": .int(41), "still_unread_count": .int(0),
        ]))])])
        let channelRead = TLObject("updateShort", ["update": .object(TLObject("updateReadChannelInbox", [
            "channel_id": .long(2_009_589_709), "max_id": .int(92290), "still_unread_count": .int(0),
        ]))])
        let topicRead = TLObject("updateShort", ["update": .object(TLObject("updateReadHistoryInbox", [
            "peer": .object(TLObject("peerUser", ["user_id": .long(185_733_531)])), "top_msg_id": .int(3), "max_id": .int(50),
        ]))])

        XCTAssertEqual(TelegramClient.readInboxMaxId(in: dmRead, peer: dm), 41)
        XCTAssertNil(TelegramClient.readInboxMaxId(in: dmRead, peer: group))
        XCTAssertEqual(TelegramClient.readInboxMaxId(in: channelRead, peer: group), 92290)
        XCTAssertNil(TelegramClient.readInboxMaxId(in: channelRead, peer: dm))
        XCTAssertNil(TelegramClient.readInboxMaxId(in: topicRead, peer: dm))
    }

    func testDeletedMessageIdsComeFromTheirChat() {
        let group = TelegramPeer(kind: .channel, id: 2_009_589_709, accessHash: 1)
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let deleted = TLObject("updates", ["updates": .vector([.object(TLObject("updateDeleteMessages", [
            "messages": .vector([.int(7), .int(8)]), "pts": .int(1), "pts_count": .int(2),
        ]))])])
        let channelDeleted = TLObject("updateShort", ["update": .object(TLObject("updateDeleteChannelMessages", [
            "channel_id": .long(2_009_589_709), "messages": .vector([.int(92290)]), "pts": .int(1), "pts_count": .int(1),
        ]))])

        XCTAssertEqual(TelegramClient.deletedMessageIds(in: deleted, peer: dm), [7, 8])
        XCTAssertEqual(TelegramClient.deletedMessageIds(in: deleted, peer: group), [], "ids outside channels are the account's, never a channel's")
        XCTAssertEqual(TelegramClient.deletedMessageIds(in: channelDeleted, peer: group), [92290])
        XCTAssertEqual(TelegramClient.deletedMessageIds(in: channelDeleted, peer: dm), [])
    }

    func testEditedMessageIdsComeFromTheirChat() {
        let group = TelegramPeer(kind: .channel, id: 2_009_589_709, accessHash: 1)
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let channelEdit = TLObject("updates", ["updates": .vector([.object(TLObject("updateEditChannelMessage", [
            "message": .object(TLObject("message", ["id": .int(812), "peer_id": .object(TLObject("peerChannel", ["channel_id": .long(2_009_589_709)]))])),
            "pts": .int(1), "pts_count": .int(1),
        ]))])])
        let dmEdit = TLObject("updateShort", ["update": .object(TLObject("updateEditMessage", [
            "message": .object(TLObject("message", ["id": .int(41), "peer_id": .object(TLObject("peerUser", ["user_id": .long(185_733_531)]))])),
            "pts": .int(1), "pts_count": .int(1),
        ]))])

        XCTAssertEqual(TelegramClient.editedMessageIds(in: channelEdit, peer: group), [812])
        XCTAssertEqual(TelegramClient.editedMessageIds(in: channelEdit, peer: dm), [])
        XCTAssertEqual(TelegramClient.editedMessageIds(in: dmEdit, peer: dm), [41])
        XCTAssertEqual(TelegramClient.editedMessageIds(in: dmEdit, peer: group), [])
    }

    // MARK: Windows

    private func historyPage(_ ids: [Int32], atOrAfterOffset: Int?) -> TelegramHistoryPage {
        let messages = ids.map { TelegramMessage(id: $0, date: Date(), text: "", caption: "", senderId: nil, isOutgoing: true, replyToId: nil, isService: false) }
        var page = TelegramHistoryPage(messages: messages, names: [:], avatars: [:], hasMore: false)
        page.atOrAfterOffset = atOrAfterOffset
        return page
    }

    /// Saved Messages pages from the probe's `history --offset-id N --add-offset -K --ids` (observed 2026-12-18).
    func testWindowAroundAMessage() throws {
        let ids: [Int32] = [1_761_515, 1_761_399, 1_761_024, 1_760_822, 1_760_819, 1_760_818, 1_760_817, 1_760_724, 1_760_723, 1_760_650]
        let reachesNewest = try TelegramChatAdapter.windowPage(historyPage(ids, atOrAfterOffset: 5), offsetId: 1_760_819, newer: 5, limit: 10)
        XCTAssertEqual(reachesNewest.records.count, 10)
        XCTAssertEqual(reachesNewest.earlier, ChatCursor("1760650"))
        XCTAssertNil(reachesNewest.later, "all 5 messages at or after it came")
        let continues = try TelegramChatAdapter.windowPage(historyPage(ids, atOrAfterOffset: 8), offsetId: 1_760_819, newer: 5, limit: 10)
        XCTAssertEqual(continues.later, ChatCursor("1761515"))
    }

    func testWindowNearTheNewestReachesIt() throws {
        let page = try TelegramChatAdapter.windowPage(
            historyPage([1_761_515, 1_761_399, 1_761_024, 1_760_822, 1_760_819, 1_760_818, 1_760_817], atOrAfterOffset: 2),
            offsetId: 1_761_399, newer: 5, limit: 10,
        )
        XCTAssertNil(page.later)
        XCTAssertEqual(page.earlier, ChatCursor("1760817"))
        let atStart = try TelegramChatAdapter.windowPage(historyPage([20, 12, 11], atOrAfterOffset: 2), offsetId: 12, newer: 5, limit: 10)
        XCTAssertNil(atStart.earlier, "fewer than 5 came before it, so the chat starts there")
    }

    func testWindowAfterACursor() throws {
        let full = try TelegramChatAdapter.windowPage(historyPage([1_761_515, 1_761_399, 1_761_024, 1_760_822], atOrAfterOffset: 10), offsetId: 1_760_820, newer: 4, limit: 4)
        XCTAssertEqual(full.earlier, ChatCursor("1760822"))
        XCTAssertEqual(full.later, ChatCursor("1761515"))
        let exact = try TelegramChatAdapter.windowPage(historyPage([1_761_515, 1_761_399, 1_761_024, 1_760_822], atOrAfterOffset: 4), offsetId: 1_760_820, newer: 4, limit: 4)
        XCTAssertNil(exact.later, "Telegram counted no more than came")
        let short = try TelegramChatAdapter.windowPage(historyPage([1_761_515, 1_761_399, 1_761_024, 1_760_822, 1_760_819], atOrAfterOffset: nil), offsetId: 1_760_819, newer: 10, limit: 10)
        XCTAssertNil(short.later)
    }

    // MARK: Albums

    func testAlbumsKeepFilesApartAndHoldTenAtMost() {
        func file(_ name: String, _ mimeType: String, image: Bool = false) -> ChatAttachment {
            ChatAttachment(data: Data(), mimeType: mimeType, filename: name, isImage: image)
        }
        let photos = (0 ..< 11).map { file("p\($0).jpg", "image/jpeg", image: true) }
        let attachments = [file("a.pdf", "application/pdf")] + photos.prefix(5) + [file("v.mov", "video/quicktime")] + photos.suffix(6)
        let groups = TelegramChatAdapter.albumGroups(attachments).map { $0.map(\.filename) }
        XCTAssertEqual(groups, [
            ["p0.jpg", "p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg", "v.mov", "p5.jpg", "p6.jpg", "p7.jpg", "p8.jpg"],
            ["p9.jpg", "p10.jpg"],
            ["a.pdf"],
        ])
    }

    /// `messages.uploadMedia` answers as the probe's `send-album` saw (observed 2026-12-18).
    func testUploadedMediaIsReferencedWithItsFileReference() {
        let photo = TLObject("messageMediaPhoto", ["photo": .object(TLObject("photo", ["id": .long(5), "access_hash": .long(6), "file_reference": .bytes(Data([1, 2]))]))])
        let document = TLObject("messageMediaDocument", ["document": .object(TLObject("document", ["id": .long(7), "access_hash": .long(8), "file_reference": .bytes(Data([3]))]))])
        XCTAssertEqual(TelegramClient.inputMedia(referencing: photo), TLObject("inputMediaPhoto", ["id": .object(TLObject("inputPhoto", ["id": .long(5), "access_hash": .long(6), "file_reference": .bytes(Data([1, 2]))]))]))
        XCTAssertEqual(TelegramClient.inputMedia(referencing: document)?["id"]?.object?.name, "inputDocument")
        XCTAssertNil(TelegramClient.inputMedia(referencing: TLObject("messageMediaEmpty")))
    }

    func testTypingUpdatesConcernOnlyTheirChat() {
        let group = TelegramPeer(kind: .channel, id: 2_009_589_709, accessHash: 1)
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let action: (String) -> TLValue = { .object(TLObject($0)) }
        let userTyping = TLObject("updateShort", ["update": .object(TLObject("updateUserTyping", ["user_id": .long(185_733_531), "action": action("sendMessageTypingAction")]))])
        let channelTyping = TLObject("updates", ["updates": .vector([
            .object(TLObject("updateChannelUserTyping", ["channel_id": .long(2_009_589_709), "from_id": .object(TLObject("peerUser", ["user_id": .long(42)])), "action": action("sendMessageUploadPhotoAction")])),
            .object(TLObject("updateChannelUserTyping", ["channel_id": .long(2_009_589_709), "from_id": .object(TLObject("peerUser", ["user_id": .long(43)])), "action": action("sendMessageCancelAction")])),
            .object(TLObject("updateChannelUserTyping", ["channel_id": .long(2_009_589_709), "from_id": .object(TLObject("peerUser", ["user_id": .long(44)])), "action": action("sendMessageEmojiInteractionSeen")])),
        ])])

        XCTAssertEqual(TelegramClient.typingUpdates(userTyping, concerns: dm).map(\.userId), [185_733_531])
        XCTAssertEqual(TelegramClient.typingUpdates(userTyping, concerns: dm).map(\.isTyping), [true])
        XCTAssertTrue(TelegramClient.typingUpdates(userTyping, concerns: group).isEmpty)
        let inGroup = TelegramClient.typingUpdates(channelTyping, concerns: group)
        XCTAssertEqual(inGroup.map(\.userId), [42, 43])
        XCTAssertEqual(inGroup.map(\.isTyping), [true, false])
        XCTAssertTrue(TelegramClient.typingUpdates(channelTyping, concerns: dm).isEmpty)
    }

    func testUnreadRecentReactionsAreFlagged() throws {
        let peer: (Int64) -> TLValue = { .object(TLObject("peerUser", ["user_id": .long($0)])) }
        let thumbs = TLValue.object(TLObject("reactionEmoji", ["emoticon": .string("👍")]))
        let message = TLObject("message", ["reactions": .object(TLObject("messageReactions", [
            "results": .vector([.object(TLObject("reactionCount", ["reaction": thumbs, "count": .int(2)]))]),
            "recent_reactions": .vector([
                .object(TLObject("messagePeerReaction", ["unread": .bool(true), "peer_id": peer(1), "date": .int(0), "reaction": thumbs])),
                .object(TLObject("messagePeerReaction", ["peer_id": peer(2), "date": .int(0), "reaction": thumbs])),
            ]),
        ]))])
        XCTAssertEqual(TelegramMediaParser.reactions(of: message).reactors.map(\.isUnread), [true, false])
        // Snapshots saved before the flag existed still decode.
        let old = try JSONDecoder().decode(TelegramReactor.self, from: Data(#"{"emoji":"👍","peerId":1,"isMine":false}"#.utf8))
        XCTAssertFalse(old.isUnread)
    }

    /// Telegram names only the latest three people who reacted (observed 2026-12-21).
    func testMessagesWithMoreReactionsThanNamedPeopleNeedTheFullList() {
        let message = { (counts: [Int], named: Int) in
            TelegramMessage(
                id: 1, date: Date(), text: "",
                reactions: counts.map { TelegramReaction(emoji: "❤", count: $0, isMine: false) },
                reactors: (0 ..< named).map { TelegramReactor(emoji: "❤", peerId: Int64($0), isMine: false) },
                senderId: 1, isOutgoing: true, replyToId: nil, isService: false,
            )
        }
        XCTAssertTrue(TelegramChatAdapter.namesOnlySomeReactors(message([6], 3)))
        XCTAssertTrue(TelegramChatAdapter.namesOnlySomeReactors(message([3, 1], 3)))
        XCTAssertFalse(TelegramChatAdapter.namesOnlySomeReactors(message([2, 1], 3)))
        // Broadcast channels name nobody and refuse the full list.
        XCTAssertFalse(TelegramChatAdapter.namesOnlySomeReactors(message([17], 0)))
    }

    func testReactionUpdatesConcernOnlyTheirChat() {
        let dm = TelegramPeer(kind: .user, id: 185_733_531, accessHash: 2)
        let reaction = TLObject("updates", ["updates": .vector([.object(TLObject("updateMessageReactions", [
            "peer": .object(TLObject("peerUser", ["user_id": .long(185_733_531)])), "msg_id": .int(5),
        ]))])])
        XCTAssertTrue(TelegramClient.reactionUpdate(reaction, concerns: dm))
        XCTAssertFalse(TelegramClient.reactionUpdate(reaction, concerns: TelegramPeer(kind: .user, id: 1, accessHash: 1)))
        XCTAssertFalse(TelegramClient.update(reaction, concerns: dm), "reactions refresh on their own, not with messages")
    }

    func testStatusUpdatesForTheirUser() {
        let status = TLObject("updateShort", ["update": .object(TLObject("updateUserStatus", [
            "user_id": .long(185_733_531),
            "status": .object(TLObject("userStatusOffline", ["was_online": .int(1_793_170_332)])),
        ]))])
        XCTAssertEqual(TelegramClient.statusUpdate(status, userId: 185_733_531), .lastSeen(Date(timeIntervalSince1970: 1_793_170_332)))
        XCTAssertNil(TelegramClient.statusUpdate(status, userId: 1))
        XCTAssertEqual(ChatPresence.recently.text, "last seen recently")
    }

    func testLastSeenWithinAMinuteIsJustNow() {
        let now = Date(timeIntervalSince1970: 1_793_170_332)
        XCTAssertEqual(ChatPresence.lastSeenTime(now.addingTimeInterval(-59), now: now), "just now")
        XCTAssertEqual(ChatPresence.lastSeenTime(now.addingTimeInterval(5), now: now), "just now")
        XCTAssertNotEqual(ChatPresence.lastSeenTime(now.addingTimeInterval(-60), now: now), "just now")
    }

    // MARK: Spoilers

    func testSpoilerEntitiesAndMaskedPreview() {
        let message = TelegramClient.message(TLObject("message", [
            "id": .int(1), "date": .int(0), "message": .string("the answer is 42 ok"),
            "media": .object(TLObject("messageMediaPhoto", [:])),
            "entities": .vector([.object(TLObject("messageEntitySpoiler", ["offset": .int(14), "length": .int(2)]))]),
        ]))
        XCTAssertEqual(message.spoilers, [NSRange(location: 14, length: 2)])
        XCTAssertFalse(message.previewText.contains("42"))
        XCTAssertTrue(message.previewText.hasSuffix("the answer is ⠿⠿⠿ ok"))
    }

    // MARK: Mentions

    /// Entity shapes as the probe's `mentions` and `send` read them back from Saved Messages.
    func testMentionEntitiesKeepTheirUserOrUsername() {
        let message = TelegramClient.message(TLObject("message", [
            "id": .int(1), "date": .int(0), "message": .string("👋 @ann_b and Bob"),
            "entities": .vector([
                .object(TLObject("messageEntityMention", ["offset": .int(3), "length": .int(6)])),
                .object(TLObject("messageEntityMentionName", ["offset": .int(14), "length": .int(3), "user_id": .long(42)])),
                .object(TLObject("messageEntityBold", ["offset": .int(0), "length": .int(2)])),
            ]),
        ]))
        XCTAssertEqual(message.mentions, [
            TelegramMention(offset: 3, length: 6, userId: nil, username: "ann_b"),
            TelegramMention(offset: 14, length: 3, userId: 42, username: nil),
        ])
    }

    func testComposedIdMentionsBecomeNameMentions() {
        let (text, mentions) = TelegramChatAdapter.resolvingMentions(in: "hi @42 and @7, cc @ann and email@99", names: [42: "Bob Smith", 99: "Eve"])
        XCTAssertEqual(text, "hi Bob Smith and @7, cc @ann and email@99", "unknown ids, usernames and emails stay as typed")
        XCTAssertEqual(mentions, [TelegramMention(offset: 3, length: 9, userId: 42, username: nil)])
    }

    func testProfileTargets() {
        XCTAssertEqual(TelegramProfileViewModel.parse("42"), .user(42))
        XCTAssertEqual(TelegramProfileViewModel.parse("user:42"), .user(42))
        XCTAssertEqual(TelegramProfileViewModel.parse("@ann_b"), .username("ann_b"))
        XCTAssertNil(TelegramProfileViewModel.parse("channel:42"))
        XCTAssertNil(TelegramProfileViewModel.parse("@"))
    }

    func testServiceAccountLoginCodeIsHidden() {
        let text = "Login code: 12345. Do not give this code to anyone.\n\nSent 2026-10-28 at 10:00."
        XCTAssertEqual(SpoilerText.loginCodeRanges(in: text), [NSRange(location: 12, length: 5)])
        let web = "This is your login code:\nAb3d-Ef6g\n\nDo not give this code to anyone."
        XCTAssertEqual(SpoilerText.mask(web, ranges: SpoilerText.loginCodeRanges(in: web)), "This is your login code:\n⠿⠿⠿⠿⠿⠿⠿⠿\n\nDo not give this code to anyone.")
        let message = TelegramClient.message(TLObject("message", [
            "id": .int(2), "date": .int(0), "message": .string(text),
            "peer_id": .object(TLObject("peerUser", ["user_id": .long(777_000)])),
        ]))
        XCTAssertEqual(message.spoilers, [NSRange(location: 12, length: 5)])
        let other = TelegramClient.message(TLObject("message", [
            "id": .int(3), "date": .int(0), "message": .string(text),
            "peer_id": .object(TLObject("peerUser", ["user_id": .long(42)])),
        ]))
        XCTAssertNil(other.spoilers)
    }

    func testServiceAccountPushHidesTheCode() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "MESSAGE_TEXT", "loc-args": ["Telegram", "Login code: 12345. Do not give this code to anyone."]]],
            "custom": ["from_id": "777000"],
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.body, "Login code: ⠿⠿⠿⠿⠿. Do not give this code to anyone.")
    }

    // MARK: Push

    func testPrivateTextPushShowsTheSenderAndText() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "MESSAGE_TEXT", "loc-args": ["Ann", "hi there"]], "mutable-content": 1],
            "custom": ["from_id": "42", "msg_id": "7"],
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.title, "Ann")
        XCTAssertEqual(push?.body, "hi there")
        XCTAssertEqual(push?.senderId, 42)
        XCTAssertEqual(push?.conversationId, "user:42")
    }

    func testInitialsStandInForAMissingPhoto() throws {
        XCTAssertEqual(InitialsAvatar.initials(of: "ann marie smith"), "AM")
        XCTAssertEqual(InitialsAvatar.initials(of: "Ann"), "A")
        let image = try XCTUnwrap(UIImage(data: InitialsAvatar.png(name: "Ann", colorKey: "42", size: 60)))
        XCTAssertEqual(image.size, CGSize(width: 60, height: 60))
    }

    func testGroupPushNamesTheGroupAndKeepsTheLineForMedia() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "CHAT_MESSAGE_PHOTO", "loc-args": ["Ann", "Friends"]]],
            "custom": ["channel_id": 99, "chat_from_id": 42],
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { key, args in "\(args[0]) sent a photo to the group \(args[1]) (\(key))" }
        XCTAssertEqual(push?.title, "Ann in Friends")
        XCTAssertEqual(push?.body, "Ann sent a photo to the group Friends (CHAT_MESSAGE_PHOTO)")
        XCTAssertEqual(push?.senderId, 42)
        XCTAssertEqual(push?.conversationId, "channel:99")
        XCTAssertEqual(push?.senderName, "Ann")
        XCTAssertEqual(push?.group, TelegramPushNotification.Group(id: 99, name: "Friends"))
    }

    func testGroupAlertPushWithoutSubtitleNamesOnlyTheGroup() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Friends", "body": "Ann: hi"]],
            "custom": ["channel_id": 99, "chat_from_id": 42],
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.title, "Friends")
        XCTAssertEqual(push?.body, "Ann: hi")
        XCTAssertNil(push?.senderName)
        XCTAssertEqual(push?.group, TelegramPushNotification.Group(id: 99, name: "Friends"))
    }

    func testGroupAlertPushTakesTheSenderFromTheSubtitle() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Friends", "subtitle": "Ann", "body": "hi"]],
            "custom": ["channel_id": 99, "chat_from_id": 42],
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.title, "Ann in Friends")
        XCTAssertEqual(push?.senderName, "Ann")
    }

    func testGroupReactionPushShowsTheGroupAsTheSender() throws {
        // As observed: top-level fields, no `custom`, no `chat_from_id`.
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Friends", "body": "Ann: 👍 to your \"hi\""], "mutable-content": 1],
            "chat_id": "99", "msg_id": "7", "react_emoji": "👍",
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.title, "Friends")
        XCTAssertEqual(push?.body, "Ann: 👍 to your \"hi\"")
        XCTAssertNil(push?.senderName)
        XCTAssertEqual(push?.group, TelegramPushNotification.Group(id: 99, name: "Friends"))
        XCTAssertEqual(push?.conversationId, "chat:99")
        XCTAssertNil(TelegramPushedMessage.record(userInfo: userInfo), "a reaction is not a message")

        let withoutSender = try ["aps": XCTUnwrap(userInfo["aps"]), "chat_id": "99", "msg_id": "7"] as [AnyHashable: Any]
        XCTAssertNil(TelegramPushNotification.make(userInfo: withoutSender) { _, _ in nil }, "only reactions go without a sender")
    }

    func testPushWithTopLevelFieldsAndLocalizedAlert() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Ann", "body": "hi there"]],
            "from_id": 42,
        ]
        let push = TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil }
        XCTAssertEqual(push?.title, "Ann")
        XCTAssertEqual(push?.body, "hi there")
        XCTAssertEqual(push?.conversationId, "user:42")
        XCTAssertEqual(TelegramPushChat(userInfo: userInfo), .user(42))
    }

    /// A reply from the notification quotes the pushed message in a group.
    func testPushMessageIdIsReadFromCustomOrTopLevel() {
        XCTAssertEqual(TelegramPushChat.messageId(["custom": ["chat_id": "9", "msg_id": "1759117"]]), 1_759_117)
        XCTAssertEqual(TelegramPushChat.messageId(["from_id": 42, "msg_id": 7]), 7)
        XCTAssertNil(TelegramPushChat.messageId(["from_id": 42]))
    }

    func testApronPushIsNotTelegram() {
        XCTAssertNil(TelegramPushChat(userInfo: ["apron": ["server": "https://example.com"], "from_id": "1"]))
        XCTAssertNil(TelegramPushChat(userInfo: ["webpush": "abc"]))
    }

    func testChannelPostPushHasNoPerson() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "CHANNEL_MESSAGE_TEXT", "loc-args": ["News", "Headline"]]],
            "custom": ["channel_id": 99],
        ]
        XCTAssertNil(TelegramPushNotification.make(userInfo: userInfo) { _, _ in nil })
    }

    // MARK: Live

    /// Creates an auth key with Telegram's DC 2; run with `TEST_RUNNER_TELEGRAM_LIVE_TESTS=1`.
    func testLiveHandshake() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TELEGRAM_LIVE_TESTS"] == "1", "Set TELEGRAM_LIVE_TESTS=1 to reach Telegram")
        let transport = try TelegramTransport(host: XCTUnwrap(MTProtoSession.addresses[2]))
        try await transport.start()
        defer { transport.close() }
        let key = try await MTProtoSession.createAuthKey(transport: transport, dc: 2)
        XCTAssertEqual(key.authKey.count, 256)
        XCTAssertLessThan(abs(key.timeOffset), 120)
    }

    @MainActor
    func testANotificationOpensItsListedChatWithoutTheAccessHash() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TelegramTests-\(UUID().uuidString)"))
        let keychain = KeychainCredentialStore(service: "TelegramTests-\(UUID().uuidString)", fallbackStore: defaults, prefersSynchronizable: false, allowsInsecureFallback: true)
        let caches = FileManager.default.temporaryDirectory.appending(path: "TelegramTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: caches) }
        let telegram = TelegramClient(keychain: keychain)
        let list = ChatListViewModel(sources: {
            [ChatListSource(provider: telegram, accountId: "telegram", label: "Telegram")]
        }, caches: caches)
        let listed = ChatSummary(
            id: "t", network: .telegram, title: "t", avatarURL: nil, preview: nil, timestamp: Date(), unreadCount: 0,
            destination: .telegram(peer: TelegramPeer(kind: .user, id: 7, accessHash: 42)),
        )
        list.updateChats([listed], accountId: "telegram")
        XCTAssertEqual(list.chat(for: .telegram(peer: TelegramPeer(kind: .user, id: 7, accessHash: 0)))?.id, "telegram|t")
        XCTAssertNil(list.chat(for: .telegram(peer: TelegramPeer(kind: .chat, id: 7, accessHash: 0))))
    }

    /// What the extension stores from a push decodes as the message the chat shows.
    func testPushedTextIsAProvisionalTelegramMessage() throws {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "CHAT_MESSAGE_TEXT", "loc-args": ["Luke", "Defi Bets", "Ok"]]],
            "custom": ["chat_id": "464969885", "chat_from_id": "42", "msg_id": "1757860"],
        ]
        let (peerKey, record) = try XCTUnwrap(TelegramPushedMessage.record(userInfo: userInfo))
        XCTAssertEqual(peerKey, "telegram:chat:464969885")
        XCTAssertEqual(record.id, "1757860")
        let message = try record.decode(TelegramMessage.self)
        XCTAssertEqual(message.text, "Ok")
        XCTAssertEqual(message.senderId, 42)
        XCTAssertFalse(message.isOutgoing)
        var photo = userInfo
        photo["aps"] = ["alert": ["loc-key": "CHAT_MESSAGE_PHOTO", "loc-args": ["Luke", "Defi Bets"]]]
        XCTAssertNil(TelegramPushedMessage.record(userInfo: photo), "no text to show")
    }
}
