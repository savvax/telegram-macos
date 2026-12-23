import Postbox
import TelegramCore
import LocalizedDateFormatting

public let internal_allPossibleGroupPermissionList: [(TelegramChatBannedRightsFlags, TelegramChannelPermission)] = [
    (.banSendText, .banMembers),
    (.banSendMedia, .banMembers),
    (.banSendPhotos, .banMembers),
    (.banSendVideos, .banMembers),
    (.banSendGifs, .banMembers),
    (.banSendMusic, .banMembers),
    (.banSendFiles, .banMembers),
    (.banSendVoice, .banMembers),
    (.banSendInstantVideos, .banMembers),
    (.banEmbedLinks, .banMembers),
    (.banSendPolls, .banMembers),
    (.banSendReactions, .banMembers),
    (.banAddMembers, .banMembers),
    (.banPinMessages, .pinMessages),
    (.banEditRank, .banMembers),
    (.banManageTopics, .manageTopics),
    (.banChangeInfo, .changeInfo)
]

public func checkMediaPermission(_ media: Media, for peer: Peer?, cachedData: CachedPeerData? = nil) -> String? {
    sendingRight(for: media).flatMap { permissionText(from: peer, for: $0, cachedData: cachedData) }
}

public func permissionText(from peer: Peer?, for flags: TelegramChatBannedRightsFlags, cachedData: CachedPeerData? = nil) -> String? {
    guard let (untilDate, personal) = bannedPermission(from: peer, for: flags, cachedData: cachedData) else { return nil }
    func text(_ until: (String) -> String, _ forever: @autoclosure () -> String, _ standard: @autoclosure () -> String) -> String {
        guard personal else { return standard() }
        guard untilDate != 0, untilDate != Int32.max else { return forever() }
        return until(LocalizedDateFormatting.stringForFullDate(timestamp: untilDate))
    }
    switch flags {
    case .banSendText:
        return text(L.channel.persmissionDeniedSendMessagesUntil, L.channel.persmissionDeniedSendMessagesForever, L.channel.persmissionDeniedSendMessagesDefaultRestrictedText)
    case .banSendStickers:
        return text(L.channel.persmissionDeniedSendStickersUntil, L.channel.persmissionDeniedSendStickersForever, L.channel.persmissionDeniedSendStickersDefaultRestrictedText)
    case .banSendGifs:
        return text(L.channel.persmissionDeniedSendGifsUntil, L.channel.persmissionDeniedSendGifsForever, L.channel.persmissionDeniedSendGifsDefaultRestrictedText)
    case .banSendMedia:
        return text(L.channel.persmissionDeniedSendMediaUntil, L.channel.persmissionDeniedSendMediaForever, L.channel.persmissionDeniedSendMediaDefaultRestrictedText)
    case .banSendPolls:
        return text(L.channel.persmissionDeniedSendPollUntil, L.channel.persmissionDeniedSendPollForever, L.channel.persmissionDeniedSendPollDefaultRestrictedText)
    case .banSendInline:
        return text(L.channel.persmissionDeniedSendInlineUntil, L.channel.persmissionDeniedSendInlineForever, L.channel.persmissionDeniedSendInlineDefaultRestrictedText)
    case .banSendVoice:
        return text(L.channel.persmissionDeniedSendVoiceUntil, L.channel.persmissionDeniedSendVoiceForever, L.channel.persmissionDeniedSendVoiceDefaultRestrictedText)
    case .banSendInstantVideos:
        return text(L.channel.persmissionDeniedSendInstantVideoUntil, L.channel.persmissionDeniedSendInstantVideoForever, L.channel.persmissionDeniedSendInstantVideoDefaultRestrictedText)
    case .banSendVideos:
        return text(L.channel.persmissionDeniedSendVideoUntil, L.channel.persmissionDeniedSendVideoForever, L.channel.persmissionDeniedSendVideoDefaultRestrictedText)
    case .banSendPhotos:
        return text(L.channel.persmissionDeniedSendPhotoUntil, L.channel.persmissionDeniedSendPhotoForever, L.channel.persmissionDeniedSendPhotoDefaultRestrictedText)
    case .banSendFiles:
        return text(L.channel.persmissionDeniedSendFileUntil, L.channel.persmissionDeniedSendFileForever, L.channel.persmissionDeniedSendFileDefaultRestrictedText)
    case .banSendMusic:
        return text(L.channel.persmissionDeniedSendMusicUntil, L.channel.persmissionDeniedSendMusicForever, L.channel.persmissionDeniedSendMusicDefaultRestrictedText)
    default:
        return nil
    }
}

public extension Peer {
    func textSendingRights(cachedData: CachedPeerData?, isPremiumRequired: Bool) -> TextSendingRights {
        let ignoreDefault = canBypassChatRestrictions(cachedData)
        if let channel = self as? TelegramChannel, case .group = channel.info, channel.participationStatus == .member {
            if channel.flags.contains(.isGigagroup), channel.adminRights == nil, !channel.flags.contains(.isCreator) {
                return TextSendingRights(canSend: false, reason: L.chat.gigagroupHelp)
            }
            if !channel.hasPermission(.sendText, ignoreDefault: ignoreDefault) {
                return TextSendingRights(canSend: false, reason: permissionText(from: channel, for: .banSendText, cachedData: cachedData)
                    ?? L.channel.persmissionDeniedSendMessagesDefaultRestrictedText)
            }
        } else if let group = self as? TelegramGroup, group.membership == .Member, group.hasBannedPermission(.banSendText) {
            return TextSendingRights(canSend: false, reason: permissionText(from: group, for: .banSendText)
                ?? L.channel.persmissionDeniedSendMessagesDefaultRestrictedText)
        }
        let isBlocked = (cachedData as? CachedUserData)?.isBlocked ?? false
        guard !isBlocked, !isPremiumRequired, canSendMessagesToPeer(EnginePeer(self), ignoreDefault: ignoreDefault),
              canSendMessage(false, cachedData: cachedData) else {
            return TextSendingRights(canSend: false, reason: nil)
        }
        return TextSendingRights(canSend: true, reason: nil)
    }
}

public struct TextSendingRights: Equatable {
    public let canSend: Bool
    public let reason: String?

    public init(canSend: Bool, reason: String?) {
        self.canSend = canSend
        self.reason = reason
    }
}
