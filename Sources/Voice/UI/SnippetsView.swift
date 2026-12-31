import SwiftUI

/// Flat snippet list — mirrors `DictionaryView`'s structure/style. Full CRUD
/// via a simple add form (trigger + expansion) and per-row edit/delete.
struct SnippetsView: View {
    @ObservedObject var store: SnippetsStore

    @State private var previewText: String?
    @State private var newTrigger: String = ""
    @State private var newExpansion: String = ""
    @State private var addError: String?
    @State private var editError: String?
    @State private var searchText: String = ""
    @State private var editingID: UUID?
    @State private var editTrigger: String = ""
    @State private var editExpansion: String = ""
    @State private var pendingDeleteSnippet: Snippet?
    @State private var showDeleteConfirmation = false

    @FocusState private var isSearchFocused: Bool
    @FocusState private var focusedEditID: UUID?

    private var filteredSnippets: [Snippet] {
        guard !searchText.trimmingCharacters(in: .whitespaces).isEmpty else {
            return store.snippets
        }
        let needle = searchText.lowercased()
        return store.snippets.filter {
            $0.trigger.lowercased().contains(needle) ||
            $0.expansion.lowercased().contains(needle)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            composer
            Divider().overlay(Theme.hairline)
            searchBar

            if store.snippets.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .saveFailureBanner(store.saveFailure, onDismiss: store.dismissSaveFailure)
        .confirmDelete(
            isPresented: $showDeleteConfirmation,
            title: "Delete snippet?",
            onConfirm: {
                if let snippet = pendingDeleteSnippet {
                    withAnimation(Theme.easeOutOrNil()) {
                        store.delete(snippet)
                    }
                }
                pendingDeleteSnippet = nil
            }
        )
        .sheet(isPresented: Binding(
            get: { previewText != nil },
            set: { if !$0 { previewText = nil } }
        )) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Expansion preview").font(Theme.serifTitle(22))
                ScrollView {
                    Text(verbatim: previewText ?? "")
                        .font(Theme.body(14))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Done") { previewText = nil }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 380, height: 280)
            .background(Theme.bg)
        }
        .onChange(of: editingID) { _, newValue in
            focusedEditID = newValue
        }
    }

    // MARK: - Composer (add new snippet)

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Spoken phrase")
                .font(Theme.body(12, weight: .medium))
                .foregroundColor(Theme.textSecondary)
            TextField("my email address", text: $newTrigger)
                .accessibilityLabel("Spoken phrase")
                .textFieldStyle(.plain)
                .font(Theme.body(13))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .murmurGlassCard()

            HStack {
                Text("Expansion")
                Spacer()
                Button("Preview") { previewText = newExpansion.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.primary)
                    .disabled(newExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .font(Theme.body(12, weight: .medium))
            .foregroundColor(Theme.textSecondary)
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Expansion", text: $newExpansion, prompt: Text(verbatim: "me@example.com"), axis: .vertical)
                    .accessibilityLabel("Expansion")
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(Theme.body(13))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .murmurGlassCard()
                    .submitLabel(.return)

                Button("Add snippet", action: addSnippet)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .foregroundColor(Theme.ctaText)
                    .tint(Theme.lavender)
                    .font(.system(size: 13, weight: .semibold))
                    .disabled(
                        editingID != nil ||
                        newTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        newExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
            }

            if let addError {
                Text(addError)
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            }
        }
        .padding(14)
    }

    private func addSnippet() {
        let trigger = newTrigger.trimmingCharacters(in: .whitespaces)
        let expansion = newExpansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !expansion.isEmpty else { return }
        guard !store.hasTrigger(trigger) else {
            addError = "A snippet with that trigger already exists."
            return
        }
        addError = nil
        store.add(trigger: trigger, expansion: expansion)
        newTrigger = ""
        newExpansion = ""
    }

    // MARK: - Search

    private var searchBar: some View {
        SearchBar(
            text: $searchText,
            placeholder: "Search snippets",
            resultCount: searchText.isEmpty ? nil : filteredSnippets.count,
            isFocused: $isSearchFocused
        )
        .padding(12)
    }

    // MARK: - List

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(filteredSnippets) { snippet in
                    Group {
                        if editingID == snippet.id {
                            editRow(for: snippet)
                        } else {
                            row(for: snippet)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    Divider().overlay(Theme.hairline)
                }
            }
        }
    }

    private func row(for snippet: Snippet) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(snippet.trigger)
                    .font(Theme.body(14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(snippet.expansion)
                    .font(Theme.body(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
            }

            Spacer()

            Button {
                beginEdit(snippet)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Edit")
            .accessibilityLabel("Edit")

            Button {
                pendingDeleteSnippet = snippet
                showDeleteConfirmation = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Delete")
            .accessibilityLabel("Delete")
        }
        .contextMenu {
            Button("Preview") { previewText = snippet.expansion }
            Button("Edit") { beginEdit(snippet) }
            Button("Delete", role: .destructive) {
                pendingDeleteSnippet = snippet
                showDeleteConfirmation = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func editRow(for snippet: Snippet) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Trigger", text: $editTrigger)
                .textFieldStyle(.plain)
                .font(Theme.body(13))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .murmurGlassCard(cornerRadius: Theme.cornerRadiusCompact)
                .focused($focusedEditID, equals: snippet.id)
                .onSubmit { saveEdit(for: snippet) }

            TextField("Expansion", text: $editExpansion, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(Theme.body(13))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .murmurGlassCard(cornerRadius: Theme.cornerRadiusCompact)
                .submitLabel(.return)

            if let editError {
                Text(editError)
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            }

            HStack(spacing: 8) {
                Button("Preview") { previewText = editExpansion.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.primary)
                Spacer()
                Button("Cancel") { cancelEdit() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
                    .keyboardShortcut(.escape, modifiers: [])

                Button("Save") { saveEdit(for: snippet) }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.lavender)
                    .font(.system(size: 12, weight: .semibold))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(
                        editTrigger.trimmingCharacters(in: .whitespaces).isEmpty ||
                        editExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onExitCommand { cancelEdit() }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "scissors")
                .font(.system(size: 28))
                .foregroundColor(Theme.textSecondary)
            Text("No snippets yet")
                .font(Theme.body(13))
                .foregroundColor(Theme.textSecondary)
            Text("Say a trigger phrase to expand it automatically")
                .font(Theme.body(12))
                .foregroundColor(Theme.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func beginEdit(_ snippet: Snippet) {
        editError = nil
        editingID = snippet.id
        editTrigger = snippet.trigger
        editExpansion = snippet.expansion
        focusedEditID = snippet.id
    }

    private func cancelEdit() {
        editError = nil
        editingID = nil
        focusedEditID = nil
    }

    private func saveEdit(for snippet: Snippet) {
        // A blank expansion would make expand() replace the trigger phrase
        // with empty string — silently deleting it from dictations.
        let trigger = editTrigger.trimmingCharacters(in: .whitespaces)
        let expansion = editExpansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !expansion.isEmpty else { return }
        var updated = snippet
        updated.trigger = trigger
        updated.expansion = expansion
        guard !store.triggerChangedToDuplicate(updated) else {
            editError = "Another snippet already uses that trigger."
            return
        }
        editError = nil
        store.update(updated)
        editingID = nil
        focusedEditID = nil
    }
}
