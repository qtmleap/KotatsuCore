import Kingfisher
import XCTest

@testable import KotatsuCore

final class KingfisherDefaultOptionsTests: XCTestCase {
    /// Views that set no options of their own inherit these.
    func testImagesAreDecodedInTheBackgroundExceptOnTVOS() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        for auth in [nil, JellyfinImageAuth(serverURL: url, headerValue: "h")] {
            let options = JellyfinKingfisher.defaultOptions(auth: auth)
            let decodes = KingfisherParsedOptionsInfo(options).backgroundDecode
            #if os(tvOS)
                XCTAssertFalse(decodes, "corrupts JPEGs on Apple TV HD")
            #else
                XCTAssertTrue(decodes)
            #endif
        }
    }
}
