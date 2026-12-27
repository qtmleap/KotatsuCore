import Foundation

// Translation of decoded `/socket` messages into `SyncPlayEvent`s.
extension JellyfinSyncPlayService {
    // MARK: - Helpers

    /// Domain + code (or type) only; never the error's description, which can
    /// embed payload fragments.
    static func describe(_ error: Error) -> String {
        if error is DecodingError { return "DecodingError" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    /// Case-insensitive comparison key. UUIDs in dashed or N (32 hex) form map
    /// to the same key; other identifiers compare case-insensitively as-is.
    static func normalizedId(_ id: String) -> String {
        let lower = id.trimmingCharacters(in: .whitespaces).lowercased()
        let undashed = lower.replacingOccurrences(of: "-", with: "")
        if undashed.count == 32, undashed.allSatisfy(\.isHexDigit) { return undashed }
        return lower
    }

    static func isZeroGuid(_ id: String) -> Bool {
        let key = normalizedId(id)
        return key.count == 32 && key.allSatisfy { $0 == "0" }
    }

    /// True when an update/command scoped to `groupId` should be ignored
    /// because it targets a group other than the cached current one. With no
    /// scope or no cached group there is nothing to contradict. While a join is
    /// pending, the confirmed group it would replace is ours as well.
    private func isForeign(_ groupId: String?) -> Bool {
        guard let groupId, !groupId.isEmpty, let current = _currentGroup else { return false }
        return !Self.isSameGroup(groupId, current.id)
            && !(confirmedGroupBehindProvisional.map { Self.isSameGroup(groupId, $0.id) } ?? false)
    }

    /// Re-encodes a polymorphic inner payload only when it is a valid JSON
    /// dictionary (scalars/NSNull would raise an ObjC exception).
    private static func decodeObject<T: Decodable>(_ type: T.Type, from value: Any?) -> T? {
        guard let dict = value as? [String: Any], JSONSerialization.isValidJSONObject(dict),
            let data = try? JSONSerialization.data(withJSONObject: dict)
        else { return nil }
        return try? JellyfinJSON.decoder.decode(T.self, from: data)
    }

    func handleSyncPlayCommand(data: Data) {
        let message: SyncPlayCommandMessageDTO
        do {
            message = try JellyfinJSON.decoder.decode(SyncPlayCommandMessageDTO.self, from: data)
        } catch {
            AppLogger.warning("SyncPlay WS: command decode failed — \(Self.describe(error))")
            return
        }
        guard let cmd = message.data, let commandName = cmd.command else {
            AppLogger.warning("SyncPlay WS: command without payload ignored")
            return
        }
        guard let kind = SyncPlayCommandKind(rawValue: commandName) else {
            logger.debug("Unsupported SyncPlay command ignored")
            return
        }
        if isForeign(cmd.groupId) {
            logger.debug("Foreign-group SyncPlay command ignored")
            return
        }
        confirmProvisionalGroup(scope: cmd.groupId)
        AppLogger.info("SyncPlay WS SendCommand: \(kind.rawValue)")
        eventContinuation.yield(
            .command(
                SyncPlayCommand(
                    kind: kind,
                    groupId: cmd.groupId,
                    playlistItemId: cmd.playlistItemId,
                    positionSeconds: cmd.positionTicks.map { TimeInterval($0) / 10_000_000 },
                    when: cmd.when,
                    emittedAt: cmd.emittedAt
                )))
    }

    func handleSyncPlayGroupUpdate(data: Data) {
        // The `Data` field of a GroupUpdate is polymorphic on its inner
        // `Type`, so we walk it via JSONSerialization to avoid modelling
        // every variant, type-guarding each inner payload.
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let update = root["Data"] as? [String: Any],
            let type = update["Type"] as? String
        else {
            AppLogger.warning("SyncPlay WS: malformed GroupUpdate ignored")
            return
        }
        let outerGroupId = update["GroupId"] as? String

        AppLogger.info("SyncPlay WS GroupUpdate: \(type)")
        if ["UserJoined", "UserLeft", "PlayQueue", "StateUpdate"].contains(type) {
            confirmProvisionalGroup(scope: outerGroupId)
        }
        switch type {
        case "GroupJoined":
            guard let dto = Self.decodeObject(SyncPlayGroupInfoDTO.self, from: update["Data"]),
                !dto.groupId.isEmpty
            else {
                AppLogger.warning("SyncPlay WS: malformed GroupJoined ignored")
                return
            }
            if let outerGroupId, !outerGroupId.isEmpty,
                Self.normalizedId(outerGroupId) != Self.normalizedId(dto.groupId)
            {
                AppLogger.warning("SyncPlay WS: GroupJoined identity mismatch ignored")
                return
            }
            let group = dto.toDomain()
            noteJoinAccepted(id: group.id)
            noteJoinedDuringCreation(group, serverName: dto.groupName)
            _currentGroup = group
            eventContinuation.yield(.groupChanged(group))
        case "GroupLeft", "NotInGroup", "GroupDoesNotExist":
            // Scoped to the current group; foreign ones are ignored, except that
            // a confirmed membership which ended can no longer be restored.
            let scope = outerGroupId ?? (type == "GroupLeft" ? update["Data"] as? String : nil)
            forgetConfirmedGroupBehindProvisional(scope: scope)
            if type == "GroupDoesNotExist",
                handleJoinRefused(scope: outerGroupId, reason: .groupDoesNotExist)
            {
                return
            }
            // Membership-ending (GroupLeft) or rejection (stale state).
            if type == "NotInGroup", let scope, !scope.isEmpty,
                Self.isZeroGuid(scope)
            {
                // A session rejection carries an all-zero GUID instead of the
                // group id. Honour it only after an action was dispatched with
                // the cached membership and current allocated socket.
                guard _currentGroup != nil, hasGroupActionOnCurrentSocket else {
                    logger.debug("Unscoped NotInGroup ignored")
                    return
                }
            } else if isForeign(scope) {
                logger.debug("Foreign-group \(type, privacy: .public) ignored")
                return
            }
            _currentGroup = nil
            eventContinuation.yield(.disconnected)
        case "UserJoined":
            guard !isForeign(outerGroupId) else { return }
            if let username = update["Data"] as? String {
                eventContinuation.yield(
                    .participantJoined(
                        SyncPlayParticipant(id: username, userName: username, isOnline: true)
                    ))
            }
        case "UserLeft":
            guard !isForeign(outerGroupId) else { return }
            if let username = update["Data"] as? String {
                eventContinuation.yield(.participantLeft(username))
            }
        case "PlayQueue":
            handlePlayQueue(update: update, groupId: outerGroupId)
        case "StateUpdate":
            // Diagnostic only: state changes reach us as SyncPlayCommand
            // messages. Never translated to stop/close.
            if let state = update["Data"] as? [String: Any] {
                let s = (state["State"] as? String) ?? "?"
                let r = (state["Reason"] as? String) ?? "?"
                logger.debug(
                    "SyncPlay StateUpdate state=\(s, privacy: .public) reason=\(r, privacy: .public)"
                )
            } else {
                logger.debug("SyncPlay StateUpdate with malformed payload")
            }
        case "LibraryAccessDenied":
            // Only ever answers a join, so it does not end a confirmed membership.
            logger.warning("SyncPlay library access denied")
            handleJoinRefused(scope: outerGroupId, reason: .accessDenied)
        default:
            logger.debug("Unsupported GroupUpdate type ignored")
        }
    }

    private func handlePlayQueue(update: [String: Any], groupId: String?) {
        if isForeign(groupId) {
            logger.debug("Foreign-group PlayQueue ignored")
            return
        }
        guard let dto = Self.decodeObject(PlayQueueUpdateDTO.self, from: update["Data"]),
            let playlist = dto.playlist,
            let idx = dto.playingItemIndex
        else {
            AppLogger.warning("SyncPlay WS: malformed PlayQueue ignored")
            return
        }
        var itemId: String?
        var playlistItemId: String?
        if idx == -1 || (playlist.isEmpty && idx == 0) {
            // Valid queue with no current item.
        } else if playlist.indices.contains(idx) {
            itemId = playlist[idx].itemId
            playlistItemId = playlist[idx].playlistItemId
        } else {
            AppLogger.warning("SyncPlay WS: PlayQueue index out of range ignored")
            return
        }
        eventContinuation.yield(
            .queueChanged(
                SyncPlayQueueUpdate(
                    groupId: groupId,
                    itemId: itemId,
                    playlistItemId: playlistItemId,
                    startPositionSeconds: TimeInterval(dto.startPositionTicks ?? 0) / 10_000_000,
                    isPlaying: dto.isPlaying ?? false,
                    reason: dto.reason,
                    lastUpdate: dto.lastUpdate
                )))
    }
}
