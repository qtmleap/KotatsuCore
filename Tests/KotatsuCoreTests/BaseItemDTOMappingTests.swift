import XCTest

@testable import KotatsuCore

final class BaseItemDTOMappingTests: XCTestCase {
    private func makeServer(_ url: String) throws -> Server {
        Server(id: "s", name: "s", url: try XCTUnwrap(URL(string: url)))
    }

    /// `URL` accepts this through its data initializer but `URLComponents`
    /// cannot parse it, which is what the old force-unwraps crashed on.
    private func makeUnparsableServer() throws -> Server {
        let url = try XCTUnwrap(
            URL(dataRepresentation: Data("http://[::1".utf8), relativeTo: nil))
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return Server(id: "s", name: "s", url: url)
    }

    private func item(_ json: String) throws -> BaseItemDTO {
        try JellyfinJSON.decoder.decode(BaseItemDTO.self, from: Data(json.utf8))
    }

    private static func tiles(width: Int) -> String {
        #"{"Width":\#(width),"Height":180,"TileWidth":10,"TileHeight":10,"#
            + #""ThumbnailCount":42,"Interval":10000,"Bandwidth":1}"#
    }

    // MARK: - Invalid server URL

    func testUnparsableServerURLYieldsNilURLs() throws {
        let bad = try makeUnparsableServer()
        let dto = try item(
            """
            {"Id":"e","Type":"Episode","ImageTags":{"Primary":"p"},"SeriesId":"s",
             "SeriesPrimaryImageTag":"sp","ParentLogoItemId":"s","ParentLogoImageTag":"sl",
             "Trickplay":{"m":{"320":\(Self.tiles(width: 320))}}}
            """)
        XCTAssertNil(dto.imageURL(kind: "Primary", server: bad))
        XCTAssertNil(dto.seriesPrimaryImageURL(server: bad))
        XCTAssertNil(dto.parentLogoImageURL(server: bad))
        let info = try XCTUnwrap(dto.preferredTrickplay())
        XCTAssertNil(dto.trickplayTileBaseURL(info: info, server: bad))

        let mapped = dto.toMediaItem(server: bad)
        XCTAssertEqual(mapped.id, "e")
        XCTAssertNil(mapped.posterURL)
    }

