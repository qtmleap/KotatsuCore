import Foundation

// A confirmation or refusal can be lost with the socket, and the server repeats
// neither. A provisional group is therefore given up after a while.
extension JellyfinSyncPlayService {
    public static let defaultJoinConfirmationTimeout: Duration = .seconds(12)

    /// Replaces the timer with one for the current `confirmationDeadline`, if any.
    func scheduleConfirmationTimeout() {
        confirmationTask?.cancel()
        confirmationTask = confirmationDeadline.map { deadline in
            Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                await self?.expireProvisionalGroupIfDue()
            }
        }
    }

    /// Call when a join, creation or leave returns. The timer spares a provisional
    /// group while a newer one is in flight, as that is about to decide the
    /// membership.
    func finishMembershipRequest(_ epoch: UInt64) {
        pendingMembershipRequests.remove(epoch)
        expireProvisionalGroupIfDue()
    }

    /// Not the join behind the provisional group, which may still read the list, nor
    /// a superseded change, whose outcome no longer matters.
    private func isNewerChangePending(than epoch: UInt64) -> Bool {
        pendingMembershipRequests.contains { $0 > epoch && $0 >= membershipEpoch }
    }

    /// Returns to the confirmed membership, or to none. Local only: the server may
    /// never have moved us, and leaving there could end the confirmed one.
    private func expireProvisionalGroupIfDue() {
        guard let epoch = provisionalEpoch, let group = _currentGroup,
            let deadline = confirmationDeadline, deadline <= .now,
            !isNewerChangePending(than: epoch)
        else { return }
        AppLogger.warning("SyncPlay: join was not confirmed in time")
        var requestedId = group.id
        // Still tracked, so that a late refusal is recognized and not reported.
        for (epoch, join) in unresolvedJoins where Self.isSameGroup(join.groupId, group.id) {
            unresolvedJoins[epoch]?.isTimedOut = true
            requestedId = join.groupId
        }
        eventContinuation.yield(.joinTimedOut(groupId: requestedId))
        dropProvisionalGroup()
    }
}
