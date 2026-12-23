@testable import ClientApp
import Foundation
import LoomCore
import Postbox
import SwiftSignalKit
import TelegramCore
import XCTest

final class ClientShareTests: XCTestCase {
    private let mira = SamplePeers.id(2), tomas = SamplePeers.id(3), ada = SamplePeers.id(4), forum = ClientSample.forum.id

    private struct Sent: Equatable {
        var text = ""
        var source: MessageId?
        var thread: Int64?
        var isSilent = false
        var isBold = false
    }

    private func row(_ id: PeerId) -> String { "peer:\(id.toInt64())" }

    private func rows(_ run: SampleApp) -> [String] { run.app.screens["modal"]?.value("items").fields?["rows"]?.asList?.compactMap { $0.fields?["id"]?.asString } ?? [] }

    private func messages(_ run: SampleApp, in peer: PeerId, _ space: Int32) -> [Message] {
        let found = first(run.account.postbox.transaction { transaction -> [Message] in
            var messages: [Message] = []
            transaction.withAllMessages(peerId: peer, namespace: space) { messages.append($0); return true }
            return messages
        })
        return (found ?? []).sorted { $0.index < $1.index }
    }

    private func sent(_ run: SampleApp, to peer: PeerId, _ space: Int32 = Namespaces.Message.Local) -> [Sent] {
        messages(run, in: peer, space).filter { !$0.flags.contains(.Failed) }.map { message in
            let source = message.attributes.lazy.compactMap { $0 as? ForwardSourceInfoAttribute }.first?.messageId
            return Sent(text: source == nil ? message.text : "", source: source, thread: message.threadId, isSilent: message.attributes.contains { ($0 as? NotificationInfoMessageAttribute)?.flags.contains(.muted) == true },
                        isBold: source == nil && message.textEntitiesAttribute?.entities == [MessageTextEntity(range: 0 ..< message.text.utf16.count, type: .Bold)])
        }
    }

    private func change(_ run: SampleApp, _ peers: Peer...) {
        _ = first(run.account.postbox.transaction { transaction in transaction.updatePeersInternal(peers) { $1 } })
    }

    private func menu(_ run: SampleApp) -> [String] { run.app.window?.value("menu").asList?.compactMap { $0.fields?["id"]?.asString } ?? [] }

    private func open(_ run: SampleApp, from chat: PeerId, _ kind: (Message) -> Bool = { $0.media.isEmpty && !$0.text.isEmpty }) throws -> MessageId {
        let source = try XCTUnwrap(messages(run, in: chat, Namespaces.Message.Cloud).last(where: kind))
        XCTAssertEqual(run.app.screens["chats"]?.send("open", [.string(PeerAndThreadId(peerId: chat, threadId: nil).row)]), true)
        try run.settle("history") { run.history?.place.peerId == chat && run.history?.message(source.id) != nil }
        XCTAssertEqual(run.app.screens["history"]?.emitted?("drawnRow", [.int(Int(source.stableId)), "menu"]), true)
        try run.pick(run.app.strings.localized("Message.Context.Forward"))
        try run.settle("share window") { !rows(run).isEmpty }
        return source.id
    }

    private func select(_ run: SampleApp, _ peers: PeerId...) throws {
        for (index, peer) in peers.enumerated() {
            try run.tap(row(peer), button: index == 0 ? 1 : 0)
            if index == 0 { try run.pick(run.app.strings.localized("ShareModal.Select")) }
        }
        try run.settle("selection") { run.app.screens["modal"]?.count("tokens") == peers.count }
    }

    private func find(_ run: SampleApp, _ query: String, _ found: [String]) throws {
        try run.tap("search")
        run.type(query)
        try run.settle(query) { rows(run) == found }
    }

    private func write(_ run: SampleApp, _ comment: String) throws {
        try run.tap("comment")
        run.type(comment)
        try run.settle("comment") { run.app.screens["modal"]?.value("comment").asString == comment }
    }

    private func press(_ key: String) -> Bool { Desktop.taken?(key) == true }

    private func isOpen(_ run: SampleApp) -> Bool { run.app.screens["modal"] != nil }

    private func shows(_ run: SampleApp, notice text: String) throws {
        try run.settle(text) { run.dialog == text }
        try run.tap("dialog-ok")
    }

