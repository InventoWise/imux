import Testing
@testable import IMuxUI

@Suite("path bar menu: copy relative path")
struct PathMenuTests {
    @Test("under the session start directory: prefix removed; the directory itself: .")
    func inside() {
        #expect(PathMenu.relative("/u/p/shop/api", to: "/u/p/shop") == "api")
        #expect(PathMenu.relative("/u/p/shop", to: "/u/p/shop/") == ".")
    }

    @Test("not under it: walk up with ..; a same-name prefix does not count as a subdirectory")
    func outside() {
        #expect(PathMenu.relative("/u/p/web", to: "/u/p/api") == "../web")
        #expect(PathMenu.relative("/u/p/apix", to: "/u/p/api") == "../apix")
    }

    @Test("no start directory: fall back to the absolute path")
    func noBase() {
        #expect(PathMenu.relative("/u/p", to: nil) == "/u/p")
        #expect(PathMenu.relative("/u/p", to: "") == "/u/p")
    }

    /// The two menus (path bar, file row) have the same set of items; with an adopt action (`adopt`) there is one more item after the separator,
    /// and the file row passes no `adopt`, so it does not get it. The former `SessionSectionTests.pathMenuAdopt` is merged here.
    @Test("the two menus have the same set of items; with an adopt action one more, the file row does not get it")
    func items() {
        #expect(PathMenu.items(path: "/a", base: nil).map(\.title) == ["Copy Relative Path", "Copy Absolute Path"])
        #expect(PathMenu.items(path: "/a", base: "/b").map(\.title) == ["Copy Relative Path", "Copy Absolute Path"])
        #expect(PathMenu.items(path: "/a", base: "/b", adopt: {}).map(\.title)
                == ["Copy Relative Path", "Copy Absolute Path", "", "Move to the Group of the Current Folder"])
    }
}
