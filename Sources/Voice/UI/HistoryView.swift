import SwiftUI
import AppKit
import UniformTypeIdentifiers

private let historyDayHeaderFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEEE, MMMM d"
    return formatter
}()

private let historyTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    return formatter
}()

/// "Never lose a transcription" — the cornerstone History view. Newest-first
/// list of every completed dictation, searchable, with a per-row Copy button
/// and a visual flag for entries that were left on the clipboard (injection
/// failed or was skipped) rather than injected directly.
struct HistoryView: View {
    @ObservedObject var store: HistoryStore
    @ObservedObject var dictionaryStore: DictionaryStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var models: ModelManager
    @ObservedObject var style: StyleStore
    var asrEngineSelector: () -> ASREngineSelector?
    var onPractice: () -> Void

    @State private var searchText: String = ""
    @State private var copiedID: UUID?
    @State private var editingID: UUID?
    @State private var draftText: String = ""
    @State private var retries = HistoryRetryState()
    @State private var exportFailure = SaveFailureNotice()
    @State private var pendingDelete: HistoryEntry?
    @State private var showDeleteConfirmation = false
    @State private var pendingInsert: (text: String, app: StyleStore.ExternalApp)?
    @State private var showInsertConfirmation = false
    @State private var insertionStatus: String?
    @State private var showsEmptySearch = false
    @State private var scrollNearTop = true

    @FocusState private var isSearchFocused: Bool
    @FocusState private var focusedEditID: UUID?

