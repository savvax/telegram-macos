import Postbox
import TelegramCore
import RepliesPeerIds

private let banSendMediaSubFlags: TelegramChatBannedRightsFlags = [
    .banSendPhotos,
    .banSendVideos,
    .banSendGifs,
    .banSendMusic,
    .banSendFiles,
    .banSendVoice,
    .banSendInstantVideos,
    .banEmbedLinks,
    .banSendPolls,
    .banSendReactions,
]

let sendingRightsFlags: TelegramChatBannedRightsFlags = [
    .banSendText,
    .banSendInstantVideos,
    .banSendVoice,
    .banSendPhotos,
    .banSendVideos,
    .banSendStickers,
    .banSendGifs,
    .banSendPolls,
    .banSendFiles,
    .banSendInline,
    .banSendMusic
]

public func canBypassChatRestrictions(_ cachedData: CachedPeerData?) -> Bool {
    guard let cachedData = cachedData as? CachedChannelData,
          let required = cachedData.boostsToUnrestrict, required > 0,
          let applied = cachedData.appliedBoosts else {
        return false
    }
    return applied >= required
}

public extension TelegramChannel {
    func canSendSomething(ignoreDefault: Bool = false) -> Bool {
        if case .broadcast = self.info {
            return hasPermission(.sendSomething)
        }
        if self.flags.contains(.isCreator) || self.adminRights != nil {
            return true
        }
        let defaultFlags: TelegramChatBannedRightsFlags = ignoreDefault ? [] : self.defaultBannedRights?.flags ?? []
        let flags = defaultFlags.union(self.bannedRights?.flags ?? [])
        return flags.intersection(sendingRightsFlags) != sendingRightsFlags
    }
}

func sendingRight(for media: Media) -> TelegramChatBannedRightsFlags? {
    switch media {
    case is TelegramMediaPoll: return .banSendPolls
    case is TelegramMediaImage: return .banSendPhotos
    case let file as TelegramMediaFile where file.isSticker || file.isAnimatedSticker || file.isVideoSticker: return .banSendStickers
    case let file as TelegramMediaFile where file.isAnimated && file.isVideo: return .banSendGifs
    case let file as TelegramMediaFile where file.isMusic: return .banSendMusic
    case let file as TelegramMediaFile where file.isVoice: return .banSendVoice
    case let file as TelegramMediaFile where file.isInstantVideo: return .banSendInstantVideos
    case let file as TelegramMediaFile: return file.isVideo ? .banSendVideos : .banSendFiles
    default: return nil
    }
}

private func isAllowed(_ media: Media, for peer: Peer, cachedData: CachedPeerData? = nil) -> Bool {
    sendingRight(for: media).map { bannedPermission(from: peer, for: $0, cachedData: cachedData) == nil } ?? true
}

public func bannedPermission(from peer: Peer?, for flags: TelegramChatBannedRightsFlags, cachedData: CachedPeerData? = nil) -> (until: Int32, personal: Bool)? {
    guard let peer = peer else {
        return nil
    }
    let ignoreDefault = canBypassChatRestrictions(cachedData)
    let get: (TelegramChatBannedRightsFlags) -> (Int32, Bool)? = { flags in
        if let channel = peer as? TelegramChannel {
            return channel.hasBannedPermission(flags, ignoreDefault: ignoreDefault)
        } else if let group = peer as? TelegramGroup {
            return group.hasBannedPermission(flags) ? (Int32.max, false) : nil
        } else {
            return nil
        }
    }
    if let banned = get(flags) {
        return banned
    }
    if flags.rawValue != 0, (flags.rawValue & (flags.rawValue - 1)) == 0, banSendMediaSubFlags.contains(flags) {
        return get(.banSendMedia)
    }
    return nil
}

public extension Peer {
    func canSendMessage(_ isThreadMode: Bool = false, media: Media? = nil, threadData: MessageHistoryThreadData? = nil, cachedData: CachedPeerData? = nil) -> Bool {
        if self.id == RepliesPeerIds.current {
            return false
        }
        if let channel = self as? TelegramChannel {
            if case .broadcast(_) = channel.info {
                if let media = media, channel.hasPermission(.sendSomething) {
                    return isAllowed(media, for: channel, cachedData: cachedData)
                } else {
                    return channel.hasPermission(.sendText)
                }
            } else if case .group = channel.info {
                
                if let data = threadData {
                    if data.isClosed, channel.adminRights == nil && !channel.flags.contains(.isCreator) && !data.isOwnedByMe {
                        return false
                    }
                }
                
                let ignoreDefault = canBypassChatRestrictions(cachedData)
                let canSend: () -> Bool = {
                    if let media = media {
                        return channel.canSendSomething(ignoreDefault: ignoreDefault) && isAllowed(media, for: channel, cachedData: cachedData)
                    }
                    return channel.hasPermission(.sendText, ignoreDefault: ignoreDefault)
                }
                
                switch channel.participationStatus {
                case .member:
                    return canSend()
                case .left:
                    if isThreadMode {
                        return canSend()
                    }
                    return false
                case .kicked:
                    return false
                }
            }
        } else if let group = self as? TelegramGroup {
            if let media = media {
                return group.membership == .Member && group.hasPermission(.sendSomething) && isAllowed(media, for: group)
            }
            return group.membership == .Member && !group.hasBannedPermission(.banSendText)
        } else if let secret = self as? TelegramSecretChat {
            switch secret.embeddedState {
            case .terminated:
                return false
            case .handshake:
                return false
            default:
                return true
            }
        }
        
        return true
    }
}
