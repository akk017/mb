import MiniBrainCore
import SwiftUI

/// Search page: a full-width query box (fields, and/or/not, dates), example
/// queries to start from, and parse errors shown right under the box.
struct SearchPage: View {
    @Bindable var model: LibraryViewModel
    @FocusState private var focused: Bool
    @State private var completionIndex = 0
    @State private var completionsDismissedFor: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            field
            // Suggestions hang below the box, over the results.
            Color.clear.frame(height: 0).overlay(alignment: .topLeading) {
                let items = completions
                if !items.isEmpty {
                    CompletionList(items: items, selected: min(completionIndex, items.count - 1), onPick: accept)
                        .padding(.leading, 38)
                        .padding(.top, 4)
                }
            }
            .zIndex(1)
            if let error = model.errorMessage {
                Text(error).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .onAppear { focused = true }
        .onChange(of: model.searchFocusRequest) { focused = true }
    }

    private var field: some View {
        HStack(alignment: .center, spacing: 10) {
            Icon(.search, size: 15).foregroundStyle(Theme.secondary)
            TextField("Search", text: $model.searchText, prompt: Text(#"Words, or e.g. title contains "walnut" and after >= 2 Nov 2026"#)
                .foregroundStyle(Theme.tertiary), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...4)
                .focused($focused)
                .onKeyPress(.downArrow) { moveCompletion(1) }
                .onKeyPress(.upArrow) { moveCompletion(-1) }
                .onKeyPress(.tab) { acceptCurrentCompletion() }
                .onKeyPress(.return) {
                    // Return picks a suggestion, else searches now (no newline).
                    if acceptCurrentCompletion() == .ignored { model.searchNow() }
                    return .handled
                }
                .onKeyPress(.escape) {
                    if completions.isEmpty { focused = false } else { completionsDismissedFor = model.searchText }
                    return .handled
                }
                .onChange(of: model.searchText) {
                    completionIndex = 0
                    if completionsDismissedFor != model.searchText { completionsDismissedFor = nil }
                }
            if !model.searchText.isEmpty {
                Button { model.searchText = "" } label: { Icon(.circleX, size: 14) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.tertiary)
                    .help("Clear")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 38)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(focused ? Theme.accent.opacity(0.6) : Theme.divider))
    }

    // MARK: Suggestions (tag:/kind: completion)

    private var completions: [SearchCompletion.Suggestion] {
        guard focused, completionsDismissedFor != model.searchText else { return [] }
        return SearchCompletion.suggestions(
            for: model.searchText,
            context: .init(tags: model.allTags, customTypes: model.customTypes.map(\.name),
                           customFields: Array(Set(model.customTypes.flatMap { $0.fields.map(\.name) })).sorted()))
    }

    private func accept(_ suggestion: SearchCompletion.Suggestion) {
        model.searchText = SearchCompletion.apply(suggestion, to: model.searchText)
        completionIndex = 0
        focused = true
    }

    private func moveCompletion(_ delta: Int) -> KeyPress.Result {
        let count = completions.count
        guard count > 0 else { return .ignored }
        completionIndex = (min(completionIndex, count - 1) + delta + count) % count
        return .handled
    }

    private func acceptCurrentCompletion() -> KeyPress.Result {
        let items = completions
        guard !items.isEmpty else { return .ignored }
        accept(items[min(completionIndex, items.count - 1)])
        return .handled
    }
}
