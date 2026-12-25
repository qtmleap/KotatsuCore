import Foundation

/// A `/SyncPlay/New` request in flight, so that the `GroupJoined` it causes can
/// be told apart from any other membership update.
struct SyncPlayPendingCreation {
    /// Identifies the request, and orders it among other membership changes.
    let epoch: UInt64
    let requestedName: String
    /// Normalized ids of groups that existed before the request and therefore
    /// cannot be its result. May be incomplete when the list was unavailable.
    let knownIds: Set<String>
    /// The server's own statement of which group the request put us in.
    var joined: SyncPlayGroup?
    /// Sleeps for the grace period; cancelling it wakes the waiting creation.
    var graceTask: Task<Void, Never>?
}

// Group creation. The server may answer 204 without saying which group it made;
// joining the user to a guessed one would be worse than reporting a failure.
extension JellyfinSyncPlayService {
    public func createGroup(name: String) async throws -> SyncPlayGroup {
        let epoch = beginMembershipChange()
        pendingMembershipRequests.insert(epoch)
        defer { finishMembershipRequest(epoch) }
        hasGroupActionOnCurrentSocket = false
        // Connects while the list loads.
        ensureSocketConnected()
        // Nil when unavailable: an empty set would make every group look new.
        var priorIds: Set<String>?
        do {
            priorIds = Set(
                try await http.send(SyncPlayListRequest()).map { Self.normalizedId($0.groupId) })
        } catch let error as CancellationError {
            throw error
        } catch {
            AppLogger.warning("SyncPlay: group list before creation unavailable")
        }

        await prepareSocket(for: epoch)
        try Task.checkCancellation()
        // Superseded before the server was asked: creating the group now would
        // undo the newer change there without anyone here knowing.
        guard isNewestMembershipChange(epoch) else { throw CancellationError() }

        // Armed before the request: its `GroupJoined` may overtake the response.
        let previousId = _currentGroup.map { Self.normalizedId($0.id) }
        let creation = SyncPlayPendingCreation(
            epoch: epoch, requestedName: name,
            knownIds: (priorIds ?? []).union(previousId.map { [$0] } ?? []))
        pendingCreation = creation
        defer {
            if pendingCreation?.epoch == epoch { pendingCreation = nil }
        }

        let response = try await http.send(SyncPlayNewGroupRequest(groupName: name))
        // No effect if this creation's `GroupJoined` came first and committed it.
        if commitMembershipChange(epoch) {
            // The server left it for the new group.
            confirmedGroupBehindProvisional = nil
        }
        let group: SyncPlayGroup
        if let created = response {
            group = created.toDomain()
        } else {
            do {
                group = try await identifyCreatedGroup(creation, priorIds: priorIds)
            } catch {
                dropMembershipAfterUnidentifiedCreation(creation)
                throw error
            }
        }

        // A newer create, join, leave, disconnect or shutdown owns the
        // membership by now; this group was already left on the server.
        guard membershipEpoch == epoch else { return group }
        // A `GroupJoined` was already published by its handler, which also owns
        // any update that followed it.
        let publishedId = joinedGroup(for: creation).map { Self.normalizedId($0.id) }
        if publishedId != Self.normalizedId(group.id) {
            _currentGroup = group
            eventContinuation.yield(.groupChanged(group))
        }
        ensureSocketConnected()
        scheduleClockSync()
        return group
    }

    /// Records `group` if it is what the pending creation asked for. The frame
    /// proves that the creation took effect, possibly before its response, so it
    /// supersedes older changes right away: an earlier join still reading the
    /// list must not restore its own group. Other frames advance no epoch, since
    /// they may confirm an old change while a newer leave or join is in flight.
    func noteJoinedDuringCreation(_ group: SyncPlayGroup, serverName: String?) {
        guard let creation = pendingCreation,
            !creation.knownIds.contains(Self.normalizedId(group.id)),
            Self.matches(serverName, requested: creation.requestedName)
        else { return }
        pendingCreation?.joined = group
        commitMembershipChange(creation.epoch)
        creation.graceTask?.cancel()
    }

    // MARK: - Identification

    /// Finds the group behind a 204: the server's `GroupJoined` if there is
    /// one, otherwise the only new group with the requested name.
    private func identifyCreatedGroup(
        _ creation: SyncPlayPendingCreation, priorIds: Set<String>?
    ) async throws -> SyncPlayGroup {
        if let joined = joinedGroup(for: creation) { return joined }

        // Without the earlier list, nothing in the current one is known as new.
        if let priorIds {
            do {
                let candidates = try await http.send(SyncPlayListRequest()).filter {
                    !priorIds.contains(Self.normalizedId($0.groupId))
                        && Self.matches($0.groupName, requested: creation.requestedName)
                }
                if let joined = joinedGroup(for: creation) { return joined }
                if candidates.count == 1 { return candidates[0].toDomain() }
            } catch let error as CancellationError {
                throw error
            } catch {
                AppLogger.warning("SyncPlay: group list after creation unavailable")
            }
        }

        try await waitForGroupJoined(creation)
        if let joined = joinedGroup(for: creation) { return joined }
        // Never the list's own error: a transient one would invite repeating a
        // creation that already succeeded.
        throw JellyfinAPIError.decoding(
            underlying: "SyncPlay/New succeeded but the created group could not be identified")
    }

    /// Returns early once `GroupJoined` arrives or a newer change takes effect.
    private func waitForGroupJoined(_ creation: SyncPlayPendingCreation) async throws {
        // Without a socket, or once superseded, there is nothing to wait for.
        guard socketTask != nil, membershipEpoch == creation.epoch,
            pendingCreation?.epoch == creation.epoch, pendingCreation?.joined == nil
        else { return }
        let grace = groupJoinedGrace
        let task = Task { _ = try? await Task.sleep(for: grace) }
        pendingCreation?.graceTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }

    private func joinedGroup(for creation: SyncPlayPendingCreation) -> SyncPlayGroup? {
        pendingCreation?.epoch == creation.epoch ? pendingCreation?.joined : nil
    }

    /// The server leaves the previous group when it creates one, so a cached
    /// membership is wrong now, whichever group the new one turns out to be.
    private func dropMembershipAfterUnidentifiedCreation(_ creation: SyncPlayPendingCreation) {
        // A newer change or a `GroupJoined` owns the membership.
        guard membershipEpoch == creation.epoch, pendingCreation?.epoch == creation.epoch,
            pendingCreation?.joined == nil, _currentGroup != nil
        else { return }
        _currentGroup = nil
        cancelReconnect()
        eventContinuation.yield(.disconnected)
    }

    /// Compares with the name on the wire, not `SyncPlayGroup.name`, which
    /// replaces a blank one. A blank request lets the server pick the name.
    private static func matches(_ serverName: String?, requested: String) -> Bool {
        func key(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let wanted = key(requested)
        return wanted.isEmpty || key(serverName ?? "") == wanted
    }
}