    private var filteredEntries: [HistoryEntry] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return store.entries
        }
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.entries.filter { $0.hasDisplayableText && $0.text.localizedCaseInsensitiveContains(needle) }
    }

    /// `filteredEntries` bucketed by calendar day, day order preserved
    /// (entries are already newest-first, so the first day encountered is the
    /// most recent). Each bucket keeps its entries' original newest-first
    /// order.
    private var groupedEntries: [(day: Date, entries: [HistoryEntry])] {
        let calendar = Calendar.current
        var order: [Date] = []
        var buckets: [Date: [HistoryEntry]] = [:]

        for entry in filteredEntries {
            let day = calendar.startOfDay(for: entry.date)
            if buckets[day] == nil {
                buckets[day] = []
                order.append(day)
            }
            buckets[day]?.append(entry)
        }

        return order.map { (day: $0, entries: buckets[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let insertionStatus {
                HStack {
                    Text(insertionStatus).font(Theme.body(12))
                    Spacer()
                    Button("Dismiss") { self.insertionStatus = nil }
                        .buttonStyle(.plain)
                        .foregroundColor(Theme.primary)
                }
                .padding(12)
                .background(Theme.surface)
            }

            if !store.entries.isEmpty || showsEmptySearch {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        searchBar
                        exportMenu
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
            }

            if store.entries.isEmpty {
                emptyState
            } else if filteredEntries.isEmpty {
                noResultsState
            } else {
                list
            }
        }
        .background {
            if store.entries.isEmpty && !showsEmptySearch {
                Button("") {
                    showsEmptySearch = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
            }
        }
        .saveFailureBanner(store.saveFailure, onDismiss: store.dismissSaveFailure)
        .saveFailureBanner(exportFailure) { exportFailure.dismiss() }
        .confirmationDialog("Delete transcription?", isPresented: $showDeleteConfirmation,
                            titleVisibility: .visible, presenting: pendingDelete) { entry in
            if store.canDeleteLinkedAudio(for: entry) {
                Button("Delete transcription and recording", role: .destructive) {
                    delete(entry, includingAudio: true)
                }
            }
            Button(store.hasLinkedAudio(for: entry) ? "Delete transcription only" : "Delete transcription",
                   role: .destructive) {
                delete(entry, includingAudio: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            if store.canDeleteLinkedAudio(for: entry) {
                Text("Deleting only the transcription keeps the recording in storage. You can still include it when exporting unlinked recordings.")
            } else if store.hasLinkedAudio(for: entry) {
                Text("The recording will be kept.")
            } else {
                Text("This can’t be undone.")
            }
        }
        .confirmationDialog("Insert transcription?", isPresented: $showInsertConfirmation,
                            titleVisibility: .visible, presenting: pendingInsert) { request in
            Button("Insert in \(request.app.name)") { insert(request.text, into: request.app) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("Murmur will switch to \(request.app.name) and type at its current cursor.")
        }
        .onChange(of: showsEmptySearch) { _, showing in
            if showing { isSearchFocused = true }
        }
        .onChange(of: store.entries.isEmpty) { _, empty in
            if empty {
                showsEmptySearch = false
                searchText = ""
                isSearchFocused = false
            }
        }
        .onChange(of: editingID) { _, newValue in
            focusedEditID = newValue
        }
    }

    private var searchBar: some View {
        SearchBar(
            text: $searchText,
            placeholder: "Search transcriptions",
            resultCount: searchText.isEmpty ? nil : filteredEntries.count,
            isFocused: $isSearchFocused
        )
        .frame(maxWidth: .infinity)
    }

    private var exportMenu: some View {
        Menu {
            Button("Export as JSON…") { exportJSON() }
            Button("Export as Markdown…") { exportMarkdown() }
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 13))
                .foregroundColor(Theme.textSecondary)
                .padding(8)
                .murmurGlassCard()
        }
        .menuStyle(.borderlessButton)
        .disabled(store.entries.isEmpty)
        .help("Export history")
    }

    private func exportJSON() {
        guard let data = store.exportJSON() else {
            reportExportFailure()
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "murmur-history.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                reportExportFailure()
            }
        }
    }

    private func exportMarkdown() {
        let markdown = store.exportMarkdown()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "murmur-history.md"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                reportExportFailure()
            }
        }
    }

    private func reportExportFailure() {
        exportFailure.report("History could not be exported. Choose another location and try again.")
    }

    private var list: some View {
        ScrollView {
            ScrollViewReader { proxy in
                LazyVStack(spacing: 0) {
                    ForEach(groupedEntries, id: \.day) { group in
                        dayHeader(group.day)
                        ForEach(group.entries) { entry in
                            row(for: entry)
                                .id(entry.id)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            Divider().overlay(Theme.hairline)
                        }
                    }
                }
                .onChange(of: store.entries.first?.id) { _, newID in
                    guard let newID, scrollNearTop else { return }
                    withAnimation(Theme.easeOutOrNil()) {
                        proxy.scrollTo(newID, anchor: .top)
                    }
                }
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, offset in
            scrollNearTop = offset < 80
        }
    }

    private func dayHeader(_ day: Date) -> some View {
        Text(dayLabel(day))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.textSecondary)
            .textCase(.uppercase)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return historyDayHeaderFormatter.string(from: day)
    }

    private func row(for entry: HistoryEntry) -> some View {
        let hasAudio = store.hasLinkedAudio(for: entry)
        let hasText = entry.hasDisplayableText
        let choices = hasAudio ? retryChoices(entry) : nil
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(absoluteTime(entry.date))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }

            if editingID == entry.id {
                TextEditor(text: $draftText)
                    .font(Theme.body(13))
                    .foregroundColor(Theme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 60)
                    .padding(6)
                    .murmurGlassCard()
                    .focused($focusedEditID, equals: entry.id)
            } else if entry.failed && !hasText {
                Text(hasAudio ? "Recording available to retry." : "The recording is unavailable.")
                    .font(Theme.body(13))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(entry.text)
                    .font(Theme.body(13))
                    .foregroundColor(Theme.textPrimary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if retries.failed(entry.id) {
                Label(hasText ? "Retry failed. Your text is unchanged." : "Retry failed. Check the transcription engine.",
                      systemImage: "exclamationmark.triangle")
                    .font(Theme.body(12))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let instruction = entry.instruction {
                Text("Instruction: \(instruction)")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                // Chip cluster in a container so adjacent glass capsules
                // blend correctly.
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if entry.kind == .edit {
                            Text(entry.kind.rawValue)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Theme.textSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .murmurGlassCapsule()
                        }
                        engineChip(entry.engine)

                        if !entry.injected && !entry.failed {
                            clipboardChip(savedWithoutInsertion: entry.savedWithoutInsertion)
                        }

                        if entry.failed {
                            failedChip
                        }
                    }
                }

                Spacer()

                Group {
                    if hasAudio, editingID != entry.id, !retries.contains(entry.id) {
                        if let choices, choices.count > 1 {
                            Menu {
                                retryMenuItems(entry, choices)
                            } label: {
                                Text("Retry")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(Theme.primary)
                                    .padding(.vertical, 4)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Transcribe the recording again and save the result in History")
                        } else {
                            Button {
                                retryEntry(entry, choice: choices?.first)
                            } label: {
                                Text("Retry")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(Theme.primary)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.glass)
                            .help("Transcribe the recording again and save the result in History")
                        }
                    } else if retries.contains(entry.id) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    }
                }
                .fixedSize()

                if editingID == entry.id {
                    Button {
                        cancelEdit()
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])

                    Button {
                        saveEdit(for: entry)
                    } label: {
                        Text("Save")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Theme.primary)
                    }
                    .buttonStyle(.plain)
                } else {
                    if hasText {
                        actionButton("Edit", "pencil") { beginEdit(entry) }
                            .disabled(retries.contains(entry.id))
                        let copied = copiedID == entry.id
                        actionButton(
                            copied ? "Copied" : "Copy",
                            copied ? "checkmark" : "doc.on.doc",
                            color: copied ? Theme.primary : Theme.textSecondary
                        ) { copyEntry(entry) }
                    }
                    actionButton("Delete", "trash", color: Theme.recordRed) { requestDelete(entry) }
                        .disabled(retries.contains(entry.id))
                }
            }
        }
        .onExitCommand {
            if editingID != nil { cancelEdit() }
        }
        .contextMenu {
            if editingID != entry.id {
                if hasText {
                    Button("Edit") { beginEdit(entry) }
                        .disabled(retries.contains(entry.id))
                    Button("Copy") { copyEntry(entry) }
                    if let target = style.lastExternalApp {
                        Button("Insert in \(target.name)…") {
                            pendingInsert = (entry.text, target)
                            showInsertConfirmation = true
                        }
                    }
                }
                if hasAudio {
                    if let choices, choices.count > 1 {
                        retryMenuItems(entry, choices)
                            .disabled(retries.contains(entry.id))
                    } else {
                        Button("Retry") { retryEntry(entry, choice: choices?.first) }
                            .disabled(retries.contains(entry.id))
                    }
                }
                Divider()
                Button("Delete", role: .destructive) {
                    requestDelete(entry)
                }
                .disabled(retries.contains(entry.id))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(rowBackground(for: entry))
        .overlay(
            Rectangle()
                .fill(rowAccent(for: entry))
                .frame(width: 2),
            alignment: .leading
        )
    }

    private func actionButton(_ title: String, _ symbol: String, color: Color = Theme.textSecondary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundColor(color)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func requestDelete(_ entry: HistoryEntry) {
        pendingDelete = entry
        showDeleteConfirmation = true
    }

    private func delete(_ entry: HistoryEntry, includingAudio: Bool) {
        withAnimation(Theme.easeOutOrNil()) {
            store.delete(id: entry.id, deleteAudio: includingAudio)
        }
    }

    private func insert(_ text: String, into target: StyleStore.ExternalApp) {
        Task { @MainActor in
            guard let app = NSRunningApplication(processIdentifier: target.pid),
                  app.bundleIdentifier == target.bundleID, !app.isTerminated,
                  app.isActive || app.activate() else {
                insertionStatus = "Couldn’t activate \(target.name). Use Copy to paste manually."
                return
            }
            for _ in 0..<20 {
                if app.isActive { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard app.isActive else {
                insertionStatus = "Insertion cancelled because \(target.name) isn’t active."
                return
            }
            let result = await Task.detached(priority: .userInitiated) {
                TextInjector().insert(text, expectedTargetPID: target.pid, leaveClipboardOnTargetChange: false)
            }.value
            switch result {
            case .inserted:
                insertionStatus = "Sent to \(target.name)."
            case .deduped:
                insertionStatus = "Skipped a duplicate insertion."
            case .blockedBySecureInput:
                insertionStatus = "Secure Input prevented insertion in \(target.name)."
            case .failed:
                insertionStatus = "Couldn’t confirm insertion. Check \(target.name) before pasting manually."
            }
        }
    }

    private func rowBackground(for entry: HistoryEntry) -> Color {
        if entry.failed { return Theme.amberBgSubtle }
        return entry.injected || entry.savedWithoutInsertion ? Theme.bg : Theme.amberBg
    }

    private func rowAccent(for entry: HistoryEntry) -> Color {
        if entry.failed { return Theme.recordRed.opacity(0.55) }
        return entry.injected || entry.savedWithoutInsertion ? Color.clear : Theme.amberBorder
    }

    private func engineChip(_ engine: String) -> some View {
        Text(EngineDisplayName.displayName(for: engine))
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(Theme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .murmurGlassCapsule()
    }

    private var failedChip: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 10))
            Text(HistoryEntry.failedPlaceholderText)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(Theme.errorText)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .overlay(
            Capsule().stroke(Theme.recordRed.opacity(0.35), lineWidth: 1)
        )
        .clipShape(Capsule())
    }

    private func clipboardChip(savedWithoutInsertion: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "clipboard")
                .font(.system(size: 10))
            Text(savedWithoutInsertion ? "Saved in History" : "Left on clipboard")
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(Theme.amberText)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .overlay(
            Capsule().stroke(Theme.amberBorder, lineWidth: 1)
        )
        .clipShape(Capsule())
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 30))
                .foregroundColor(Theme.primary)
            Text("Try your first dictation")
                .font(Theme.serifTitle(23))
            Text("Hold \(settings.activationKeyOption.displayName) to speak, then release to insert text.")
                .font(Theme.body(14))
            DictationEngineStatus(settings: settings, models: models)
            Button("Try in Scratchpad", action: onPractice)
                .buttonStyle(.glassProminent)
                .tint(Theme.lavender)
                .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noResultsState: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("No matching transcriptions")
                .font(Theme.body(13))
                .foregroundColor(Theme.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func absoluteTime(_ date: Date) -> String {
        historyTimeFormatter.string(from: date)
    }

    private func copyEntry(_ entry: HistoryEntry) {
        store.copyToPasteboard(entry)
        copiedID = entry.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Theme.copyConfirmSeconds) {
            if copiedID == entry.id { copiedID = nil }
        }
    }

    /// Where a retry can go: first where the take went before, then the
    /// current engine when that is somewhere else (named, so uploading a
    /// take recorded on this Mac is always an explicit choice).
    private func retryChoices(_ entry: HistoryEntry) -> [HistoryRetryChoice]? {
        guard let selector = asrEngineSelector() else { return nil }
        return HistoryRetryChoice.options(engineID: entry.engine, selector: selector, defaults: settings.defaults)
    }

    @ViewBuilder
    private func retryMenuItems(_ entry: HistoryEntry, _ choices: [HistoryRetryChoice]) -> some View {
        let serverName = VoiceDefaults.shared.string(forKey: MacShare.pairedServerNameKey)
        ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
            Button(choice.title(serverName: serverName)) {
                retryEntry(entry, choice: choice)
            }
        }
    }

    private func retryEntry(_ entry: HistoryEntry, choice: HistoryRetryChoice?) {
        guard retries.begin(entry.id) else { return }
        guard let selector = asrEngineSelector(),
              let route = choice?.resolve(engineID: entry.engine, selector: selector) else {
            retries.finish(entry.id, succeeded: false)
            return
        }
        store.retryTranscription(id: entry.id, asrSelector: selector, route: route) { succeeded in
            DispatchQueue.main.async {
                retries.finish(entry.id, succeeded: succeeded)
            }
        }
    }

    private func beginEdit(_ entry: HistoryEntry) {
        editingID = entry.id
        draftText = entry.text
        focusedEditID = entry.id
    }

    private func cancelEdit() {
        editingID = nil
        focusedEditID = nil
    }

    private func saveEdit(for entry: HistoryEntry) {
        if entry.isLearnableEditSource {
            dictionaryStore.learn(from: entry.text, to: draftText, userInitiated: true)
        }
        store.updateText(id: entry.id, newText: draftText)
        editingID = nil
        focusedEditID = nil
    }
}