    func testSearchHintWithUnparsableServerURLKeepsTheItemWithoutPoster() throws {
        let hint = try JellyfinJSON.decoder.decode(
            SearchHintDTO.self,
            from: Data(#"{"ItemId":"m","Name":"N","Type":"Movie","PrimaryImageTag":"t"}"#.utf8))
        let mapped = try XCTUnwrap(hint.toMediaItem(server: makeUnparsableServer()))
        XCTAssertEqual(mapped.title, "N")
        XCTAssertNil(mapped.posterURL)

        let good = try XCTUnwrap(hint.toMediaItem(server: makeServer("https://h/jf/")))
        XCTAssertEqual(good.posterURL?.path, "/jf/Items/m/Images/Primary")
    }

    // MARK: - Trickplay

    /// 1280 sorts before 320 as a string, so this also catches comparing widths
    /// lexicographically.
    func testPreferredTrickplayUsesPrimarySourceAndWidestVariant() throws {
        let dto = try item(
            """
            {"Id":"i","MediaSources":[{"Id":"primary"},{"Id":"other"}],
             "Trickplay":{
               "other":{"3840":\(Self.tiles(width: 3840))},
               "primary":{"320":\(Self.tiles(width: 320)),"1280":\(Self.tiles(width: 1280))}}}
            """)
        let info = try XCTUnwrap(dto.preferredTrickplay())
        XCTAssertEqual(info.mediaSourceId, "primary")
        XCTAssertEqual(info.width, 1280)
        XCTAssertEqual(info.tileCount, 42)
    }

    func testPreferredTrickplayFallsBackAndHandlesEmpty() throws {
        let fallback = try item(
            """
            {"Id":"i","MediaSources":[{"Id":"missing"}],
             "Trickplay":{"only":{"320":\(Self.tiles(width: 320))}}}
            """)
        XCTAssertEqual(fallback.preferredTrickplay()?.mediaSourceId, "only")
        XCTAssertNil(try item(#"{"Id":"i","Trickplay":{}}"#).preferredTrickplay())
        XCTAssertNil(try item(#"{"Id":"i","Trickplay":{"m":{}}}"#).preferredTrickplay())
        XCTAssertNil(try item(#"{"Id":"i"}"#).preferredTrickplay())
    }

    // MARK: - Season episode count

    func testSeasonWithoutChildCountHasAnUnknownEpisodeCount() throws {
        let season = try item(#"{"Id":"s1","Type":"Season","IndexNumber":1}"#)
            .toSeason(server: makeServer("https://h"))
        XCTAssertNil(season.episodeCount)
        XCTAssertTrue(season.mayHaveEpisodes)
    }

    func testSeasonWithZeroChildCountIsConfirmedEmpty() throws {
        let season = try item(#"{"Id":"s1","Type":"Season","ChildCount":0}"#)
            .toSeason(server: makeServer("https://h"))
        XCTAssertEqual(season.episodeCount, 0)
        XCTAssertFalse(season.mayHaveEpisodes)
    }

    func testSeasonKeepsAPositiveChildCount() throws {
        let season = try item(#"{"Id":"s1","Type":"Season","ChildCount":12}"#)
            .toSeason(server: makeServer("https://h"))
        XCTAssertEqual(season.episodeCount, 12)
        XCTAssertTrue(season.mayHaveEpisodes)
    }

    // MARK: - Episode artwork

    func testEpisodePrefersParentSeriesPosterAndLogo() throws {
        let mapped = try item(
            """
            {"Id":"ep","Type":"Episode","ImageTags":{"Primary":"still"},"SeriesId":"series",
             "SeriesPrimaryImageTag":"poster","ParentLogoItemId":"logo-owner",
             "ParentLogoImageTag":"logo"}
            """
        ).toMediaItem(server: makeServer("https://h/jf"))

        XCTAssertEqual(mapped.posterURL?.path, "/jf/Items/series/Images/Primary")
        XCTAssertEqual(query(mapped.posterURL)["tag"], "poster")
        XCTAssertEqual(mapped.logoURL?.path, "/jf/Items/logo-owner/Images/Logo")
        XCTAssertEqual(query(mapped.logoURL)["tag"], "logo")
        XCTAssertEqual(query(mapped.logoURL)["format"], "Png")
        // The episode's own Primary is its still frame.
        XCTAssertEqual(mapped.thumbURL?.path, "/jf/Items/ep/Images/Primary")
        XCTAssertEqual(query(mapped.thumbURL)["tag"], "still")
    }

    func testEpisodeWithoutParentArtworkUsesItsOwnPrimary() throws {
        let mapped = try item(
            #"{"Id":"ep","Type":"Episode","ImageTags":{"Primary":"still"},"SeriesId":"series"}"#
        ).toMediaItem(server: makeServer("https://h"))
        XCTAssertEqual(mapped.posterURL?.path, "/Items/ep/Images/Primary")
        XCTAssertNil(mapped.logoURL)
    }

    // MARK: - Series name

    func testOnlyEpisodesCarryASeriesName() throws {
        let server = try makeServer("https://h")
        let episode = try item(#"{"Id":"ep","Type":"Episode","SeriesName":"Show"}"#)
        XCTAssertEqual(episode.toMediaItem(server: server).seriesName, "Show")

        let movie = try item(#"{"Id":"m","Type":"Movie","SeriesName":"Show"}"#)
        XCTAssertNil(movie.toMediaItem(server: server).seriesName)
        XCTAssertNil(
            try item(#"{"Id":"ep","Type":"Episode"}"#).toMediaItem(server: server).seriesName)
    }

    // MARK: - People and studios

    func testPeopleMapToDomainWithAPortraitOnlyWhenTagged() throws {
        let detail = try item(
            """
            {"Id":"m","Type":"Movie","People":[
              {"Id":"a","Name":"Actor","Role":"Hero","Type":"Actor","PrimaryImageTag":"t"},
              {"Id":"d","Name":"Director","Role":" ","Type":"Director"}]}
            """
        ).toDetail(server: makeServer("https://h/jf"))

        XCTAssertEqual(detail.people.map(\.id), ["a", "d"])
        XCTAssertEqual(detail.people.map(\.name), ["Actor", "Director"])
        XCTAssertEqual(detail.people.map(\.role), ["Hero", nil])
        XCTAssertEqual(detail.people.map(\.type), ["Actor", "Director"])
        let portrait = detail.people.first?.imageURL
        XCTAssertEqual(portrait?.path, "/jf/Items/a/Images/Primary")
        XCTAssertEqual(query(portrait)["tag"], "t")
        XCTAssertEqual(query(portrait)["maxWidth"], "300")
        XCTAssertNil(detail.people.last?.imageURL)
    }

    func testUnusableAndRepeatedPeopleAreDropped() throws {
        let detail = try item(
            """
            {"Id":"m","People":[
              {"Name":"No ID"},
              {"Id":"blank","Name":"  "},
              {"Id":"p","Name":"Both","Type":"Director"},
              {"Id":"p","Name":"Both","Type":"Writer"}]}
            """
        ).toDetail(server: makeServer("https://h"))

        XCTAssertEqual(detail.people.map(\.id), ["p"])
        XCTAssertEqual(detail.people.first?.type, "Director")
    }

    func testStudiosAreTrimmedAndEmptyNamesDropped() throws {
        let detail = try item(
            #"{"Id":"m","Studios":[{"Name":" A "},{"Name":""},{"Id":"x"},{"Name":"B"}]}"#
        ).toDetail(server: makeServer("https://h"))
        XCTAssertEqual(detail.studios, ["A", "B"])
    }

    func testDetailWithoutCreditsHasEmptyLists() throws {
        let detail = try item(#"{"Id":"m"}"#).toDetail(server: makeServer("https://h"))
        XCTAssertTrue(detail.people.isEmpty)
        XCTAssertTrue(detail.studios.isEmpty)
    }

    func testDetailEncodedBeforeCreditsExistedStillDecodes() throws {
        let detail = MediaDetail(item: MediaItem(id: "m", kind: .movie, title: "M"))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as? [String: Any])
        object.removeValue(forKey: "people")
        object.removeValue(forKey: "studios")
        let decoded = try JSONDecoder().decode(
            MediaDetail.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, detail)
    }

    private func query(_ url: URL?) -> [String: String] {
        let items =
            url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }
}
