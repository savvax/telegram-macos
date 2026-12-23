import Foundation
import LoomCore
import LoomTelegramAPI
import Postbox
import SwiftSignalKit
import TelegramCore

final class ClientShare: LoomShareHost {
    private typealias Presence = (status: String, isActive: Bool)
    private typealias Delivery = (id: PeerId, name: String, messages: [EnqueueMessage])

    let shareHasFolders = true
    let shareHasLink = false
    let shareIsSelectCallback = false
    let shareIsDelivery = false
    let shareDefaultSelectedIds: [Int64] = []
    let shareExcludedPeerIds: Set<Int64> = []
    let shareTopItems: (topSeparator: String, bottomSeparator: String, selectable: Bool, items: [(peer: Any, status: String?)])? = nil
    let shareAIFolderId = Int32.min
    let shareAIFolderTitle = ""

    private let messages: [Message]
    private let account: Account
    private let labels: ClientLabels
    private let avatars: ClientAvatars
    private let prepare: (PeerAndThreadId, Updated_ChatTextInputState?) -> Void
    private weak var pages: ClientPages?
    private weak var screen: Screen?
    private lazy var composer = ClientComposer { [weak self] in self?.screen?.write($0, to: "comment") }
    private var peers: [Int64: Peer] = [:]
    private var icons: [String: String] = [:]
    private var failed = ""
    private var isSending = false
    private var period: Int32?

    init(_ messages: [Message], pages: ClientPages, prepare: @escaping (PeerAndThreadId, Updated_ChatTextInputState?) -> Void) {
        self.messages = messages.sorted { $0.id < $1.id }
        (self.pages, self.prepare) = (pages, prepare)
        (account, labels, avatars) = (pages.account.account, pages.labels, pages.avatars)
    }

    func show() {
        guard let pages else { return }
        let folders = pages.account.folders.backend
        var hooks = folders.hooks
        hooks.hostObject = { [self] _, _ in self }
        hooks.context = (nil, account.network.globalTimeDifference)
        let backend = ClientFolderSharing.Backend(LoomAppDataAccountBackend(folders.engine, hooks), avatars)
        let state: [String: Value] = ["isForward": true, "multipleSelection": false, "messagesCount": .int(messages.count), "placeholderKey": "ShareModal.Search.ForwardPlaceholder"]
        let screen = pages.make("share.modal", state, backend: backend) { [self] libraries in
            libraries.implementAction("ui.menu") { arguments, call in
                guard arguments.count > 1, let name = arguments[0].asString, let items = arguments[1].asList else { return }
                self.pages?.choose(items) { call.send(name, [$0]) }
            }
            libraries.implementAction("ui.revealMinimal") { arguments, call in
                guard let screen = call.origin as? Screen, let row = screen.accessNodes().first(where: { $0.element.style.id == arguments.first?.asString }) else { return }
                screen.perform(row, .reveal, value: 0, text: "")
            }
            libraries.implementAction("ui.info") { arguments, _ in self.tell(arguments.first?.asString ?? "", title: self.failed) }
        }
        guard let screen else { return }
        self.screen = screen
        screen.editors["comment"] = composer
        screen.draw { [weak screen, weak pages, self] in draw($0, $1, $2, on: screen) || avatars.draw($0, $1, $2, on: screen) || pages?.emoji($0, $1, $2, screen) == true }
        pages.show(screen, size: CGSize(width: 360, height: 600), isBare: true)
    }

    private func draw(_ name: String, _ canvas: Canvas, _ rect: CGRect, on screen: Screen?) -> Bool {
        if let icon = icons[name] { return pages?.icon(icon, canvas, rect, screen) == true }
        let parts = name.split(separator: ":")
        guard parts.count > 1, parts[0] == "peerStatus", let peer = Int64(parts[1]).flatMap({ peers[$0] }) else { return false }
        guard let file = parts.last == "left" ? peer.verificationIconFileId : peer.emojiStatus?.fileId else { return false }
        let side = rect.height
        if rect.width > side { _ = avatars.draw(name, canvas, CGRect(x: rect.minX, y: rect.minY, width: side, height: side), on: screen) }
        return pages?.media?.custom(String(file), canvas, CGRect(x: rect.maxX - side, y: rect.minY, width: side, height: side), on: screen) == true
    }

    private func tell(_ text: String, title: String = "") { pages?.ask(ClientDialog(title: title, text: text, single: true)) }

