import Foundation

// Joining a group. A 204 also answers joins the server refuses over the socket,
// so the membership stays provisional until a frame sent to members confirms it.
// The list only describes the group: it neither confirms nor undoes the join.
extension JellyfinSyncPlayService {
    public func availableGroups() async throws -> [SyncPlayGroup] {
        let epoch = provisionalEpoch
        let groups = try await listGroups()
        if let epoch, epoch == provisionalEpoch, epoch == membershipEpoch {
            updateProvisionalGroup(from: groups, epoch: epoch)
        }
        return groups
    }

    /// Throws only when the server did not accept the request. The group is
    /// published as provisional, by its id alone if it cannot be described yet.
    /// A list may describe it, but only a frame sent to members confirms it.
    public func joinGroup(id: String) async throws {
        let epoch = beginMembershipChange()
        let priorJoinedCount = groupJoinedCount
        let priorRefusedCount = joinRefusedCount(for: id)
        hasGroupActionOnCurrentSocket = false
        _ = try await http.send(SyncPlayJoinRequest(groupId: id))
        guard commitMembershipChange(epoch) else { return }

        var groups: [SyncPlayGroup]?
        do {
            groups = try await listGroups()
        } catch {
            AppLogger.warning(
                "SyncPlay: joined, but the group list is unavailable — \(Self.describe(error))")
        }
        guard membershipEpoch == epoch else { return }

        let isInGroup = _currentGroup.map { Self.isSameGroup($0.id, id) } ?? false
        // `GroupJoined` frames arrive in the order the server applied them. If
        // one came in meanwhile and we are not in this group, it was overtaken.
        let isOvertaken = groupJoinedCount != priorJoinedCount && !isInGroup
        // The list is public: naming the group does not contradict a refusal.
        let isRefused = joinRefusedCount(for: id) != priorRefusedCount
        if isOvertaken || isRefused {
            // The frames already left the membership as the server has it.
        } else {
            // A member frame may have confirmed the join while the list loaded,
            // and rejoining a group does not put a confirmed membership in doubt.
            let isConfirmed = isInGroup && provisionalEpoch == nil
            let listed = groups?.first { Self.isSameGroup($0.id, id) }
            if let listed {
                publish(listed)
            } else if groups == nil, !isInGroup {
                publish(SyncPlayGroupInfoDTO.placeholder(id: id))
            }
            // Last, because publishing resets it.
            if !isConfirmed, let current = _currentGroup, Self.isSameGroup(current.id, id) {
                provisionalEpoch = epoch
            }
        }
        ensureSocketConnected()
        scheduleClockSync()
    }

    /// Drops a provisional group whose join the server turns out to have
    /// refused. A missing group is reported with an all-zero id.
    /// - Returns: whether the frame was about the provisional group.
    @discardableResult
    func dropRefusedProvisionalGroup(scope: String?) -> Bool {
        guard provisionalEpoch != nil, let current = _currentGroup else { return false }
        if let scope, !scope.isEmpty, !Self.isZeroGuid(scope),
            !Self.isSameGroup(scope, current.id)
        {
            return false
        }
        dropProvisionalGroup()
        return true
    }

    /// Records a frame that refuses a join. `scope` is the group it names, if any.
    func noteJoinRefused(scope: String?) {
        joinRefusedCounts[Self.refusalKey(scope), default: 0] += 1
    }

    /// Ends the provisional state of the current group once the server sends
    /// something that only its members receive.
    func confirmProvisionalGroup(scope: String?) {
        guard let scope, let current = _currentGroup, Self.isSameGroup(scope, current.id)
        else { return }
        provisionalEpoch = nil
    }

    // MARK: - Helpers

    /// How often a join of this group may have been refused so far, including
    /// refusals that do not name their group.
    private func joinRefusedCount(for id: String) -> UInt64 {
        joinRefusedCounts[Self.refusalKey(id), default: 0] + joinRefusedCounts["", default: 0]
    }

    private static func refusalKey(_ scope: String?) -> String {
        guard let scope, !isZeroGuid(scope) else { return "" }
        return normalizedId(scope)
    }

    private func listGroups() async throws -> [SyncPlayGroup] {
        // Piggy-back on the periodic /List poll to keep the WebSocket alive.
        // Jellyfin's group broadcast targets the SessionIds that were
        // registered when /SyncPlay/Join arrived; if our WS wasn't already
        // connected at that moment the server may not associate later WS
        // traffic with the group, and we'd silently miss every
        // SyncPlayGroupUpdate. Opening the socket up-front avoids that
        // ordering trap. A poll must not cut a pending backoff short, though.
        ensureSocketConnected(cancelPendingReconnect: false)
        return try await http.send(SyncPlayListRequest()).map { $0.toDomain() }
    }

    /// A list requested after the join can describe the group, or show that it
    /// is gone. It is public, so it cannot tell whether we are a member.
    private func updateProvisionalGroup(from groups: [SyncPlayGroup], epoch: UInt64) {
        guard let current = _currentGroup else { return }
        if let group = groups.first(where: { Self.isSameGroup($0.id, current.id) }) {
            guard group != current else { return }
            publish(group)
            provisionalEpoch = epoch
        } else {
            dropProvisionalGroup()
        }
    }

    private func dropProvisionalGroup() {
        _currentGroup = nil
        cancelReconnect()
        eventContinuation.yield(.disconnected)
    }

    private func publish(_ group: SyncPlayGroup) {
        _currentGroup = group
        eventContinuation.yield(.groupChanged(group))
    }

    private static func isSameGroup(_ lhs: String, _ rhs: String) -> Bool {
        normalizedId(lhs) == normalizedId(rhs)
    }
}

extension SyncPlayGroupInfoDTO {
    /// A group of which only the id is known.
    fileprivate static func placeholder(id: String) -> SyncPlayGroup {
        SyncPlayGroupInfoDTO(
            groupId: id, groupName: nil, state: nil, participants: nil, lastUpdatedAt: nil
        ).toDomain()
    }
}
