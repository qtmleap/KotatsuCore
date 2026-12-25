import Foundation

// Server clock measurement and round-trip reporting.
extension JellyfinSyncPlayService {
    public var clockOffsetSeconds: TimeInterval { clockEstimator.clockOffsetSeconds }

    /// Now on the server's clock; plain local time until it has been measured.
    var serverNow: Date { clockEstimator.current?.serverDate() ?? Date() }

    /// None of this is a group action: it must not go through
    /// `recordGroupAction()`, which would let a stale rejection end the
    /// membership.
    @discardableResult
    public func refreshClockSync() async -> SyncPlayTimeSync? {
        guard !isShutDown else { return nil }
        do {
            var request = try http.makeURLRequest(for: GetUtcTimeRequest())
            // The shared session stores every 2xx; a replayed time is garbage.
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let clientSend = Date()
            let times = try await http.performDecoding(
                request, as: UtcTimeResponseDTO.self, decoder: JellyfinJSON.decoder)
            let clientReceive = Date()
            guard !isShutDown else { return nil }
            let sample = clockEstimator.recordSample(
                clientSend: clientSend, serverReceive: times.requestReceptionTime,
                serverTransmit: times.responseTransmissionTime, clientReceive: clientReceive)
            await reportPing(sample)
            return sample
        } catch {
            logger.debug("Clock sync failed: \(Self.describe(error), privacy: .public)")
            return nil
        }
    }

    /// A lost report does not invalidate the measurement.
    private func reportPing(_ sample: SyncPlayTimeSync) async {
        let milliseconds = Int64((sample.roundTripSeconds * 1000).rounded())
        do {
            _ = try await http.send(SyncPlayPingRequest(pingMilliseconds: milliseconds))
        } catch {
            logger.debug("Ping report failed: \(Self.describe(error), privacy: .public)")
        }
    }

    /// Refreshes in the background, one at a time: neither joining a group nor
    /// the keepalive may wait for a slow measurement.
    func scheduleClockSync() {
        guard !isShutDown, clockSyncTask == nil else { return }
        clockSyncTask = Task { [weak self] in
            await self?.refreshClockSync()
            await self?.clockSyncFinished()
        }
    }

    private func clockSyncFinished() { clockSyncTask = nil }
}
