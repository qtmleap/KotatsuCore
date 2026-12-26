import XCTest

@testable import KotatsuCore

/// Core leaves user-facing fallbacks to the localized UI.
final class CorePresentationTextTests: XCTestCase {
    private func groupName(_ json: String) throws -> String {
        try JellyfinJSON.decoder.decode(SyncPlayGroupInfoDTO.self, from: Data(json.utf8))
            .toDomain().name
    }

    func testMissingOrBlankGroupNameMapsToAnEmptyName() throws {
        XCTAssertEqual(try groupName(#"{"GroupId":"g"}"#), "")
        XCTAssertEqual(try groupName(#"{"GroupId":"g","GroupName":null}"#), "")
        XCTAssertEqual(try groupName(#"{"GroupId":"g","GroupName":""}"#), "")
        XCTAssertEqual(try groupName(#"{"GroupId":"g","GroupName":" \t\r\n "}"#), "")
    }

    func testGroupNameIsTrimmedButOtherwiseKept() throws {
        XCTAssertEqual(try groupName(#"{"GroupId":"g","GroupName":" \n映画 の夜\n "}"#), "映画 の夜")
    }

    func testSubtitleMethodNamesAreEnglish() {
        XCTAssertEqual(SubtitleProfileDescriptor.Method.external.displayName, "External")
        XCTAssertEqual(SubtitleProfileDescriptor.Method.hls.displayName, "HLS")
        XCTAssertEqual(SubtitleProfileDescriptor.Method.encode.displayName, "Burn-in")
        XCTAssertEqual(SubtitleProfileDescriptor.Method.embed.displayName, "Embedded")
    }
}
