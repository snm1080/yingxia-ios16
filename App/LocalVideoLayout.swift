import Foundation

/// `horizontal` is the Watching page's existing portrait-grid preference.
/// Preserve that stored value while adding a distinct 16:9 artwork layout.
enum LocalVideoLayout: String, CaseIterable {
    case list
    case portrait = "horizontal"
    case landscape

    static let historyKey = "local.library.historyLayout"
    static let searchKey = "local.search.resultLayout"

    var next: Self {
        switch self {
        case .list: .portrait
        case .portrait: .landscape
        case .landscape: .list
        }
    }

    var title: String {
        switch self {
        case .list: "列表"
        case .portrait: "竖版海报"
        case .landscape: "横版海报（16:9）"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .portrait: "square.grid.2x2"
        case .landscape: "rectangle.grid.1x2"
        }
    }

    static func search(stored: String, legacyShowsList: Bool) -> Self {
        Self(rawValue: stored) ?? (legacyShowsList ? .list : .portrait)
    }
}
