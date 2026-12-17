import CommandBook

/// The icon for the Return action: the shape of the button in a row should tell what clicking it will do (spec §8.5: state is not conveyed by color alone).
/// It lives in IMuxUI rather than CommandBook: the latter depends only on Foundation and does not know SF Symbols.
extension CommandCatalog.PrimaryAction {
    public var symbol: String {
        switch self {
        case .run: IMuxIcon.play
        // One already running (whether in tmux or in another terminal) means clicking is "go look at it", not start another copy.
        case .switchTo, .showWhere: IMuxIcon.switchTo
        case .complete: IMuxIcon.complete
        }
    }
}