struct HistoryRetryState {
    private var ids: Set<UUID> = []
    private var failures: Set<UUID> = []

    func contains(_ id: UUID) -> Bool { ids.contains(id) }
    func failed(_ id: UUID) -> Bool { failures.contains(id) }

    mutating func begin(_ id: UUID) -> Bool {
        failures.remove(id)
        return ids.insert(id).inserted
    }

    mutating func finish(_ id: UUID, succeeded: Bool = true) {
        guard ids.remove(id) != nil else { return }
        if !succeeded { failures.insert(id) }
    }
}

/// Menu rendering only needs the saved address. Resolve credentials on click
/// and refuse the retry if the destination changed while the menu was open.
struct HistoryRetryChoice {
    private let preview: TakeRoute
    private let asBefore: Bool

    static func options(engineID: String, selector: ASREngineSelector, defaults: UserDefaults) -> [Self] {
        let before = TakeRoute.recorded(engineID: engineID, localModel: selector.selectedModel,
            savedServer: {
                guard let address = defaults.string(forKey: SelfHostedConnection.addressKey) else { return nil }
                return SelfHostedConfig.parse(address: address, token: "", pairedWithApp: true)
            }, fallbackToLocal: selector.selfHostedFallbackToLocal, preferredCloudModel: selector.cloudModel)
        var now = selector.currentTakeRoute()
        now.server?.token = ""
        let first = Self(preview: before, asBefore: true)
        return before.sameDestination(as: now) ? [first] : [first, Self(preview: now, asBefore: false)]
    }

    func title(serverName: String?) -> String {
        preview.retryTitle(asBefore: asBefore, serverName: serverName)
    }

    func resolve(engineID: String, selector: ASREngineSelector) -> TakeRoute? {
        let route = asBefore ? selector.recordedTakeRoute(engineID: engineID) : selector.currentTakeRoute()
        return preview.sameDestination(as: route) ? route : nil
    }
}