    private func canReceive(_ peer: Peer) -> Bool {
        (peer.id.namespace != Namespaces.Peer.SecretChat || !messages.contains { $0.attributes.contains { $0 is RichTextMessageAttribute } })
            && messages.allSatisfy { peer.canSendMessage(media: $0.media.first) }
    }

    func shareObserveAITargets(_ update: @escaping ([(id: Int32, title: String, status: String, peer: Any, date: Int32, badge: Bool)]) -> Void) -> () -> Void {
        update([])
        return {}
    }

    func shareFilterId(_ filter: Any) -> Int32 {
        if case let .filter(id, _, _, _)? = filter as? ChatListFilter { return id }
        return -1
    }

    func shareCanDisplayPeer(_ peer: Any) -> Bool { peer is TelegramCommunity || shareCanPerformToCommunityChild(peer) }

    func shareCanPerformToCommunityChild(_ peer: Any) -> Bool { (peer as? Peer).map(canReceive) ?? false }

    func shareFormatPresence(_ view: Any) -> Any? {
        guard let view = view as? PeerView, let peer = peerViewMainPeer(view), !(peer is TelegramCommunity) else { return nil }
        return (status: peer.isMonoForum ? labels.text("Peer.Status.channel") : labels.status(view), isActive: labels.isOnline(view)) as Presence
    }

    func sharePeerDisplay(_ peer: Any, rendered: Any?, presence: Any?, autoDeletion: Int32?) -> (title: String, tokenTitle: String, status: String, statusActive: Bool, isForum: Bool, countsTowardLimit: Bool) {
        guard let peer = peer as? Peer else { return ("", "", "", false, false, true) }
        let channel = peer as? TelegramChannel, presence = presence as? Presence, firstName = (peer as? TelegramUser)?.firstName ?? ""
        let title = labels.title(peer.isMonoForum ? (rendered as? RenderedPeer)?.chatOrMonoforumMainPeer ?? peer : peer)
        let isDirect = peer.isMonoForum && (channel?.adminRights?.rights.contains(.canManageDirect) ?? channel?.flags.contains(.isCreator)) == true
        return (title, firstName.isEmpty ? labels.title(peer) : firstName, peer.id == account.peerId ? labels.text("Forward.ToSavedMessages") : presence?.status ?? "", presence?.isActive == true,
                channel?.flags.contains(.isForum) == true || isDirect, true)
    }

    func shareFilterStrangers(_ remote: [Any], query: String) -> [Any] { [] }

    func shareIsSavedMessagesQuery(_ query: String) -> Bool { labels.text("Peer.SavedMessages").lowercased().hasPrefix(query.lowercased()) }

    func shareUpdateAvatars(_ peers: [Any]) {
        for case let peer as Peer in peers {
            self.peers[peer.id.toInt64()] = peer
            _ = avatars.name(peer)
        }
    }

    func shareRegisterTopicIcon(key: String, fileId: Int64?, title: String, iconColor: Int32, isGeneral: Bool) { icons["share:topic:" + key] = "chatlist-topic:0:\(fileId ?? 0):\(iconColor):\(isGeneral ? 1 : 0):\(title)" }

    func shareSearchUsed() {}

    func shareCopyLink() {}

    func shareLimitReached() {}

    func shareNavigated(_ kind: String) {}

    func shareResetPending() {}

    func sharePremiumRequired(peerId: Int64, text: String, button: String) { tell(text) }

    func shareSendToAI(targetId: Int32, comment: String) -> Bool { false }

    func sharePickScheduleDate(_ done: @escaping (Int) -> Void) {
        pages?.schedule(account.peerId, isSeen: false) { [self] time in
            period = time.period
            done(Int(time.time ?? 0))
        }
    }

    func shareShowEmoji(elementId: String, call: LoomCall, picked: @escaping (String, String?) -> Void) {
        (call.origin as? Screen)?.change(0) { [pages] in if $0.isHandlingDirectInput { pages?.unavailable() } }
    }

    func shareTooltip(elementId: String, text: String, target: String?, call: LoomCall) { tell(text) }

    func shareUpdateMentions(text: String, entities: Value, peerIds: [Int64], anchorId: String, call: LoomCall, picked: @escaping (String, Value) -> Void) {}

