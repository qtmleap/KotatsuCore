import Foundation

/// A join the server has neither confirmed nor refused. It outlives `joinGroup`,
/// whether or not a group was published for it, because the refusal may come later.
struct SyncPlayUnresolvedJoin {
    struct Refusal {
        /// The normalized id of the group the frame named, if any.
        let scope: String?
        let reason: SyncPlayRejectionReason
    }

    let groupId: String
    /// Claimed while `joinGroup` was running, which throws it.
    var refusal: Refusal?
    /// Set once `joinGroup` returned; a refusal is reported by event from then on.
    var expiry: ContinuousClock.Instant?
}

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

    /// Throws when the server did not accept the request, or refused the join over
    /// the socket meanwhile. A join that a newer change superseded returns quietly.
    /// The group is published as provisional, by its id alone if it cannot be
    /// described yet. A list may describe it, but only a frame sent to members
    /// confirms it.
    public func joinGroup(id: String) async throws {
        let epoch = beginMembershipChange()
        pendingMembershipRequests += 1
        defer { pendingMembershipRequests -= 1 }
        hasGroupActionOnCurrentSocket = false
        // The refusal and `GroupJoined` only ever come over the socket.
        await prepareSocket(for: epoch)
        try Task.checkCancellation()
        guard isNewestMembershipChange(epoch) else { return }

        // Not before the wait: frames until here are about earlier requests.
        let priorJoinedCount = groupJoinedCount
        unresolvedJoins[epoch] = SyncPlayUnresolvedJoin(groupId: id)
        do {
            _ = try await http.send(SyncPlayJoinRequest(groupId: id))
        } catch {
            // If the server did not carry out this join, a refusal it claimed was
            // meant for an older one.
            if let refusal = unresolvedJoins.removeValue(forKey: epoch)?.refusal,
                Self.isFailureStatus(error)
            {
                handleJoinRefused(scope: refusal.scope, reason: refusal.reason)
            }
            throw error
        }
        guard commitMembershipChange(epoch) else {
            unresolvedJoins[epoch] = nil
            return
        }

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
        let refusal = unresolvedJoins[epoch]?.refusal
        if isOvertaken || refusal != nil {
            // The frames already left the membership as the server has it. A
            // group still provisional from an earlier join stays pollable.
            if provisionalEpoch != nil { provisionalEpoch = epoch }
        } else {
            // A member frame may have confirmed the join while the list loaded,
            // and rejoining a group does not put a confirmed membership in doubt.
            let isConfirmed = isInGroup && provisionalEpoch == nil
            let listed = groups?.first { Self.isSameGroup($0.id, id) }
            if let listed {
                if isConfirmed {
                    publish(listed)
                } else {
                    publishProvisional(listed, epoch: epoch)
                }
            } else if groups == nil, !isInGroup {
                publishProvisional(SyncPlayGroupInfoDTO.placeholder(id: id), epoch: epoch)
            } else if isInGroup, !isConfirmed {
                provisionalEpoch = epoch
            }
        }
        ensureSocketConnected()
        scheduleClockSync()
        if let refusal {
            unresolvedJoins[epoch] = nil
            throw SyncPlayError.joinRejected(groupId: id, reason: refusal.reason)
        }
        if provisionalEpoch == nil, let current = _currentGroup, Self.isSameGroup(current.id, id) {
            unresolvedJoins[epoch] = nil
        } else {
            unresolvedJoins[epoch]?.expiry = .now + joinResolutionTimeout
        }
    }

    /// Handles a frame that refuses a join. `scope` is the group it names, if any;
    /// a missing group is reported with an all-zero id.
    ///
    /// One frame refuses one join. If that is still in flight it throws the refusal,
    /// otherwise the refusal is reported by event. The group published for it is
    /// dropped, but not a confirmed membership, which also returns from behind it.
    /// - Returns: false if the frame may still concern a confirmed membership.
    @discardableResult
    func handleJoinRefused(scope: String?, reason: SyncPlayRejectionReason) -> Bool {
        let scope = Self.refusalScope(scope)
        let refusedId: String
        let isReported: Bool
        if let (epoch, join) = joinRefused(scope: scope) {
            refusedId = join.groupId
            isReported = join.expiry != nil
            if isReported {
                unresolvedJoins[epoch] = nil
            } else {
                unresolvedJoins[epoch]?.refusal = .init(scope: scope, reason: reason)
            }
        } else if provisionalEpoch != nil, let current = _currentGroup,
            scope == nil || scope == Self.normalizedId(current.id)
        {
            // Its join is no longer tracked, but the group was never confirmed.
            refusedId = current.id
            isReported = true
        } else {
            return false
        }

        if isReported {
            eventContinuation.yield(.joinRejected(groupId: refusedId, reason: reason))
        }
        guard let current = _currentGroup else { return isReported }
        if provisionalEpoch != nil, Self.isSameGroup(current.id, refusedId) {
            dropProvisionalGroup()
            return true
        }
        // It names no group, but a join has claimed it.
        return scope == nil
    }

    /// The join a refusal answers. Without a scope that is ambiguous while joins
    /// overlap: the newest one takes it, as it is about to supersede the others.
    private func joinRefused(
        scope: String?
    ) -> (epoch: UInt64, join: SyncPlayUnresolvedJoin)? {
        let now = ContinuousClock.now
        return unresolvedJoins.filter { _, join in
            join.refusal == nil && join.expiry.map { $0 > now } ?? true
                && (scope == nil || scope == Self.normalizedId(join.groupId))
        }
        .max { $0.key < $1.key }
        .map { ($0.key, $0.value) }
    }

    /// `GroupJoined` resolves the join it answers, so a refusal claimed earlier was
    /// not about that one. Joins before it are superseded.
    func noteJoinAccepted(id: String) {
        let answered = unresolvedJoins.filter { Self.isSameGroup($0.value.groupId, id) }
        guard let newest = answered.keys.max() else { return }
        unresolvedJoins = unresolvedJoins.filter { $0.key > newest }
    }

    /// Ends the provisional state of the current group once the server sends
    /// something that only its members receive. That also resolves a join which has
    /// returned; for one in flight it may be about an earlier membership.
    func confirmProvisionalGroup(scope: String?) {
        guard let scope, !scope.isEmpty else { return }
        unresolvedJoins = unresolvedJoins.filter {
            $0.value.expiry == nil || !Self.isSameGroup($0.value.groupId, scope)
        }
        guard let current = _currentGroup, Self.isSameGroup(scope, current.id) else { return }
        provisionalEpoch = nil
    }

    // MARK: - Helpers

    /// The normalized id of the group a refusal names, or nil if it names none.
    private static func refusalScope(_ scope: String?) -> String? {
        guard let scope, !scope.isEmpty, !isZeroGuid(scope) else { return nil }
        return normalizedId(scope)
    }

    /// True when the server answered with a failure. A cancelled, lost or unreadable
    /// response leaves open whether it carried out the request.
    private static func isFailureStatus(_ error: any Error) -> Bool {
        switch error as? JellyfinAPIError {
        case .unauthorized, .forbidden, .notFound, .rateLimited, .server: true
        default: false
        }
    }

    private func listGroups() async throws -> [SyncPlayGroup] {
        // Piggy-back on the periodic /List poll to keep the WebSocket alive.
        // Jellyfin's group broadcast targets the SessionIds that were
        // registered when /SyncPlay/Join arrived; if our WS wasn't already
        // connected at that moment the server may not associate later WS
        // traffic with the group, and we'd silently miss every
        // SyncPlayGroupUpdate. Opening the socket up-front avoids that
        // ordering trap (`prepareSocket` closes it for certain). A poll must not
        // cut a pending backoff short, though.
        ensureSocketConnected(cancelPendingReconnect: false)
        return try await http.send(SyncPlayListRequest()).map { $0.toDomain() }
    }

    /// A list requested after the join can describe the group, or show that it
    /// is gone. It is public, so it cannot tell whether we are a member.
    private func updateProvisionalGroup(from groups: [SyncPlayGroup], epoch: UInt64) {
        guard let current = _currentGroup else { return }
        if let group = groups.first(where: { Self.isSameGroup($0.id, current.id) }) {
            guard group != current else { return }
            publishProvisional(group, epoch: epoch)
        } else {
            dropProvisionalGroup()
        }
    }

    /// Returns to the confirmed membership behind the provisional group, if any.
    private func dropProvisionalGroup() {
        if let confirmed = confirmedGroupBehindProvisional {
            publish(confirmed)
            return
        }
        _currentGroup = nil
        cancelReconnect()
        eventContinuation.yield(.disconnected)
    }

    /// Call when the server says that the membership in `scope` ended.
    func forgetConfirmedGroupBehindProvisional(scope: String?) {
        guard let scope, let confirmed = confirmedGroupBehindProvisional,
            Self.isSameGroup(scope, confirmed.id)
        else { return }
        confirmedGroupBehindProvisional = nil
    }

    /// Publishes a group the server has not confirmed, keeping the last confirmed
    /// membership to return to.
    private func publishProvisional(_ group: SyncPlayGroup, epoch: UInt64) {
        let confirmed =
            provisionalEpoch == nil ? _currentGroup : confirmedGroupBehindProvisional
        publish(group)
        // Afterwards, because publishing resets both.
        provisionalEpoch = epoch
        confirmedGroupBehindProvisional = confirmed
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
