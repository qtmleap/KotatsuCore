import Foundation

// Image / trickplay URL building and the wire -> domain mapping for `BaseItemDTO`.
extension BaseItemDTO {
    /// URL for a stored image tag, or nil if the tag isn't present.
    public func imageURL(kind: String, server: Server, maxWidth: Int? = nil) -> URL? {
        let tag: String?
        switch kind {
        case "Backdrop":
            tag = backdropImageTags?.first ?? parentBackdropImageTags?.first
        default:
            tag = imageTags?[kind]
        }
        guard let tag, !tag.isEmpty else { return nil }
        let itemForImage: String
        if kind == "Backdrop", let parent = parentBackdropItemId, backdropImageTags == nil {
            itemForImage = parent
        } else {
            itemForImage = id
        }
        return Self.makeImageURL(
            itemId: itemForImage, kind: kind, tag: tag, server: server, maxWidth: maxWidth)
    }

    /// Builds an `/Items/{id}/Images/{kind}` URL for an arbitrary
    /// (itemId, kind, tag) triplet — used for parent-series image fallbacks
    /// where the "owner" of the artwork is a different item than `self`.
    private static func makeImageURL(
        itemId: String, kind: String, tag: String, server: Server, maxWidth: Int?
    ) -> URL? {
        guard var comps = URLComponents(url: server.url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var basePath = server.url.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        let suffix =
            kind == "Backdrop"
            ? "/Items/\(itemId)/Images/Backdrop/0" : "/Items/\(itemId)/Images/\(kind)"
        comps.path = basePath + suffix
        // Force an explicit format. Without `format`, Jellyfin picks the
        // encoding based on source file / server config and can hand back
        // WebP — which ImageIO on Apple TV HD (A8) surfaces as
        // `Error -17102 decompressing image -- possibly corrupt`, leaving
        // the tile blank.
        //  * Logo needs alpha (title logos are keyed on the artwork) so
        //    it must stay lossless-with-transparency → PNG.
        //  * Everything else (Primary poster, Backdrop, Thumb) is opaque
        //    photography → JPEG, smaller payload, universally decodable.
        let format = (kind == "Logo") ? "Png" : "Jpg"
        var query: [URLQueryItem] = [
            URLQueryItem(name: "tag", value: tag),
            URLQueryItem(name: "format", value: format),
            URLQueryItem(name: "quality", value: "90"),
        ]
        if let maxWidth {
            query.append(URLQueryItem(name: "maxWidth", value: "\(maxWidth)"))
        }
        comps.queryItems = query
        return comps.url
    }

    /// URL for the *parent series's* Primary (portrait poster). Populated
    /// on episode payloads via `SeriesPrimaryImageTag` + `SeriesId`; nil for
    /// items that aren't episodes or that lack the parent reference.
    public func seriesPrimaryImageURL(server: Server, maxWidth: Int? = nil) -> URL? {
        guard let sid = seriesId, let tag = seriesPrimaryImageTag, !tag.isEmpty else { return nil }
        return Self.makeImageURL(
            itemId: sid, kind: "Primary", tag: tag, server: server, maxWidth: maxWidth)
    }

    /// URL for the parent series's Logo — set on episodes so an episode
    /// tile can display the show's title logo overlay.
    public func parentLogoImageURL(server: Server, maxWidth: Int? = nil) -> URL? {
        guard let pid = parentLogoItemId, let tag = parentLogoImageTag, !tag.isEmpty else {
            return nil
        }
        return Self.makeImageURL(
            itemId: pid, kind: "Logo", tag: tag, server: server, maxWidth: maxWidth)
    }

    /// Selects the largest available trickplay variant across the primary
    /// media source and maps to the domain model. Nil when the item has no
    /// generated trickplay tiles.
    ///
    /// The 16:9 wide slot on a focused shelf paints these into a ~853×480
    /// region — the historical 320px-only default upscales roughly 2.7× and
    /// reads mushy. Servers that expose multiple widths (e.g. `320,1280`)
    /// let the shelf pick the higher-res variant; servers still on the
    /// single 320 default get the same tiles they were getting.
    public func preferredTrickplay() -> MediaTrickplayInfo? {
        guard let byMSID = trickplay else { return nil }
        // Prefer the media source whose ID matches the primary MediaSourceDTO;
        // else take whatever the server sent first.
        let primaryMSID = mediaSources?.first?.id
        let msid: String
        let byWidth: [String: TrickplayInfoDTO]
        if let primaryMSID, let primary = byMSID[primaryMSID] {
            (msid, byWidth) = (primaryMSID, primary)
        } else {
            guard let first = byMSID.first else { return nil }
            (msid, byWidth) = (first.key, first.value)
        }
        let widths = byWidth.keys.compactMap { Int($0) }.sorted()
        guard let w = widths.last, let dto = byWidth[String(w)] else { return nil }
        return MediaTrickplayInfo(
            mediaSourceId: msid,
            width: dto.width,
            height: dto.height,
            tileWidth: dto.tileWidth,
            tileHeight: dto.tileHeight,
            tileCount: dto.thumbnailCount,
            intervalMs: dto.interval
        )
    }

    /// Base directory for trickplay tile sprites. Append `/{tileIndex}.jpg`
    /// to fetch a specific tile. Jellyfin routes trickplay under the item ID
    /// (not the media source ID) — media source ID would only matter when a
    /// server has multiple sources for the same item; for the shelf we hand
    /// off the smallest variant and don't disambiguate.
    public func trickplayTileBaseURL(info: MediaTrickplayInfo, server: Server) -> URL? {
        guard var comps = URLComponents(url: server.url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var basePath = server.url.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        comps.path = basePath + "/Videos/\(id)/Trickplay/\(info.width)"
        return comps.url
    }

    public func toMediaItem(server: Server) -> MediaItem {
        let kind = mediaKind ?? .movie
        let tp = preferredTrickplay()
        let tpBase = tp.flatMap { trickplayTileBaseURL(info: $0, server: server) }
        // Episodes: prefer the parent series's Primary (portrait poster) so
        // Continue Watching / Next Up rows read as "the show", not "the
        // one episode". Falls back to the item's own Primary for movies,
        // series themselves, and edge cases where the parent tag is absent.
        let poster =
            seriesPrimaryImageURL(server: server, maxWidth: 600)
            ?? imageURL(kind: "Primary", server: server, maxWidth: 600)
        // Same idea for the title logo — series-parent first, own next.
        let logo =
            imageURL(kind: "Logo", server: server, maxWidth: 800)
            ?? parentLogoImageURL(server: server, maxWidth: 800)
        // Episode still frame: for episode payloads Jellyfin stores the
        // screencap as the item's own Primary. `Thumb` is the landscape
        // still on movie/series items when the server provides one.
        let thumb: URL?
        if kind == .episode {
            thumb = imageURL(kind: "Primary", server: server, maxWidth: 800)
        } else {
            thumb = imageURL(kind: "Thumb", server: server, maxWidth: 800)
        }
        return MediaItem(
            id: id,
            kind: kind,
            title: name ?? originalTitle ?? "Untitled",
            year: productionYear,
            runtimeSeconds: runtimeSeconds,
            officialRating: officialRating,
            communityRating: communityRating,
            posterURL: poster,
            // Hero/Detail backdrops paint into a ~1920pt-wide surface but
            // Apple TV HD (A8) chokes on decoding a full 1920×1080 JPG
            // (300–500ms per image). Ask for 1280px source — the extra
            // upscale is imperceptible at the tvOS 3m viewing distance
            // and cuts both transfer time and CPU decode noticeably.
            backdropURL: imageURL(kind: "Backdrop", server: server, maxWidth: 1280),
            logoURL: logo,
            thumbURL: thumb,
            seriesId: seriesId,
            episodeNumber: kind == .episode ? indexNumber : nil,
            seasonNumber: kind == .episode ? parentIndexNumber : nil,
            overview: overview,
            genres: genres ?? [],
            distributionSource: path.flatMap { MediaSource.detect(fromPath: $0) },
            progressFraction: userData?.playedPercentageFraction,
            playbackPositionSeconds: userData?.playbackPositionSeconds,
            isFavorite: userData?.isFavorite ?? false,
            isWatched: userData?.played ?? false,
            trickplay: tp,
            trickplayTileBaseURL: tpBase,
            seriesName: kind == .episode ? seriesName : nil
        )
    }

    public func toDetail(server: Server) -> MediaDetail {
        MediaDetail(
            item: toMediaItem(server: server),
            overview: overview,
            genres: genres ?? [],
            tagline: taglines?.first,
            mediaSources: (mediaSources ?? []).map { $0.toDomain(server: server) },
            episodeCount: recursiveItemCount,
            people: mappedPeople(server: server),
            studios: (studios ?? []).compactMap { Self.trimmed($0.name) }
        )
    }

    /// Jellyfin lists someone once per credit (director and writer, say) under
    /// one ID; only the first, highest-billed entry is kept.
    private func mappedPeople(server: Server) -> [MediaPerson] {
        var seen: Set<String> = []
        return (people ?? []).compactMap { person in
            guard let personId = person.id, !personId.isEmpty,
                let name = Self.trimmed(person.name), seen.insert(personId).inserted
            else { return nil }
            let portrait = Self.trimmed(person.primaryImageTag).flatMap { tag in
                Self.makeImageURL(
                    itemId: personId, kind: "Primary", tag: tag, server: server, maxWidth: 300)
            }
            return MediaPerson(
                id: personId, name: name, role: Self.trimmed(person.role),
                type: Self.trimmed(person.type), imageURL: portrait)
        }
    }

    private static func trimmed(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    public func toEpisode(server: Server) -> Episode {
        Episode(
            id: id,
            seriesId: seriesId ?? "",
            seasonId: seasonId ?? "",
            seasonNumber: parentIndexNumber ?? 0,
            episodeNumber: indexNumber ?? 0,
            title: name ?? "Untitled",
            overview: overview,
            runtimeSeconds: runtimeSeconds,
            thumbnailURL: imageURL(kind: "Primary", server: server, maxWidth: 480)
                ?? imageURL(kind: "Thumb", server: server, maxWidth: 480),
            progressFraction: userData?.playedPercentageFraction,
            playbackPositionSeconds: userData?.playbackPositionSeconds,
            distributionSource: path.flatMap { MediaSource.detect(fromPath: $0) },
            releaseVariant: {
                guard let p = path, let s = MediaSource.detect(fromPath: p) else { return nil }
                return MediaSource.detectVariant(fromPath: p, source: s)
            }(),
            primarySource: mediaSources?.first?.toDomain(server: server),
            isWatched: userData?.played ?? false
        )
    }

    public func toSeason(server: Server, fallbackSeriesId: String? = nil) -> Season {
        Season(
            id: id,
            seriesId: seriesId ?? fallbackSeriesId ?? "",
            number: indexNumber ?? 0,
            name: name ?? "Season",
            episodeCount: childCount,
            posterURL: imageURL(kind: "Primary", server: server, maxWidth: 400)
        )
    }
}