    func shareSelectRecipient(peerId: Int64, threadId: Int64?, comment: String, entities: Value, activation: String, paidStars: [Int64: Int64], balance: Int64?, reply: @escaping (String) -> Void) {
        let id = PeerId(peerId), peer = peers[peerId]
        if refusesPoll([peerId]) { return reply("error") }
        if id == account.peerId { return send([id], [:], at: .now, reply) }
        reply("done")
        prepare(PeerAndThreadId(peerId: id, threadId: threadId), comment.isEmpty || peer?.canSendMessage() == false ? nil : composer.input)
    }

    func shareSubmit(peerIds: [Int64], threadIds: [Int64: Int64], comment: String, entities: Value, mode: String, scheduleTimestamp: Int, activation: String, paidStars: [Int64: Int64],
                     blocked: (failedIds: [String], target: String, targetId: String, waitSeconds: Int32?, blocker: String)?, restrictionPeerIds: [Int64], balance: Int64?, reply: @escaping (Value) -> Void) {
        let time = mode == "schedule" ? ClientSendTime(time: Int32(scheduleTimestamp), period: period) : mode == "silent" ? .silent : .now, finish: (String) -> Void = { reply(["status": .string($0)]) }
        if let blocked {
            return reply(["status": "blocked", "failedIds": .list(blocked.failedIds.map(Value.string)), "target": .string(blocked.target), "targetId": .string(blocked.targetId), "waitSeconds": blocked.waitSeconds.map { .int(Int($0)) } ?? .null])
        }
        if peerIds.count == 1, time == .now {
            return shareSelectRecipient(peerId: peerIds[0], threadId: threadIds[peerIds[0]], comment: comment, entities: entities, activation: activation, paidStars: paidStars, balance: balance, reply: finish)
        }
        if let id = peerIds.first(where: { paidStars[$0] != nil }) {
            tell(labels.text("Chat.Empty.PaidMessage", labels.title(peers[id]), labels.money(paidStars[id] ?? 0, "XTR")))
            return finish("error")
        }
        if refusesPoll(peerIds) { return finish("error") }
        send(peerIds.map { PeerId($0) }, threadIds, at: time, finish)
    }

    private func refusesPoll(_ ids: [Int64]) -> Bool {
        guard messages.contains(where: { ($0.media.first as? TelegramMediaPoll)?.publicity == .public }) else { return false }
        guard ids.contains(where: { if case .broadcast? = (peers[$0] as? TelegramChannel)?.info { true } else { false } }) else { return false }
        tell(labels.text("Poll.Forward.Error"))
        return true
    }

    private func send(_ ids: [PeerId], _ threads: [Int64: Int64], at time: ClientSendTime, _ reply: @escaping (String) -> Void) {
        guard !isSending else { return reply("cancelled") }
        isSending = true
        let account = account, sources = messages.map(\.id), written = composer.input.formatted
        let deliveries = account.postbox.transaction { [self] transaction -> [Delivery]? in
            guard ClientHistory.canForward(sources, transaction) else { return nil }
            return ids.map { id in
                let peer = transaction.getPeer(id), name = labels.title(peer), thread = threads[id.toInt64()]
                guard let peer, canReceive(peer) else { return (id, name, []) }
                var attributes = time.attributes
                if let sender = (transaction.getPeerCachedData(peerId: id) as? CachedChannelData)?.sendAsPeerId { attributes.append(SendAsMessageAttribute(peerId: sender)) }
                let texts = written.text.isEmpty || !peer.canSendMessage() ? [] : ClientHistory.texts(ClientFormatting.split(written), threadId: thread, attributes: attributes)
                return (id, name, texts + ClientHistory.forwards(sources, threadId: thread, attributes: attributes))
            }
        }
        let refused = deliveries |> mapToSignal { deliveries -> Signal<[String]?, NoError> in
            guard let deliveries else { return .single(nil) }
            return combineLatest(deliveries.map { delivery -> Signal<String?, NoError> in
                guard !delivery.messages.isEmpty else { return .single(delivery.name) }
                return enqueueMessages(account: account, peerId: delivery.id, messages: delivery.messages) |> take(1) |> map { $0.isEmpty || $0.contains(nil) ? delivery.name : nil }
            }) |> map { $0.compactMap { $0 } }
        }
        let _ = (refused |> deliverOnMainQueue).start(next: { [self] refused in
            isSending = false
            guard let refused else { return reply("failed") }
            failed = refused.joined(separator: ", ")
            if refused.isEmpty { pages?.toast(labels.text("StoryPrivacy.Save.Repost")) }
            reply(refused.isEmpty ? "done" : "incomplete")
        })
    }
}
