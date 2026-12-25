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

    /// Jellyfin applies every listed filter; nil omits the parameter.
    private var filters: String? {
        let active = [
            page.unplayedOnly ? "IsUnplayed" : nil, page.favoritesOnly ? "IsFavorite" : nil,
        ].compactMap { $0 }
        return active.isEmpty ? nil : active.joined(separator: ",")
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
            "Filters": filters,
            // Paging needs the total; never turn it off here.
            "EnableTotalRecordCount": "true",
            "Fields": baseListFields,
            "ImageTypeLimit": "1",
            "EnableImageTypes": "Primary,Backdrop,Logo",
        ]
    }
}
