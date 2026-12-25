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
    /// Already reported as timed out, even if `joinGroup` still runs, so a refusal
    /// is only absorbed.
    var isTimedOut = false
}

// Joining a group. A 204 also answers joins the server refuses over the socket,
// so the membership stays provisional until a frame sent to members confirms it, or
// is given up: see `expireProvisionalGroupIfDue`.
// The list only describes the group: it neither confirms nor undoes the join, nor
// does it delay the deadline.
extension JellyfinSyncPlayService {
    public func availableGroups() async throws -> [SyncPlayGroup] {
        let epoch = provisionalEpoch
        let groups = try await listGroups()
        if let epoch, epoch == provisionalEpoch, epoch == membershipEpoch {
            describeProvisionalGroup(from: groups, epoch: epoch)
        }
        return groups
    }

    /// Throws when the server did not accept the request, or refused the join over
    /// the socket meanwhile. A join that a newer change superseded returns quietly.
    /// The group is published as provisional once the server accepted the request, by
    /// its id alone if no list has described it yet. Only a frame sent to members confirms
    /// it. A join that times out while the list loads also returns quietly.
    public func joinGroup(id: String) async throws {
        let epoch = beginMembershipChange()
        pendingMembershipRequests.insert(epoch)
        defer { finishMembershipRequest(epoch) }
        hasGroupActionOnCurrentSocket = false
        // The refusal and `GroupJoined` only ever come over the socket.
        await prepareSocket(for: epoch)
        try Task.checkCancellation()
        guard isNewestMembershipChange(epoch) else { return }

        // Not before the wait: frames until here are about earlier requests.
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
        // Before the list, whose response may take longer than the confirmation.
        beginAwaitingConfirmation(of: id, epoch: epoch)

        var groups: [SyncPlayGroup] = []
        do {
            groups = try await listGroups()
        } catch {
            AppLogger.warning(
                "SyncPlay: joined, but the group list is unavailable — \(Self.describe(error))")
        }
        guard membershipEpoch == epoch else { return }

        // The list is public: naming the group does not contradict a refusal.
        let refusal = unresolvedJoins[epoch]?.refusal
        let isConfirmed =
            provisionalEpoch == nil && _currentGroup.map { Self.isSameGroup($0.id, id) } ?? false
        if provisionalEpoch == epoch {
            describeProvisionalGroup(from: groups, epoch: epoch)
        } else if isConfirmed, refusal == nil,
            let listed = groups.first(where: { Self.isSameGroup($0.id, id) })
        {
            publish(listed)
        }
        ensureSocketConnected()
        scheduleClockSync()
        if let refusal {
            unresolvedJoins[epoch] = nil
            throw SyncPlayError.joinRejected(groupId: id, reason: refusal.reason)
        }
        if isConfirmed {
            unresolvedJoins[epoch] = nil
        } else {
            unresolvedJoins[epoch]?.expiry = .now + joinResolutionTimeout
        }
    }

    /// Publishes the group of a join the server just accepted as provisional, which
    /// starts its confirmation timeout. From here on every join ends: confirmed,
    /// refused, superseded or timed out.
    private func beginAwaitingConfirmation(of id: String, epoch: UInt64) {
        // No longer tracked: its `GroupJoined`, or that of a newer join, overtook the
        // response. One that answers an older join leaves this one unresolved.
        guard let join = unresolvedJoins[epoch] else { return }
        if join.refusal != nil {
            // About to be thrown. A group still provisional from an earlier join
            // stays, with its own deadline.
            if provisionalEpoch != nil { provisionalEpoch = epoch }
            return
        }
        let ours = [_currentGroup, confirmedGroupBehindProvisional].compactMap(\.self)
            .first { Self.isSameGroup($0.id, id) }
        // Rejoining a group does not put a confirmed membership in doubt.
        if provisionalEpoch == nil, ours != nil { return }
        let listed = lastListedGroups.first { Self.isSameGroup($0.id, id) }
        publishProvisional(
            ours ?? listed ?? SyncPlayGroupInfoDTO.placeholder(id: id), epoch: epoch,
            deadline: .now + joinConfirmationTimeout)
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
        var isTimedOut = false
        if let (epoch, join) = joinRefused(scope: scope) {
            refusedId = join.groupId
            isTimedOut = join.isTimedOut
            isReported = isTimedOut || join.expiry != nil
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

        if isReported, !isTimedOut {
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
    /// something that only its members receive. That also resolves the join behind it
    /// and any that has returned; for one the server has not accepted yet it may be
    /// about an earlier membership.
    func confirmProvisionalGroup(scope: String?) {
        guard let scope, !scope.isEmpty else { return }
        unresolvedJoins = unresolvedJoins.filter { epoch, join in
            !Self.isSameGroup(join.groupId, scope)
                || (join.expiry == nil && epoch != provisionalEpoch)
        }
        guard provisionalEpoch != nil, let current = _currentGroup,
            Self.isSameGroup(scope, current.id)
        else { return }
        provisionalEpoch = nil
        eventContinuation.yield(.groupChanged(current))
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
        let groups = try await http.send(SyncPlayListRequest()).map { $0.toDomain() }
        lastListedGroups = groups
        return groups
    }

    /// A list requested after the join can describe the group. It cannot tell
    /// whether we are a member, so one without the group leaves the join to its
    /// deadline: ending it here would do so without saying why.
    private func describeProvisionalGroup(from groups: [SyncPlayGroup], epoch: UInt64) {
        guard let current = _currentGroup, let confirmationDeadline,
            let group = groups.first(where: { Self.isSameGroup($0.id, current.id) })
        else { return }
        publishProvisional(group, epoch: epoch, deadline: confirmationDeadline)
    }

    /// Returns to the confirmed membership behind the provisional group, if any.
    func dropProvisionalGroup() {
        if let confirmed = confirmedGroupBehindProvisional {
            publish(confirmed)
            return
        }
        _currentGroup = nil
        cancelReconnect()
        eventContinuation.yield(.disconnected)
    }

    /// Call when the server says that the membership in `scope` ended. If that was
    /// the confirmed one, a pending join is all that is left.
    func forgetConfirmedGroupBehindProvisional(scope: String?) {
        guard let scope, let confirmed = confirmedGroupBehindProvisional,
            Self.isSameGroup(scope, confirmed.id)
        else { return }
        confirmedGroupBehindProvisional = nil
        eventContinuation.yield(.disconnected)
        if let pending = _currentGroup { eventContinuation.yield(.groupJoining(pending)) }
    }

    /// Publishes a group the server has not confirmed, keeping the last confirmed
    /// membership to return to. Silent if it already is what was last published.
    private func publishProvisional(
        _ group: SyncPlayGroup, epoch: UInt64, deadline: ContinuousClock.Instant
    ) {
        let isNews = provisionalEpoch == nil || _currentGroup != group
        let confirmed =
            provisionalEpoch == nil ? _currentGroup : confirmedGroupBehindProvisional
        _currentGroup = group
        // Afterwards, because a new group resets them.
        provisionalEpoch = epoch
        confirmedGroupBehindProvisional = confirmed
        confirmationDeadline = deadline
        if isNews { eventContinuation.yield(.groupJoining(group)) }
    }

    private func publish(_ group: SyncPlayGroup) {
        _currentGroup = group
        eventContinuation.yield(.groupChanged(group))
    }

    static func isSameGroup(_ lhs: String, _ rhs: String) -> Bool {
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
