import AppKit
import SwiftUI
import Testing
@testable import MiniBrainCore
@testable import MiniBrainUI

@Suite @MainActor struct SearchPageTests {
    func make() async throws -> (TestEnv, LibraryViewModel) {
        let env = try TestEnv()
        _ = try env.makeItem(.link, title: "Walnut Desk", url: "https://github.com/desk")
        _ = try env.makeItem(.image, title: "Brass Lamp")
        let vm = LibraryViewModel(search: SearchService(database: env.db, parser: QueryParser(timeZone: utc)),
                                  repository: env.repo, clock: env.clock)
        vm.timeZone = utc
        await vm.performSearch()
        return (env, vm)
    }

    @Test func searchPageRunsFieldQueries() async throws {
        let (_, vm) = try await make()
        vm.filters.type = .image
        vm.showSearch()
        #expect(vm.showingSearch)
        #expect(vm.filters.isEmpty)                       // the page searches everything
        vm.searchText = #"url startswith "https://github" or title contains lamp"#
        vm.searchNow()
        await vm.searchTaskForTesting?.value
        #expect(Set(vm.results.map(\.item.title)) == ["Walnut Desk", "Brass Lamp"])
        vm.searchText = "titel contains x"
        vm.searchNow()
        await vm.searchTaskForTesting?.value
        #expect(vm.errorMessage?.contains("did you mean title") == true)
    }

    @Test func leavingSearchClearsTheQuery() async throws {
        let (_, vm) = try await make()
        vm.showSearch()
        vm.searchText = "walnut"
        vm.filters.type = .link                           // clicking a Kind row
        #expect(!vm.showingSearch && vm.searchText.isEmpty)

        vm.showSearch(); vm.searchText = "x"
        vm.showingTrash = true
        #expect(!vm.showingSearch && vm.searchText.isEmpty)

        vm.showSearch(); vm.searchText = "x"
        vm.showAllItems()
        #expect(!vm.showingSearch && vm.searchText.isEmpty)
    }

    @Test func showSearchRequestsFocus() async throws {
        let (_, vm) = try await make()
        let before = vm.searchFocusRequest
        vm.showSearch()
        #expect(vm.searchFocusRequest == before + 1)
    }

    @Test func pageRenders() async throws {
        let (_, vm) = try await make()
        vm.showSearch()
        let host = NSHostingView(rootView: SearchPage(model: vm).frame(width: 700))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height >= 38)            // compact box (38 pt)
    }

    @Test func fieldQueriesNeverGoToNaturalLanguage() throws {
        let parser = QueryParser()
        for q in ["title contains walnut and after >= 2 Nov 2026", "walnut or brass or teak lamp please"] {
            #expect(!NLQueryService.looksNatural(q, parsed: try parser.parse(q)), "\(q)")
        }
    }
}
