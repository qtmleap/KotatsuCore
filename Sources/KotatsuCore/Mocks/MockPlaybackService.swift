import Foundation

public struct MockPlaybackService: PlaybackService {
    /// Receives every stop report. What it throws is what the report fails with.
    public typealias StopHandler =
        @Sendable (_ session: PlaybackSession, _ positionSeconds: TimeInterval, _ failed: Bool)
        async throws -> Void

    private let stopHandler: StopHandler?

    /// Every stop report succeeds.
    public init() {
        stopHandler = nil
    }

    /// Script the outcome of each stop report, e.g. fail once and then succeed.
    public init(stopHandler: @escaping StopHandler) {
        self.stopHandler = stopHandler
    }

    /// Every stop report fails with `stopError`.
    public init(stopError: any Error) {
        self.init { _, _, _ in throw stopError }
    }

    public func requestPlayback(
        itemId: String,
        audioTrackId: Int?,
        subtitleTrackId: Int?,
        startPositionSeconds: TimeInterval
    ) async throws -> PlaybackSession {
        try await resolvePlayback(
            PlaybackRequest(
                itemId: itemId,
                audioTrackId: audioTrackId,
                subtitleTrackId: subtitleTrackId,
                startPositionSeconds: startPositionSeconds
            ))
    }

    public func resolvePlayback(_ request: PlaybackRequest) async throws -> PlaybackSession {
        try await Task.sleep(for: .milliseconds(600))
        return PlaybackSession(
            id: UUID().uuidString,
            itemId: request.itemId,
            mediaSourceId: "src-\(request.itemId)",
            streamURL: URL(string: "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8")!,
            isTranscoded: true,
            audioTracks: [
                AudioTrackDescriptor(
                    id: 1, language: "jpn", codec: "aac", channels: 2, displayTitle: "日本語 · AAC 2.0"
                )
            ],
            subtitleTracks: [
                SubtitleTrackDescriptor(id: 1, language: "jpn", codec: "srt", displayTitle: "日本語")
            ],
            playSessionId: UUID().uuidString,
            startPositionSeconds: request.startPositionSeconds,
            selectedAudioTrackId: request.audioTrackId,
            selectedSubtitleTrackId: request.subtitleTrackId,
            engine: request.engine
        )
    }

    public func reportStarted(session: PlaybackSession) async {}
    public func reportProgress(
        session: PlaybackSession, positionSeconds: TimeInterval, isPaused: Bool
    ) async {}
    public func reportStopped(
        session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool
    ) async {
        try? await reportStoppedThrowing(
            session: session, positionSeconds: positionSeconds, failed: failed)
    }
    public func reportStoppedThrowing(
        session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool
    ) async throws {
        try await stopHandler?(session, positionSeconds, failed)
    }
}
