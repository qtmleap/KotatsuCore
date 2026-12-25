import Alamofire
import Foundation

/// One page of a whole library: `/Users/{id}/Items` with server-side sorting,
/// filtering and paging.
struct LibraryPageRequest: JFRequest {
    typealias Response = BaseItemQueryResultDTO
    let method: HTTPMethod = .get
    let userId: String
    let includeItemTypes: String
    let page: LibraryQuery

    init(userId: String, includeItemTypes: String, page: LibraryQuery) {
        self.userId = userId
        self.includeItemTypes = includeItemTypes
        self.page = page
    }

    var path: String { "/Users/\(userId)/Items" }
    var query: [String: String?] {
        [
            "IncludeItemTypes": includeItemTypes,
            "Recursive": "true",
            "StartIndex": "\(page.startIndex)",
            "Limit": "\(page.limit)",
            "SortBy": page.sort.sortBy,
            "SortOrder": page.sort.sortOrder,
            "Genres": page.genre,
            "Filters": page.unplayedOnly ? "IsUnplayed" : nil,
            // Paging needs the total; never turn it off here.
            "EnableTotalRecordCount": "true",
            "Fields": baseListFields,
            "ImageTypeLimit": "1",
            "EnableImageTypes": "Primary,Backdrop,Logo",
        ]
    }
}