    func testOneChatOpensWithTheForwardPrepared() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        XCTAssertFalse(run.shows("modal-close"))
        try run.tap(row(tomas))
        try run.settle("chat") { run.history?.place.peerId == self.tomas && !self.isOpen(run) }
        XCTAssertEqual(run.app.window?.value("quote").fields?["forward"], true)
        XCTAssertEqual(sent(run, to: tomas), [])
        try run.tap("send")
        try run.settle("message") { self.sent(run, to: self.tomas) == [Sent(source: source)] }
    }

    func testSavedMessagesGetTheForwardAtOnce() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada), own = run.account.peerId
        XCTAssertEqual(rows(run).first, row(own))
        try run.tap(row(own))
        try run.settle("message") { self.sent(run, to: own) == [Sent(source: source)] && !self.isOpen(run) }
        XCTAssertEqual(run.app.window?.value("toast").asString, run.app.strings.localized("StoryPrivacy.Save.Repost"))
        XCTAssertEqual(run.history?.place.peerId, ada)
    }

    func testSeveralChatsGetTheCommentAndThenTheMessage() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        try select(run, mira, tomas)
        try write(run, "Look at this")
        try run.tap("sendButton")
        try run.settle("closed") { !self.isOpen(run) }
        for peer in [mira, tomas] { XCTAssertEqual(sent(run, to: peer), [Sent(text: "Look at this"), Sent(source: source)]) }
        XCTAssertEqual(run.history?.place.peerId, ada)
        XCTAssertEqual(run.dialog, "")
    }

    func testOneSelectedChatOpensWithTheComment() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        try select(run, tomas)
        try write(run, "Look at this")
        try run.tap("sendButton")
        try run.settle("chat") { run.history?.place.peerId == self.tomas && run.app.window?.value("draft").asString == "Look at this" }
        XCTAssertEqual(sent(run, to: tomas), [])
    }

    func testATopicGetsTheForward() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        try run.tap(row(forum))
        try run.tap("dismiss")
        try run.settle("chats") { self.rows(run).contains(self.row(self.forum)) }
        try select(run, mira)
        try run.tap(row(forum))
        try run.tap("topic:3")
        try run.settle("selection") { run.app.screens["modal"]?.count("tokens") == 2 && self.rows(run).contains(self.row(self.forum)) }
        try run.tap("sendButton")
        try run.settle("message") { self.sent(run, to: self.forum) == [Sent(source: source, thread: 3)] && self.sent(run, to: self.mira) == [Sent(source: source)] }
    }

    func testOneTopicOpensWithTheForwardPrepared() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        try run.tap(row(forum))
        try run.tap("topic:3")
        try run.settle("topic") { run.history?.place == PeerAndThreadId(peerId: self.forum, threadId: 3) }
        XCTAssertEqual(run.app.window?.value("quote").fields?["forward"], true)
    }

    func testATopicOpensHoweverItsForumIsShown() throws {
        let run = try SampleApp(self, opensSettings: false)
        for (forum, view, topic) in [(ClientSample.tabbed.id, ClientTopicView.tabs, Int64(3)), (ClientSample.merged.id, .chat, 2)] {
            let source = try open(run, from: ada), place = PeerAndThreadId(peerId: forum, threadId: topic)
            try run.tap(row(forum))
            try run.tap("topic:\(topic)")
            try run.settle("topic") { run.history?.place == place && run.history?.isLoading == false && !self.isOpen(run) }
            try run.settle("tabs") { run.shows("mf.0") == (view == .tabs) }
            XCTAssertEqual(run.app.window?.value("quote").fields?["forward"], true)
            try run.tap("send")
            try run.settle("message") { self.sent(run, to: forum) == [Sent(source: source, thread: topic)] }
        }
    }

    func testSearchAndFoldersNarrowTheList() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        try run.tap("Work")
        try run.settle("folder") { self.rows(run).contains(self.row(self.forum)) && !self.rows(run).contains(self.row(self.ada)) }
        XCTAssertFalse(rows(run).contains(row(run.account.peerId)))
        try find(run, "Tomas", [row(tomas)])
        XCTAssertEqual(run.app.screens["modal"]?.send("clearSearch"), true)
        try find(run, "Layout", [row(forum)])
        try run.tap(row(forum))
        try run.settle("topics") { self.rows(run).contains("topic:3") }
        try run.tap("search")
        run.type("Rele")
        try run.settle("found topic") { run.shows("topic:3") && !run.shows("topic:4") }
        run.type("zzz")
        try run.settle("empty") { run.shows("empty") }
        XCTAssertEqual(run.texts("empty").first, run.app.strings.localized("RequestJoin.List.SearchEmpty.Header"))
    }

    func testOnlyChatsThatTakeTheMessageAreOffered() throws {
        let run = try SampleApp(self, opensSettings: false), group = ClientSample.forum.withUpdatedFlags([])
        change(run, group.withUpdatedDefaultBannedRights(TelegramChatBannedRights(flags: .banSendText, untilDate: .max)))
        _ = try open(run, from: ada)
        XCTAssertFalse(rows(run).contains(row(forum)))
        XCTAssertTrue(rows(run).contains(row(tomas)))
        XCTAssertEqual(run.app.window?.send("escape"), true)
        try run.settle("closed") { !self.isOpen(run) }
        let isPhoto: (Message) -> Bool = { $0.media.first is TelegramMediaImage }
        _ = try open(run, from: mira, isPhoto)
        XCTAssertTrue(rows(run).contains(row(forum)))
        XCTAssertEqual(run.app.window?.send("escape"), true)
        try run.settle("closed") { !self.isOpen(run) }
        change(run, group.withUpdatedDefaultBannedRights(TelegramChatBannedRights(flags: .banSendPhotos, untilDate: .max)))
        _ = try open(run, from: mira, isPhoto)
        XCTAssertFalse(rows(run).contains(row(forum)))
    }

    func testAChatThatFailsIsNamedAndNothingIsSentTwice() throws {
        let run = try SampleApp(self, opensSettings: false), group = ClientSample.forum.withUpdatedFlags([])
        change(run, group)
        let source = try open(run, from: ada), key = run.app.strings.localized("Share.IncompleteDelivery")
        try select(run, mira, forum, tomas)
        change(run, group.withUpdatedDefaultBannedRights(TelegramChatBannedRights(flags: .banSendText, untilDate: .max)))
        let send = try XCTUnwrap(run.area("sendButton"))
        let point = CGPoint(x: send.midX, y: send.midY)
        for _ in 0 ..< 3 {
            run.app.window?.down(point, button: 0, clicks: 1, modifiers: 0)
            run.app.window?.up(point, button: 0, clicks: 1, modifiers: 0)
        }
        try run.settle("notice") { run.dialog == key }
        XCTAssertEqual(run.app.window?.value("dialog").fields?["title"]?.asString, "Layout Forum")
        XCTAssertFalse(isOpen(run))
        XCTAssertEqual(run.app.window?.value("toast").asString, "")
        for peer in [mira, tomas] { XCTAssertEqual(sent(run, to: peer), [Sent(source: source)]) }
        XCTAssertEqual(sent(run, to: forum), [])
    }

    func testAMessageThatIsGoneIsNotSent() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        _ = first(run.account.postbox.transaction { $0.deleteMessages([source], forEachMedia: nil) })
        try run.tap(row(run.account.peerId))
        try shows(run, notice: run.app.strings.localized("UnknownError"))
        XCTAssertTrue(isOpen(run))
        XCTAssertEqual(sent(run, to: run.account.peerId), [])
    }

    func testAChatThatChargesStopsTheWholeSend() throws {
        let run = try SampleApp(self, opensSettings: false)
        change(run, ClientSample.forum.withUpdatedFlags([]).withUpdatedSendPaidMessageStars(StarsAmount(value: 50, nanos: 0)))
        _ = try open(run, from: ada)
        try select(run, mira, forum)
        try run.tap("sendButton")
        try run.settle("notice") { run.dialog.contains("Layout Forum") && run.dialog.contains("50") }
        try run.tap("dialog-ok")
        XCTAssertTrue(isOpen(run))
        for peer in [mira, forum] { XCTAssertEqual(sent(run, to: peer), []) }
    }

    func testSlowModeKeepsTheWindowAndExplainsItself() throws {
        let run = try SampleApp(self, opensSettings: false)
        change(run, ClientSample.forum.withUpdatedFlags([]).withUpdatedInfo(.group(TelegramChannelGroupInfo(flags: .slowModeEnabled))))
        _ = try open(run, from: ada)
        try select(run, mira, forum)
        try write(run, "Look at this")
        try run.tap("sendButton")
        try shows(run, notice: run.app.strings.localized("SlowMode.ForwardComment.Error"))
        XCTAssertTrue(isOpen(run))
        for peer in [mira, forum] { XCTAssertEqual(sent(run, to: peer), []) }
    }

    func testAPublicPollStaysOutOfChannels() throws {
        let run = try SampleApp(self, opensSettings: false), channel = row(ClientSampleChannels.diary.id)
        _ = try open(run, from: ClientSample.trip) { ($0.media.first as? TelegramMediaPoll)?.publicity == .public }
        try find(run, "Cloud", [channel])
        try run.tap(channel)
        try shows(run, notice: run.app.strings.localized("Poll.Forward.Error"))
        XCTAssertTrue(isOpen(run))
    }

    func testTheCommentKeepsItsFormatting() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        try select(run, mira, tomas)
        try run.tap("comment")
        run.app.window?.key("b", modifiers: 16)
        try write(run, "Look at this")
        try run.tap("sendButton")
        try run.settle("closed") { !self.isOpen(run) }
        for peer in [mira, tomas] { XCTAssertEqual(sent(run, to: peer), [Sent(text: "Look at this", isBold: true), Sent(source: source)]) }
        _ = try open(run, from: ada)
        try select(run, tomas)
        try run.tap("comment")
        run.app.window?.key("b", modifiers: 16)
        try write(run, "And this")
        try run.tap("sendButton")
        try run.settle("chat") { run.history?.place.peerId == self.tomas && run.app.window?.value("draft").asString == "And this" }
        XCTAssertEqual(run.app.main?.composer.input.formatted.entities.map(\.type), [.Bold])
    }

    func testAFolderWithoutChatsForTheMessageSaysSo() throws {
        let run = try SampleApp(self, opensSettings: false)
        change(run, ClientSample.forum.withUpdatedFlags([]).withUpdatedDefaultBannedRights(TelegramChatBannedRights(flags: .banSendText, untilDate: .max)))
        var peers = ChatListFilterIncludePeers()
        _ = peers.addPeer(forum)
        let data = ChatListFilterData(isShared: false, hasSharedLinks: false, categories: [], excludeMuted: false, excludeRead: false, excludeArchived: false, includePeers: peers, excludePeers: [], color: nil)
        let folder = ChatListFilter.filter(id: 9, title: ChatFolderTitle(text: "Quiet", entities: [], enableAnimations: false), emoticon: nil, data: data)
        _ = first(run.app.main!.engine.peers.updateChatListFiltersInteractively { $0 + [folder] })
        _ = try open(run, from: ada)
        try run.tap("Quiet")
        try run.settle("empty") { run.shows("empty") }
        XCTAssertEqual(run.texts("empty"), [run.app.strings.localized("RequestJoin.List.SearchEmpty.Header")])
        XCTAssertTrue(run.shows("dismiss"))
    }

    func testAScheduledForwardWaitsInTheChat() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada), title = run.app.strings.localized("ScheduleController.Title")
        try select(run, mira)
        try write(run, "Look at this")
        for isChosen in [false, true] {
            try run.tap("sendButton", button: 1)
            try run.pick(run.app.strings.localized("Chat.Send.ScheduledMessage"))
            try run.settle("date") { run.sheet == title && run.app.screens["modal"]?.value("sendTitle").asString?.isEmpty == false }
            if isChosen { XCTAssertEqual(run.app.screens["modal"]?.send("primary"), true) } else { XCTAssertEqual(run.app.window?.send("escape"), true) }
            try run.settle("share window") { run.sheet != title }
            XCTAssertTrue(isChosen || run.app.screens["modal"]?.count("tokens") == 1)
        }
        try run.settle("closed") { !self.isOpen(run) }
        XCTAssertEqual(sent(run, to: mira, Namespaces.Message.ScheduledLocal), [Sent(text: "Look at this"), Sent(source: source)])
        XCTAssertEqual(sent(run, to: mira), [])
        XCTAssertEqual(run.history?.place.peerId, ada)
    }

    func testAClosedWindowIsReleased() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        try select(run, mira, tomas)
        weak var screen = run.app.screens["modal"]
        weak var host = screen?.editors["comment"]
        XCTAssertNotNil(host)
        try run.tap("sendButton")
        try run.settle("released") { screen == nil && host == nil }
    }

    func testAChatForPremiumUsersExplainsItself() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        XCTAssertEqual(run.app.screens["modal"]?.send("premiumRequired", [["peerId": .string(String(tomas.toInt64())), "tokenTitle": "Tomas"]]), true)
        try shows(run, notice: try XCTUnwrap(run.app.strings.formatted("Peer.Forward.PremiumRequired", [.string("Tomas")])))
        XCTAssertTrue(isOpen(run))
    }

    func testTheSendMenuSendsWithoutSound() throws {
        let run = try SampleApp(self, opensSettings: false), source = try open(run, from: ada)
        try select(run, mira)
        try run.tap("sendButton", button: 1)
        try run.settle("menu") { self.menu(run) == ["silent", "schedule"] }
        try run.pick(run.app.strings.localized("Chat.Send.WithoutSound"))
        try run.settle("message") { self.sent(run, to: self.mira) == [Sent(source: source, isSilent: true)] && !self.isOpen(run) }
    }

    func testTheEmojiButtonAnswersATapAndNotThePointer() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        try select(run, mira)
        try run.settle("emoji button") { run.shows("emojiButton") }
        let area = try XCTUnwrap(run.area("emojiButton"))
        run.app.window?.move(CGPoint(x: area.midX, y: area.midY), held: false)
        run.draw(10)
        XCTAssertEqual(run.dialog, "")
        try run.tap("emojiButton")
        try shows(run, notice: run.app.strings.localized("UserInfo.Entries.Unavailable"))
    }

    func testMarksWarnAboutAChatAndShowItsStatus() throws {
        let run = try SampleApp(self, opensSettings: false)
        let status = PeerEmojiStatus(content: .emoji(fileId: ClientSample.emoji), expirationDate: nil)
        change(run, SamplePeers.user(3, "Tomas Berg", flags: [.isScam]), SamplePeers.user(5, "Noor Haddad", flags: [.isFake]), SamplePeers.user(6, "Oskar Holm", flags: [.isVerified]).withUpdatedEmojiStatus(status))
        _ = try open(run, from: ada)
        for (mark, name) in [("icon.peerScam", "Mark.Scam"), ("icon.peerFake", "Mark.Fake")] {
            XCTAssertEqual(run.area(mark)?.size, CGSize(width: 36, height: 16), mark)
            XCTAssertEqual(run.app.main?.pages.avatars.mark(mark)?.name, name)
        }
        XCTAssertEqual(run.area("peerStatus:\(SamplePeers.id(6).toInt64())")?.size, CGSize(width: 34, height: 16))
    }

    func testArrowsMoveThroughTheListAndReturnPicks() throws {
        let run = try SampleApp(self, opensSettings: false)
        run.size = CGSize(width: 1100, height: 700)
        _ = try open(run, from: ada)
        let list = rows(run), sheet = try XCTUnwrap(run.app.screens["modal"])
        XCTAssertFalse(run.app.window?.editing == true)
        for _ in 0 ... 20 {
            XCTAssertTrue(press("down"))
            run.draw()
        }
        XCTAssertEqual(sheet.value("highlighted").asString, list[20])
        let area = try XCTUnwrap(run.area(list[20])), pane = try XCTUnwrap(run.area("listPane"))
        XCTAssertTrue(pane.insetBy(dx: 0, dy: -1).contains(area), "\(area) in \(pane)")
        while sheet.value("highlighted").asString != row(tomas), press("up") { run.draw() }
        XCTAssertTrue(press("enter"))
        try run.settle("chat") { run.history?.place.peerId == self.tomas }
        XCTAssertFalse(press("down"))
    }

    func testTypingUnderTheWindowDoesNotReachTheDraft() throws {
        let run = try SampleApp(self, opensSettings: false)
        _ = try open(run, from: ada)
        run.draw(5)
        run.type("Tomas")
        run.draw(5)
        XCTAssertEqual(run.app.window?.value("draft").asString, "")
        XCTAssertEqual(run.app.window?.send("escape"), true)
        try run.settle("closed") { !self.isOpen(run) }
        run.draw(5)
        run.type("Hello")
        XCTAssertEqual(run.app.window?.value("draft").asString, "Hello")
    }
}
