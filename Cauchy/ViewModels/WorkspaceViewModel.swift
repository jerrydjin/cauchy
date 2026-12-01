import AppKit
import Foundation
import FoundationModels
import Observation
import PDFKit
import UniformTypeIdentifiers

private let invertPageColorsKey = "reading.invertPageColors"

@MainActor
@Observable
final class WorkspaceViewModel: Equatable {
    /// Identity, not contents: `focusedSceneValue` needs to tell one window's
    /// workspace from another's, and comparing two live reading sessions field
    /// by field would mean nothing.
    nonisolated static func == (lhs: WorkspaceViewModel, rhs: WorkspaceViewModel) -> Bool {
        lhs === rhs
    }

    var workspace: DocumentWorkspace?
    var pdfDocument: PDFDocument?
    var bookmarkData: Data?
    /// Soft wash over the passage a page tag opened. Cleared when the reader
    /// scrolls that passage away. Not a saved highlight.
    private(set) var citationHighlight: CitationPassageHighlight?
    private var citationHighlightArmed = false

    var contextPanelVisible = true
    var sidebarVisible = true
    var sidebarContentMode: SidebarContentMode = .thumbnails
    var pdfPageLayoutMode: PDFPageLayoutMode = .continuousScroll

    /// Latest one-shot command for the PDF view; consumed by the representable
    /// when `pdfViewCommandRevision` changes.
    private(set) var pdfViewCommand: PDFViewCommand?
    private(set) var pdfViewCommandRevision: UUID?

    /// Night-reading mode: inverts page luminance while roughly preserving hue.
    /// App-level preference, not per-workspace.
    var invertPageColors = UserDefaults.standard.bool(forKey: invertPageColorsKey) {
        didSet {
            UserDefaults.standard.set(invertPageColors, forKey: invertPageColorsKey)
        }
    }

    var selectionModeActive = false
    var showOCRResult = false
    var ocrResult: OCRResult?
    var ocrPreviewImage: CGImage?
    var isProcessingOCR = false
    var errorMessage: String?

    var viewportCoordinator = ViewportCoordinator()
    let pageThumbnailCache = PageThumbnailCache()
    var highlightStore = HighlightStore()
    var contextEngine = ContextEngineViewModel()
    var selectionThread = SelectionThreadViewModel()
    /// The passage the reader selected to ask about. A page tag never writes this.
    private var pinnedPassageChip = PinnedPassageChip()
    var pinnedPassage: PinnedPassage? { pinnedPassageChip.passage }
    var referenceIndex = DocumentReferenceIndex()
    var find = PDFFindModel()
    var jump = JumpPaletteModel()
    var isIndexingReferences = false
    var referenceIndexProgress: Double = 0
    var referenceIndexError: String?
    /// Non-blocking notice for a partially failed index (hover still works
    /// with what was indexed; the failed pages retry next open).
    var referenceIndexWarning: String?
    /// What built the loaded index, for the Reference panel footer. nil until
    /// a build finishes (or while one is running).
    var referenceIndexProvenance: ReferenceIndexProvenance?
    /// Rebuilt when the index or the PDF changes. Not observed: writing it
    /// from a view update must not schedule another update.
    @ObservationIgnored private var followUpCacheKey = ""
    @ObservationIgnored private var followUpCache: [ReaderFollowUpStatement] = []

    /// The window's own undo manager, handed down from the view layer. Using
    /// the window's rather than a private one is what puts these steps behind
    /// the standard Edit ▸ Undo item — and what leaves text fields their own
    /// undo while they have focus, since the field editor answers first.
    var hostUndoManager: UndoManager?
    /// The window this workspace is being read in, so a duplicate open can
    /// bring it forward instead of opening the document twice.
    weak var hostWindow: NSWindow?
    /// Stands in before a window has handed one down (and in previews), so
    /// registration never has to be conditional.
    private let fallbackUndoManager = UndoManager()

    var undoManager: UndoManager { hostUndoManager ?? fallbackUndoManager }

    let persistence = DocumentPersistenceService.shared
    private var securityScopedURL: URL?
    private var referenceIndexTask: Task<Void, Never>?
    private var referenceRebuildID: UUID?
    /// Ask-time hybrid index. Not started at open; see `LexicalIndexGate`.
    private let lexicalGate = LexicalIndexGate.production()
    private var lexicalGeneration = UUID()
    private var lexicalDocumentURL: URL?
    /// Structure and bibliography walk started when a document opens.
    private var textPreparationTask: Task<Void, Never>?
    /// The in-flight Ask, retained so the user can stop it. Cancelling it
    /// terminates the CLI child process / cloud stream.
    private var askTask: Task<Void, Never>?
    /// Breathes the page highlight while `answeringHighlightID` is set.
    private var pulseTask: Task<Void, Never>?
    /// Thread-naming jobs in flight, keyed by highlight, so a follow-up
    /// question doesn't start a second one for the same thread and closing the
    /// document cancels them all.
    private var titleTasks: [UUID: Task<Void, Never>] = [:]
    /// Names threads that predate this document being opened, one at a time in
    /// the background.
    private var titleBackfillTask: Task<Void, Never>?

    init() {
        find.currentPageProvider = { [weak self] in
            self?.viewportCoordinator.viewport.pageIndex ?? 0
        }
        jump.catalogueID = { [weak self] in
            self?.jumpCatalogueID() ?? 0
        }
        jump.source = { [weak self] in
            guard let self else { return nil }
            return DocumentFind.Source(
                entries: self.referenceIndex.searchEntries(),
                pages: self.jumpPageTexts(),
                catalogueID: self.jumpCatalogueID()
            )
        }
        jump.onJump = { [weak self] hit in
            self?.find.activate(hit)
        }
        // Same long-lived instance across documents (cleared/refilled per open),
        // so wiring once is enough.
        selectionThread.referenceIndex = referenceIndex
        selectionThread.documentIndexProvider = { [weak self] in
            guard let self else { return nil }
            return await self.documentIndexForAsk()
        }
    }

    var documentTitle: String {
        workspace?.documentURL.deletingPathExtension().lastPathComponent ?? "No Document"
    }

    var windowTitle: String {
        pdfDocument != nil ? documentTitle : "Cauchy"
    }

    var pageCount: Int {
        pdfDocument?.pageCount ?? 0
    }

    var currentPage: Int {
        viewportCoordinator.viewport.pageIndex + 1
    }

    /// A live text selection that hasn't been saved as a highlight yet — what
    /// Reading ▸ Highlight Selection acts on.
    var canSaveTextSelection: Bool {
        guard let thread = selectionThread.activeThread else { return false }
        return !thread.isPersisted
    }

    var readingAssistantAvailability: ReadingAssistantAvailability {
        ReadingAssistantFactory.availability
    }

    func refreshReadingAssistant() {
        selectionThread.reloadAssistant(
            documentTitle: documentTitle,
            includeSelectedPassage: pinnedPassage != nil
        )
        Task { await ProviderReadinessStore.shared.probeIfNeededCurrentSelection() }
    }

    var contextPanelWidth: CGFloat {
        get { workspace?.contextPanelWidth ?? 380 }
        set {
            workspace?.contextPanelWidth = min(640, max(300, newValue))
            persistWorkspace()
        }
    }

    func openDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await openDocument(at: url) }
    }

    func openDocument(at url: URL) async {
        await openDocument(at: url, selecting: nil)
    }

    /// `selecting` scrolls to and opens one highlight once the document is up —
    /// how a library-wide search result gets the reader to the thing they
    /// searched for rather than to page one.
    func openDocument(at url: URL, selecting highlightID: UUID?) async {
        await openDocument(at: url, selecting: highlightID, adopting: nil)
    }

    /// `adopting` re-homes an existing saved workspace onto a new file path —
    /// the relocation case, where the reader has just pointed the app at a PDF
    /// that moved and expects to find their highlights still on it.
    func openDocument(
        at url: URL,
        selecting highlightID: UUID?,
        adopting adopted: PersistedWorkspace?
    ) async {
        // One document, one window. Opening a PDF a second time — from Finder,
        // from Recents, from a search result — belongs in the window that
        // already has it, not in a second reader saving over the same file.
        if let existing = OpenDocumentRegistry.shared.holder(of: url), existing !== self {
            existing.hostWindow?.makeKeyAndOrderFront(nil)
            if let highlightID {
                existing.selectHighlight(id: highlightID)
            }
            // A window macOS opened just to receive this file has nothing in
            // it; leaving it behind as an empty dashboard is worse than
            // closing it.
            if pdfDocument == nil, workspace == nil {
                hostWindow?.close()
            }
            return
        }

        cancelBackgroundPreparation()
        stopSecurityScopedAccess()
        // An ask still streaming from the previous document would otherwise
        // persist its answer as a highlight on the new one.
        stopThreadMessage()
        // Stop embedding the document we're leaving. The URL and any index
        // already installed stay until the new file actually opens, so a
        // cancelled open does not drop retrieval for the one still on screen.
        lexicalGate.cancelAndReset()
        cancelThreadTitleWork()
        pageThumbnailCache.removeAll()

        var persisted = adopted
        if persisted == nil {
            persisted = try? await persistence.loadWorkspace(for: url)
        }

        var resolvedURL = url
        if adopted == nil, let bookmark = persisted?.bookmarkData,
           let bookmarkURL = try? persistence.resolveBookmark(bookmark) {
            resolvedURL = bookmarkURL
        } else {
            _ = url.startAccessingSecurityScopedResource()
        }
        securityScopedURL = resolvedURL

        guard let document = PDFDocument(url: resolvedURL) else {
            stopSecurityScopedAccess()
            // A PDF that has been moved or renamed since it was last read is
            // the ordinary case here, not a corrupt file — so offer to point
            // the app at it again rather than dead-ending on an alert.
            if !FileManager.default.fileExists(atPath: resolvedURL.path),
               let relocated = promptToLocate(missing: resolvedURL) {
                await openDocument(at: relocated, selecting: highlightID, adopting: persisted)
            } else {
                errorMessage = "Could not open “\(url.lastPathComponent)”. The file may have been moved, renamed, or damaged."
            }
            return
        }

        // Undo steps close over highlights of the document that produced them;
        // carrying them into the next one would re-add a highlight where it
        // never existed.
        undoManager.removeAllActions()

        pdfDocument = document
        selectionThread.pdfDocument = document
        OpenDocumentRegistry.shared.claim(resolvedURL, by: self)
        find.attach(to: document)
        jump.dismiss()
        bookmarkData = try? persistence.createBookmark(for: resolvedURL)

        let isNewDocument: Bool
        if let persisted {
            isNewDocument = false
            workspace = persisted.workspace
            workspace?.documentURL = resolvedURL
            workspace?.lastOpenedAt = Date()
            viewportCoordinator.viewport = persisted.workspace.primaryViewport
            highlightStore.load(from: persisted.workspace)
            // A relocated document needs the bookmark just minted for its new
            // path, never the stale one that pointed at where it used to be.
            if adopted == nil, let bookmark = persisted.bookmarkData {
                bookmarkData = bookmark
            }
        } else {
            isNewDocument = true
            workspace = DocumentWorkspace(documentURL: resolvedURL)
            highlightStore.highlights = []
        }

        contextEngine.reset()
        selectionThread.activeThread = nil
        clearPinnedPassage()
        workspace?.lastOpenedAt = Date()
        applyRestoredViewport(isNewDocument: isNewDocument)
        syncHighlightAnnotations()
        buildReferenceIndex(for: resolvedURL)
        resetLexicalIndex(for: resolvedURL)
        scheduleTextPreparation(for: resolvedURL)
        backfillThreadTitles()
        generateDashboardPreviewIfNeeded(documentURL: resolvedURL)
        persistWorkspace()

        if let highlightID, let highlight = highlightStore.highlights.first(where: { $0.id == highlightID }) {
            selectHighlight(highlight)
        }
    }

    /// Asks the reader where a document went. Returns nil if they cancel or
    /// pick something that isn't a readable PDF.
    private func promptToLocate(missing url: URL) -> URL? {
        let alert = NSAlert()
        alert.messageText = "Can’t find “\(url.lastPathComponent)”"
        alert.informativeText = "It isn’t at \(url.deletingLastPathComponent().path) any more. Locate it to keep this document’s highlights and conversations."
        alert.addButton(withTitle: "Locate…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Locate “\(url.lastPathComponent)”"
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.lastPathComponent
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    func closeDocument() {
        if workspace != nil {
            persistWorkspace()
        }
        cancelBackgroundPreparation()

        undoManager.removeAllActions()
        OpenDocumentRegistry.shared.release(by: self)

        stopSecurityScopedAccess()
        pdfDocument = nil
        selectionThread.pdfDocument = nil
        workspace = nil
        bookmarkData = nil

        pageThumbnailCache.removeAll()
        highlightStore.highlights.removeAll()
        referenceIndex.clear()
        discardJumpPageCache()
        // stopSecurityScopedAccess() cancelled any in-flight index build, and a
        // cancelled build never runs its completion — so the flags have to be
        // cleared here or indexing state (and the menu items gated on it)
        // stays stuck from the closed document.
        isIndexingReferences = false
        referenceIndexProgress = 0
        referenceIndexError = nil
        referenceIndexWarning = nil
        referenceIndexProvenance = nil
        stopThreadMessage()
        cancelThreadTitleWork()
        resetLexicalIndex(for: nil)
        find.attach(to: nil)
        jump.dismiss()
        selectionThread.activeThread = nil
        clearPinnedPassage()
        contextEngine.reset()
        viewportCoordinator = ViewportCoordinator()
        
        selectionModeActive = false
        showOCRResult = false
        ocrResult = nil
        ocrPreviewImage = nil
        errorMessage = nil
        isProcessingOCR = false
    }

    func handleSelection(_ capture: SelectionCapture) {
        highlightStore.pendingRegionCapture = capture
        selectionModeActive = false
    }

    func handleTextSelection(_ context: TextSelectionContext?) {
        if let context, !context.selectedText.isEmpty {
            let passage = PinnedPassage(
                pageIndex: context.pageIndex,
                excerpt: context.selectedText,
                fingerprint: context.fingerprint,
                bounds: context.bounds
            )
            // The same selection that was just dismissed must not pin itself
            // again when PDFKit repeats the selection notification.
            guard notePinnedPassage(passage) else { return }
            selectionThread.updateSelection(
                context,
                documentTitle: documentTitle,
                existingHighlights: highlightStore.highlights
            )
            // Equation text arrives through the same PDF selection. An empty
            // selection is not askable and does not reach here.
            noteLexicalAskIntent()
            if let match = highlightStore.findMatchingHighlight(for: context) {
                selectHighlight(match)
            } else {
                highlightStore.selectedHighlightID = nil
                contextEngine.showComposeDraft(context)
            }
        } else if case .list = contextEngine.route {
            selectionThread.updateSelection(
                nil,
                documentTitle: documentTitle,
                existingHighlights: highlightStore.highlights
            )
            clearPinnedPassage()
            cancelLexicalAskIntent()
        }
    }

    /// Pins a passage the reader selected. Returns false when that exact
    /// selection was dismissed and this call is only PDFKit echoing it.
    @discardableResult
    func notePinnedPassage(_ passage: PinnedPassage, explicit: Bool = false) -> Bool {
        var chip = pinnedPassageChip
        let accepted = chip.noteSelection(passage, explicit: explicit)
        pinnedPassageChip = chip
        return accepted
    }

    func dismissPinnedPassage() {
        var chip = pinnedPassageChip
        chip.dismiss()
        pinnedPassageChip = chip
        selectionThread.omitSelectedPassageFromPrompt(documentTitle: documentTitle)
    }

    func clearPinnedPassage() {
        pinnedPassageChip = PinnedPassageChip()
    }

    /// Jump to the pinned passage and wash it, the same way a page tag does.
    /// Does not replace the chip.
    func openPinnedPassage() {
        guard let passage = pinnedPassageChip.passage else { return }
        let region = passage.bounds ?? NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        goToAnswerSource(AnswerSourceAnchor(
            label: "Selected passage",
            pageIndex: passage.pageIndex,
            region: region
        ))
    }

    func handleDetectedBlock(_ block: DocumentBlock?) {
        guard let block else { return }

        if contextEngine.passiveBlock?.reference.key == block.reference.key {
            return
        }

        contextEngine.showReferencePreview(block: block)
    }

    func navigateToReference(_ block: DocumentBlock) {
        viewportCoordinator.navigateToPage(block.pageIndex)
    }

    func showHighlightList() {
        contextEngine.showList()
        highlightStore.selectedHighlightID = nil
        cancelLexicalAskIntent()
        syncHighlightAnnotations()
    }

    /// Deletes a highlight — and, with it, the whole conversation hanging off
    /// it. A thread that has been asked something is minutes of work, so it is
    /// confirmed before it goes; either way the delete is undoable.
    func deleteHighlight(_ highlight: Highlight, confirm: Bool = true) {
        if confirm, !highlight.messages.isEmpty, !confirmDelete(highlight) { return }

        highlightStore.remove(highlight)
        if case .detail(highlight.id) = contextEngine.route {
            contextEngine.showList()
        }
        if highlightStore.selectedHighlightID == highlight.id {
            highlightStore.selectedHighlightID = nil
        }
        // The thread panel is still showing what was just deleted; drop it so
        // an Ask cannot resurrect the highlight through upsertFromThread.
        if selectionThread.activeThread?.anchorID == highlight.id {
            selectionThread.activeThread = nil
            clearPinnedPassage()
        }
        syncHighlightAnnotations()
        persistWorkspace()

        registerUndo("Delete Highlight") { $0.restoreHighlight(highlight) }
    }

    /// Puts a deleted highlight back exactly as it was, conversation included,
    /// and re-arms redo.
    private func restoreHighlight(_ highlight: Highlight) {
        guard !highlightStore.highlights.contains(where: { $0.id == highlight.id }) else { return }
        highlightStore.add(highlight)
        syncHighlightAnnotations()
        persistWorkspace()

        registerUndo("Delete Highlight") { $0.deleteHighlight(highlight, confirm: false) }
    }

    private func confirmDelete(_ highlight: Highlight) -> Bool {
        let count = highlight.messages.count
        let messages = count == 1 ? "1 message" : "\(count) messages"
        let alert = NSAlert()
        alert.messageText = "Delete “\(highlight.displayName)”?"
        alert.informativeText = "Its conversation (\(messages)) is deleted with it. You can undo this with ⌘Z."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Notes and colour

    /// The reader's own note on a highlight, kept apart from the conversation.
    func setNote(_ note: String?, for id: UUID) {
        guard var highlight = highlightStore.highlights.first(where: { $0.id == id }) else { return }
        let cleaned = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newValue = (cleaned?.isEmpty ?? true) ? nil : cleaned
        guard newValue != highlight.note else { return }

        let previous = highlight.note
        highlight.note = newValue
        highlight.updatedAt = Date()
        highlightStore.update(highlight)
        persistWorkspace()

        registerUndo(previous == nil ? "Add Note" : "Edit Note") { $0.setNote(previous, for: id) }
    }

    func setColor(_ color: HighlightColor, for id: UUID) {
        guard var highlight = highlightStore.highlights.first(where: { $0.id == id }),
              highlight.color != color else { return }

        let previous = highlight.color
        highlight.color = color
        highlightStore.update(highlight)
        syncHighlightAnnotations()
        persistWorkspace()

        registerUndo("Change Highlight Colour") { $0.setColor(previous, for: id) }
    }

    // MARK: - Undo

    /// Registers one undoable step. The handler runs on whichever thread calls
    /// `undo()`, which for a menu command is always the main one.
    private func registerUndo(
        _ actionName: String,
        _ undo: @escaping @MainActor @Sendable (WorkspaceViewModel) -> Void
    ) {
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { undo(target) }
        }
        undoManager.setActionName(actionName)
    }

    func saveTextSelectionAsHighlight() {
        guard var thread = selectionThread.activeThread else { return }
        thread.isPersisted = true
        selectionThread.activeThread = thread
        
        let highlight = highlightStore.upsertFromThread(thread)
        selectHighlight(highlight)
        persistWorkspace()
        nameThreadIfNeeded(highlight)
    }

    func saveRegionAsHighlight() async {
        guard let capture = highlightStore.pendingRegionCapture else { return }

        var selectedText = ""
        if let document = pdfDocument,
           let page = document.page(at: capture.pageIndex) {
            selectedText = PDFTextExtractor.extractText(from: page, bounds: capture.bounds)
            if selectedText.isEmpty,
               let image = PDFRegionRenderer.render(page: page, bounds: capture.bounds),
               let ocrText = try? await OCRService.shared.recognizeText(in: image).rawText {
                selectedText = ocrText
            }
        }

        // A region with no text behind it has nothing to name itself by, so it
        // keeps its placeholder rather than asking a model to invent a subject.
        let hasText = !selectedText.isEmpty
        if !hasText {
            selectedText = "Region on page \(capture.pageIndex + 1)"
        }

        let highlight = Highlight(
            pageIndex: capture.pageIndex,
            bounds: capture.bounds,
            selectedText: selectedText,
            surroundingText: selectedText,
            messages: selectionThread.currentMessagesForSave()
        )
        highlightStore.add(highlight)
        highlightStore.pendingRegionCapture = nil
        selectHighlight(highlight)
        persistWorkspace()
        if hasText {
            nameThreadIfNeeded(highlight)
        }
    }

    func selectHighlight(_ highlight: Highlight) {
        contextPanelVisible = true
        highlightStore.selectedHighlightID = highlight.id
        notePinnedPassage(
            PinnedPassage(
                pageIndex: highlight.pageIndex,
                excerpt: highlight.selectedText,
                fingerprint: PDFTextExtractor.fingerprint(
                    pageIndex: highlight.pageIndex,
                    selectedText: highlight.selectedText
                ),
                bounds: highlight.bounds
            ),
            explicit: true
        )
        contextEngine.showDetail(highlight.id)
        noteLexicalAskIntent()
        // The live thread already holds the streaming text. Rebuilding it
        // from the saved highlight would wipe the partial and the session
        // that is still producing it, so the answer only appeared at the end.
        if selectionThread.isResponding, selectionThread.activeThread?.anchorID == highlight.id {
            navigateToHighlight(highlight)
            syncHighlightAnnotations()
            return
        }
        selectionThread.restoreThread(from: highlight, documentTitle: documentTitle)
        navigateToHighlight(highlight)
        syncHighlightAnnotations()
    }

    func selectHighlight(id: UUID) {
        guard let highlight = highlightStore.highlights.first(where: { $0.id == id }) else { return }
        selectHighlight(highlight)
    }

    func navigateToHighlight(_ highlight: Highlight) {
        viewportCoordinator.navigateToHighlight(highlight)
    }

    func runOCR(on capture: SelectionCapture) async {
        guard let document = pdfDocument,
              let page = document.page(at: capture.pageIndex),
              let image = PDFRegionRenderer.render(page: page, bounds: capture.bounds) else {
            errorMessage = "Could not render selection for OCR."
            return
        }

        isProcessingOCR = true
        defer { isProcessingOCR = false }

        do {
            let result = try await OCRService.shared.recognizeText(in: image)
            ocrResult = result
            ocrPreviewImage = image
            showOCRResult = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func copyLatexToClipboard() {
        guard let latex = ocrResult?.latexSnippet else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(latex, forType: .string)
    }

    /// Starts an Ask and retains the task so `stopThreadMessage()` can stop it.
    /// The user's message stays in the thread if the answer is stopped, so
    /// nothing they typed is lost.
    func sendThreadMessage(_ question: String) {
        // Captured now, so dismissing the chip while the answer streams
        // does not strip the passage off the question that was just sent.
        // Nil means the chip is gone, and the next prompt omits the passage.
        let passage = pinnedPassageChip.messagePassage
        askTask?.cancel()
        askTask = Task { [weak self] in
            guard let self else { return }
            defer { self.askTask = nil }
            do {
                let askedIn = self.workspace?.id
                try await self.selectionThread.sendMessage(
                    question,
                    documentTitle: self.documentTitle,
                    passage: passage
                ) { [weak self] moment in
                    guard let self, self.workspace?.id == askedIn else { return }
                    switch moment {
                    case .questionSent(let thread):
                        self.storeAskedHighlight(thread)
                    case .answerFinished(let thread):
                        self.storeFinishedHighlight(thread)
                    }
                }
            } catch {
                // A stopped or failed ask keeps the highlight that was saved
                // when the question was sent. Closing the document drops it
                // instead of filing the failure on the next PDF.
                guard self.workspace != nil else { return }
                let cancelled = Task.isCancelled || error is CancellationError || (error as? AssistantFailure) == .cancelled
                let message = cancelled
                    ? AssistantFailure.cancelled.statusLine
                    : ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                self.selectionThread.noteFailure(message)
                if let thread = self.selectionThread.activeThread {
                    self.storeFailedHighlight(thread)
                }
                if cancelled { return }
                if let failure = error as? AssistantFailure, let provider = failure.connectorID {
                    let modelID = AssistantPreferences.modelChoice(for: provider).modelID
                    ProviderReadinessStore.shared.record(failure, connectorID: provider, modelID: modelID)
                }
            }
        }
    }

    /// Stops the in-flight Ask (terminating the CLI child process or cloud
    /// stream). The question stays in the thread, so the highlight remains
    /// and Retry can ask it again. Safe to call when nothing is running.
    @discardableResult
    func stopThreadMessage() -> String? {
        guard askTask != nil else { return nil }
        askTask?.cancel()
        return nil
    }

    /// Asks the same question again in the thread that failed or was stopped.
    func retryHighlight(_ highlight: Highlight) {
        guard !selectionThread.isResponding else { return }
        selectHighlight(highlight)
        guard let question = highlight.messages.last(where: { $0.role == .user })?.content,
              !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if selectionThread.activeThread?.messages.last?.role == .user {
            _ = selectionThread.discardUnansweredQuestion()
        }
        if var thread = selectionThread.activeThread {
            thread.failureNotice = nil
            selectionThread.activeThread = thread
        }
        sendThreadMessage(question)
    }

    /// The highlight whose answer is streaming, if it has already been saved.
    var answeringHighlightID: UUID? {
        guard selectionThread.isResponding else { return nil }
        return selectionThread.activeThread?.anchorID
    }

    private func storeAskedHighlight(_ thread: SelectionThread) {
        let highlight = highlightStore.upsertFromThread(thread)
        highlightStore.selectedHighlightID = highlight.id
        syncHighlightAnnotations()
        persistWorkspace()
        ensureHighlightPulse()
    }

    private func storeFinishedHighlight(_ thread: SelectionThread) {
        let highlight = highlightStore.upsertFromThread(thread)
        highlightStore.selectedHighlightID = highlight.id
        contextEngine.showDetail(highlight.id)
        syncHighlightAnnotations()
        persistWorkspace()
        nameThreadIfNeeded(highlight)
    }

    private func storeFailedHighlight(_ thread: SelectionThread) {
        _ = highlightStore.upsertFromThread(thread)
        syncHighlightAnnotations()
        persistWorkspace()
    }

    private func ensureHighlightPulse() {
        guard pulseTask == nil else { return }
        pulseTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.answeringHighlightID != nil else { break }
                self.paintHighlightPulse()
                try? await Task.sleep(for: .milliseconds(90))
            }
            self?.pulseTask = nil
            self?.syncHighlightAnnotations()
        }
    }

    private func paintHighlightPulse() {
        guard let document = pdfDocument,
              let id = answeringHighlightID,
              let highlight = highlightStore.highlights.first(where: { $0.id == id }) else { return }
        HighlightAnnotationService.applyPulse(
            document: document,
            highlightID: id,
            color: highlight.color.pageColor,
            opacity: HighlightAnnotationService.pulseOpacity(at: Date().timeIntervalSinceReferenceDate)
        )
    }

    // MARK: - Thread names

    /// Asks the model for a name once a thread has its first answer, or as soon
    /// as a highlight is saved with nothing asked about it. Silent and
    /// best-effort: a thread that can't be named keeps showing the question it
    /// started with, which is what the list did before.
    private func nameThreadIfNeeded(_ highlight: Highlight) {
        guard highlight.title == nil,
              Self.isReadyToName(highlight),
              titleTasks[highlight.id] == nil,
              ThreadTitleGenerator.isAvailable else { return }
        startNaming(highlight)
    }

    /// A thread is worth naming once it has an answer, or when it has no
    /// conversation at all — a highlight the reader only saved. A thread whose
    /// question is still in flight is left alone: the answer names it in a
    /// moment, and naming it twice would rewrite the row under the reader.
    private static func isReadyToName(_ highlight: Highlight) -> Bool {
        highlight.messages.isEmpty || highlight.messages.contains { $0.role == .assistant }
    }

    /// Re-names a thread from scratch — the menu escape hatch for a title that
    /// came out wrong, and the only way to rename one whose first attempt
    /// happened while no model was available.
    func regenerateThreadTitle(for highlight: Highlight) {
        guard titleTasks[highlight.id] == nil else { return }
        guard ThreadTitleGenerator.isAvailable else {
            errorMessage = "Naming a thread needs Apple Intelligence or an API key."
            return
        }
        startNaming(highlight)
    }

    private func startNaming(_ highlight: Highlight) {
        let id = highlight.id
        titleTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.titleTasks[id] = nil }

            // Read the thread fresh: an answer may have landed since.
            guard let current = self.highlightStore.highlights.first(where: { $0.id == id }) else { return }
            let title = await ThreadTitleGenerator.generate(
                selectedText: current.selectedText,
                surroundingText: current.surroundingText,
                messages: current.messages
            )
            guard !Task.isCancelled, let title else { return }
            self.applyThreadTitle(title, to: id)
        }
    }

    private func applyThreadTitle(_ title: String, to id: UUID) {
        guard var highlight = highlightStore.highlights.first(where: { $0.id == id }) else { return }
        highlight.title = title
        // Deliberately not touching `updatedAt`: naming is bookkeeping, and
        // letting it bump the timestamp would reshuffle the list under the
        // reader seconds after they asked something.
        highlightStore.update(highlight)
        persistWorkspace()
    }

    /// Names threads carried over from previous sessions, one at a time so a
    /// document with a long history doesn't fire dozens of model calls at once.
    /// Capped: the oldest unnamed threads keep their fallback names rather than
    /// turning an open into a long background job.
    private func backfillThreadTitles() {
        titleBackfillTask?.cancel()
        guard ThreadTitleGenerator.isAvailable else { return }

        let pending = highlightStore.highlights
            .filter { $0.title == nil && Self.isReadyToName($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(30)
            .map(\.id)
        guard !pending.isEmpty else { return }

        titleBackfillTask = Task { [weak self] in
            for id in pending {
                guard let self, !Task.isCancelled else { return }
                guard let highlight = self.highlightStore.highlights.first(where: { $0.id == id }),
                      highlight.title == nil,
                      self.titleTasks[id] == nil else { continue }
                let title = await ThreadTitleGenerator.generate(
                    selectedText: highlight.selectedText,
                    surroundingText: highlight.surroundingText,
                    messages: highlight.messages
                )
                guard !Task.isCancelled else { return }
                if let title {
                    self.applyThreadTitle(title, to: id)
                }
            }
        }
    }

    private func cancelThreadTitleWork() {
        titleBackfillTask?.cancel()
        titleBackfillTask = nil
        for task in titleTasks.values {
            task.cancel()
        }
        titleTasks.removeAll()
    }

    func syncHighlightAnnotations() {
        guard let document = pdfDocument else { return }
        HighlightAnnotationService.sync(
            document: document,
            highlights: highlightStore.highlights,
            activeID: highlightStore.selectedHighlightID
        )
    }

    func zoomIn() { adjustZoom(by: 1.25) }
    func zoomOut() { adjustZoom(by: 0.8) }

    func goBack() { sendPDFViewCommand(.goBack) }
    func goForward() { sendPDFViewCommand(.goForward) }
    func printDocument() { sendPDFViewCommand(.print) }

    /// Discards the current document's cached reference index and re-runs
    /// extraction — e.g. after an indexing-quality upgrade, or when a cache
    /// predates reference names.
    ///
    /// Explicit choices use the selected connector and model. With no choice,
    /// the normal on-device-first policy applies.
    func rebuildReferenceIndex(connectorID: AssistantConnectorID? = nil, modelID: String? = nil) {
        guard let url = workspace?.documentURL else { return }

        var forcedModel: (any LanguageModel)?
        var modelDescription: String?
        if let connectorID {
            let connector = connectorID.connector
            guard connector.isReady else {
                referenceIndexError = "Set up \(connector.name) in Settings before indexing."
                return
            }
            let choice = modelID.map(ModelChoice.model) ?? connector.defaultChoice
            let chosenModelID: String?
            if case .model(let id) = choice { chosenModelID = id } else { chosenModelID = nil }
            modelDescription = connector.label(for: choice)
            switch connector.access {
            case .onDevice:
                forcedModel = SystemLanguageModel.default
            case .apiKey(let provider):
                guard let key = KeychainService.loadKey(for: provider) else {
                    referenceIndexError = "Add your \(provider.vendor) API key in Settings."
                    return
                }
                forcedModel = CloudLanguageModel(provider: provider, apiKey: key, modelName: chosenModelID)
                modelDescription = "\(connector.vendor) \(connector.label(for: choice))"
            case .cliSignIn:
                forcedModel = CLIIndexLanguageModel(connectorID: connectorID, modelID: chosenModelID)
                modelDescription = "\(connector.name) · \(connector.label(for: choice))"
            }
        }

        referenceIndexTask?.cancel()
        let rebuildID = UUID()
        referenceRebuildID = rebuildID
        Task {
            await Task.detached(priority: .utility) {
                ReferenceIndexCacheStore.removeCache(for: url)
            }.value
            guard referenceRebuildID == rebuildID, workspace?.documentURL == url else { return }
            buildReferenceIndex(for: url, forcedModel: forcedModel, modelDescription: modelDescription)
        }
    }

    /// Deletes every document's cached reference index (after confirmation);
    /// each re-indexes on its next open. The open document rebuilds now.
    func resetAllReferenceIndexes() {
        let alert = NSAlert()
        alert.messageText = "Reset All Reference Indexes?"
        alert.informativeText = "Cached theorem/definition indexes for all documents will be deleted and rebuilt the next time each document is opened. Re-indexing runs in the background and uses the on-device model (or a saved API key)."
        alert.addButton(withTitle: "Reset All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        referenceIndexTask?.cancel()
        let currentURL = workspace?.documentURL
        Task {
            await Task.detached(priority: .utility) {
                ReferenceIndexCacheStore.removeAllCaches()
            }.value
            if let currentURL {
                buildReferenceIndex(for: currentURL)
            }
        }
    }

    private func sendPDFViewCommand(_ command: PDFViewCommand) {
        guard pdfDocument != nil else { return }
        pdfViewCommand = command
        pdfViewCommandRevision = UUID()
    }

    func zoomToActualSize() {
        var state = viewportCoordinator.viewport
        state.scaleFactor = 1.0
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    func toggleContextPanel() {
        contextPanelVisible.toggle()
        zoomToFitWidth()
    }

    func zoomToFitWidth() {
        var state = viewportCoordinator.viewport
        state.scaleFactor = -1
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    func goToNextPage() {
        guard let document = pdfDocument else { return }
        var state = viewportCoordinator.viewport
        state.pageIndex = min(state.pageIndex + 1, document.pageCount - 1)
        state.visibleRectNormalized = nil
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    func goToPreviousPage() {
        var state = viewportCoordinator.viewport
        state.pageIndex = max(state.pageIndex - 1, 0)
        state.visibleRectNormalized = nil
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    func presentFindBar() {
        guard pdfDocument != nil else { return }
        jump.dismiss()
        find.present()
    }

    func presentJumpPalette() {
        guard pdfDocument != nil else { return }
        find.dismiss()
        jump.isIndexing = isIndexingReferences
        jump.present()
    }

    private var jumpPagesDocument: PDFDocument?
    private var jumpPages: [String] = []
    private var jumpPagesReady = false

    /// Identity of the document plus the reference index. Compared on each
    /// keystroke before `source` runs, so a stable id does not copy indexed
    /// statements or page text. The palette keeps its built rows while this
    /// value stays the same.
    private func jumpCatalogueID() -> Int {
        var hasher = Hasher()
        hasher.combine(referenceIndex.generation)
        if let document = pdfDocument {
            hasher.combine(ObjectIdentifier(document))
            hasher.combine(document.pageCount)
        }
        return hasher.finalize()
    }

    /// `PDFPage.string` is main-thread work and walks the content stream.
    /// Cmd-K used to do that on every keystroke. The strings stay until the
    /// document changes.
    private func jumpPageTexts() -> [String] {
        guard let document = pdfDocument else {
            discardJumpPageCache()
            return []
        }
        if jumpPagesReady, jumpPagesDocument === document {
            return jumpPages
        }
        let pages = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }
        jumpPagesDocument = document
        jumpPages = pages
        jumpPagesReady = true
        return pages
    }

    private func discardJumpPageCache() {
        jumpPages = []
        jumpPagesDocument = nil
        jumpPagesReady = false
    }

    func presentGoToPagePanel() {
        guard let document = pdfDocument else { return }
        let alert = NSAlert()
        alert.messageText = "Go to Page"
        alert.informativeText = "Enter a page number (1–\(document.pageCount))"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.stringValue = "\(viewportCoordinator.viewport.pageIndex + 1)"
        alert.accessoryView = input
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let page = Int(input.stringValue.trimmingCharacters(in: .whitespaces)) {
            goToPage(page)
        }
    }

    func goToPage(_ page: Int) {
        guard let document = pdfDocument,
              page >= 1, page <= document.pageCount else { return }
        var state = viewportCoordinator.viewport
        state.pageIndex = page - 1
        state.visibleRectNormalized = nil
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    /// Follow a citation edge to the printed location, retaining enough
    /// surrounding page to read the sentence rather than zooming to a glyph.
    func goToReferenceMention(_ mention: ReferenceMention) {
        guard let document = pdfDocument,
              mention.pageIndex >= 0,
              mention.pageIndex < document.pageCount else { return }
        var state = viewportCoordinator.viewport
        state.pageIndex = mention.pageIndex
        state.visibleRectNormalized = ReferenceEvidenceRegionResolver.contextRegion(for: mention.region)
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    /// Open a source location retained with an answer. A measured passage gets
    /// a wash that stays until the reader scrolls it away. A page whose passage
    /// could not be located is opened with nothing painted.
    /// Landing here does not pin or replace the composer chip. That chip is
    /// only the passage the reader selected to ask about.
    func goToAnswerSource(_ source: AnswerSourceAnchor) {
        guard let document = pdfDocument else { return }
        switch AnswerSourceNavigation.resolve(source, pageCount: document.pageCount) {
        case .highlighted(let pageIndex, let region):
            citationHighlight = CitationPassageHighlight(pageIndex: pageIndex, region: region)
            citationHighlightArmed = false
            var state = viewportCoordinator.viewport
            state.pageIndex = pageIndex
            state.visibleRectNormalized = ReferenceEvidenceRegionResolver.contextRegion(for: region)
            viewportCoordinator.applyProgrammaticViewport(state)
        case .pageOnly(let pageIndex):
            citationHighlight = nil
            citationHighlightArmed = false
            var state = viewportCoordinator.viewport
            state.pageIndex = pageIndex
            state.visibleRectNormalized = nil
            viewportCoordinator.applyProgrammaticViewport(state)
        case nil:
            return
        }
    }

    /// Questions the open document can actually support under this answer.
    /// Reads the indexing flags so a view that calls it refreshes when the
    /// index arrives, and shows nothing until a statement is grounded.
    func suggestedFollowUps(for message: ThreadMessage) -> [SuggestedFollowUp] {
        _ = isIndexingReferences
        _ = referenceIndexProvenance
        guard message.role == .assistant else { return [] }
        let messages = selectionThread.activeThread?.messages ?? []
        let asked = messages.filter { $0.role == .user }.map(\.content)
        let question: String
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            question = messages[..<index].last { $0.role == .user }?.content ?? ""
        } else {
            question = asked.last ?? ""
        }
        return ReaderFollowUps.suggest(
            answer: message.content,
            question: question,
            selection: selectionThread.activeThread?.selectedText ?? "",
            anchors: message.answerEvidence?.sourceAnchors ?? [],
            statements: followUpStatements(),
            alreadyAsked: asked
        )
    }

    private func followUpStatements() -> [ReaderFollowUpStatement] {
        let key = "\(referenceIndex.generation)|\(pdfDocument?.documentURL?.path ?? "")|\(pdfDocument?.pageCount ?? -1)"
        if key == followUpCacheKey { return followUpCache }
        let built = makeFollowUpStatements()
        followUpCacheKey = key
        followUpCache = built
        return built
    }

    private func makeFollowUpStatements() -> [ReaderFollowUpStatement] {
        let blocks = referenceIndex.allBlocks
        guard let document = pdfDocument else {
            return ReaderFollowUpCatalog.statements(from: blocks, pages: [])
        }
        var needed = Set<Int>()
        for block in blocks {
            needed.insert(block.pageIndex)
            if block.pageIndex >= 0 { needed.insert(block.pageIndex + 1) }
        }
        var pages: [ReaderFollowUpCatalog.PageText] = []
        for index in needed.sorted() where index >= 0 && index < document.pageCount {
            guard let text = document.page(at: index)?.string, !text.isEmpty else { continue }
            pages.append(ReaderFollowUpCatalog.PageText(pageIndex: index, text: text))
        }
        var statements = ReaderFollowUpCatalog.statements(from: blocks, pages: pages)
        for index in statements.indices {
            guard let page = document.page(at: statements[index].pageIndex) else { continue }
            if let region = ReferenceEvidenceRegionResolver.exactRegion(
                matchedText: statements[index].headingText,
                startOffset: statements[index].headingStart,
                endOffset: statements[index].headingEnd,
                on: page
            ) {
                statements[index].region = region
            }
            if let proofPageIndex = statements[index].proofPageIndex,
               let heading = statements[index].proofHeadingText,
               let start = statements[index].proofHeadingStart,
               let end = statements[index].proofHeadingEnd,
               let proofPage = document.page(at: proofPageIndex),
               let region = ReferenceEvidenceRegionResolver.exactRegion(
                   matchedText: heading,
                   startOffset: start,
                   endOffset: end,
                   on: proofPage
               ) {
                statements[index].proofRegion = region
            }
        }
        return statements
    }

    /// A cited result in the answer. The exact statement is washed when the
    /// index can still find it on the page; otherwise the page opens plain.
    func openCitedReference(_ reference: DetectedReference) {
        guard let entry = referenceIndex.lookup(reference) else { return }
        let block = entry.documentBlock
        contextEngine.showReferencePreview(block: block)
        let region: NormalizedRect?
        if let evidence = entry.evidence, let page = pdfDocument?.page(at: entry.pageIndex) {
            region = ReferenceEvidenceRegionResolver.exactRegion(for: evidence, on: page)
        } else {
            region = nil
        }
        goToAnswerSource(AnswerSourceAnchor(
            label: block.title,
            pageIndex: entry.pageIndex,
            region: region ?? NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        ))
    }

    /// User-driven viewport movement. The wash stays while the passage is
    /// still on screen, including the jump that revealed it.
    func readerScrolled(to state: ViewportState) {
        var session = CitationHighlightSession(highlight: citationHighlight, armed: citationHighlightArmed)
        session.userMoved(to: state)
        citationHighlight = session.highlight
        citationHighlightArmed = session.armed
    }

    func navigateToDestination(_ destination: PDFDestination) {
        guard let document = pdfDocument,
              let page = destination.page else { return }
        let pageIndex = document.index(for: page)
        var state = viewportCoordinator.viewport
        state.pageIndex = max(0, pageIndex)
        let point = destination.point
        let pageBounds = CoordinateMapper.pageBounds(for: page)
        state.visibleRectNormalized = NormalizedRect.from(
            cgRect: CGRect(origin: point, size: CGSize(width: 1, height: 1)),
            pageBounds: pageBounds
        )
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    func persistWorkspace() {
        guard var ws = workspace else { return }
        ws.primaryViewport = viewportCoordinator.viewport
        highlightStore.exportToWorkspace(&ws)
        workspace = ws
        persistence.scheduleSave(ws, bookmarkData: bookmarkData) { [weak self] error in
            Task { @MainActor in
                self?.errorMessage = "Could not save workspace: \(error.localizedDescription)"
            }
        }
    }

    /// Renders the first page to thumbnails/preview.png once per workspace so
    /// the dashboard can show recents without reopening every PDF. Uses its own
    /// PDFDocument instance so background drawing never races the live PDFView.
    private func generateDashboardPreviewIfNeeded(documentURL: URL) {
        guard let workspaceID = workspace?.id else { return }
        let previewURL = persistence.thumbnailURL(workspaceID: workspaceID, filename: "preview.png")
        guard !FileManager.default.fileExists(atPath: previewURL.path) else { return }

        Task.detached(priority: .background) {
            guard let document = PDFDocument(url: documentURL),
                  let page = document.page(at: 0),
                  let image = PDFRegionRenderer.renderFullPage(page, maxDimension: 600)
            else { return }
            try? FileManager.default.createDirectory(
                at: previewURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? PDFRegionRenderer.saveThumbnail(image, to: previewURL)
        }
    }

    private func applyRestoredViewport(isNewDocument: Bool) {
        if isNewDocument || viewportCoordinator.viewport.scaleFactor < 0.15 {
            var fitState = viewportCoordinator.viewport
            fitState.scaleFactor = -1
            fitState.visibleRectNormalized = nil
            viewportCoordinator.applyProgrammaticViewport(fitState)
        } else {
            viewportCoordinator.applyProgrammaticViewport(viewportCoordinator.viewport)
        }
    }

    private func adjustZoom(by factor: CGFloat) {
        var state = viewportCoordinator.viewport
        let currentScale = state.scaleFactor > 0 ? state.scaleFactor : 1.0
        state.scaleFactor = max(0.1, min(10.0, currentScale * factor))
        viewportCoordinator.applyProgrammaticViewport(state)
    }

    /// An explicit model skips the default availability check because the
    /// caller has already resolved a ready connector.
    private func buildReferenceIndex(
        for url: URL,
        forcedModel: (any LanguageModel)? = nil,
        modelDescription: String? = nil
    ) {
        referenceIndexTask?.cancel()
        referenceIndex.clear()
        referenceIndexError = nil
        referenceIndexWarning = nil
        referenceIndexProvenance = nil
        isIndexingReferences = true
        referenceIndexProgress = 0
        jump.isIndexing = true
        jump.refreshIfVisible()

        // Indexing prefers the free on-device model; a cloud key is only a fallback
        // when Apple Intelligence is unavailable. Independent of which
        // provider answers chat questions.
        if forcedModel == nil {
            let availability = referenceIndexingAvailability
            guard availability.isAvailable else {
                isIndexingReferences = false
                jump.isIndexing = false
                referenceIndexError = referenceIndexUnavailableMessage(for: availability)
                return
            }
        }

        let model = forcedModel ?? referenceIndexModel()

        referenceIndexTask = Task {
            // Give the UI a moment to show the indexing state, preventing
            // SwiftUI from missing the state change if the cache load is instantaneous.
            try? await Task.sleep(for: .milliseconds(150))
            
            do {
                let outcome = try await LLMReferenceIndexBuilder.build(
                    documentURL: url,
                    model: model,
                    modelDescription: modelDescription
                ) { completed, total in
                    Task { @MainActor in
                        self.referenceIndexProgress = total > 0 ? Double(completed) / Double(total) : 1
                    }
                }

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    referenceIndex.replace(with: outcome.snapshot)
                    isIndexingReferences = false
                    jump.isIndexing = false
                    jump.refreshIfVisible()
                    referenceIndexProgress = 1
                    referenceIndexError = nil
                    referenceIndexProvenance = ReferenceIndexProvenance(
                        builtWith: outcome.builtWith,
                        builtAt: outcome.builtAt,
                        entryCount: referenceIndex.count
                    )
                    let failedCount = outcome.failedPageIndices.count
                    referenceIndexWarning = failedCount == 0 ? nil :
                        "\(failedCount) page\(failedCount == 1 ? "" : "s") could not be indexed — they'll be retried next time this document is opened."
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    referenceIndex.clear()
                    isIndexingReferences = false
                    jump.isIndexing = false
                    jump.refreshIfVisible()
                    referenceIndexProgress = 0
                    referenceIndexProvenance = nil
                    referenceIndexError = error.localizedDescription
                }
            }
        }
    }

    /// Points passage retrieval at `url`, or drops it when `url` is nil.
    /// Does not embed. A settled selection or an open composer starts the
    /// build; the first ask waits for it. Closing or switching documents
    /// cancels an in-flight build so it cannot publish onto the next file.
    private func noteLexicalAskIntent() {
        guard let url = lexicalDocumentURL else { return }
        lexicalGate.noteAskIntent(for: url)
    }

    private func cancelLexicalAskIntent() {
        lexicalGate.cancelPendingIntent()
    }

    private func resetLexicalIndex(for url: URL?) {
        lexicalGeneration = UUID()
        lexicalGate.cancelAndReset()
        selectionThread.documentIndex = nil
        lexicalDocumentURL = url
    }

    private func documentIndexForAsk() async -> (any DocumentIndexProtocol)? {
        let generation = lexicalGeneration
        guard let url = lexicalDocumentURL else { return nil }
        if let existing = selectionThread.documentIndex { return existing }
        let index = await lexicalGate.index(for: url)
        guard generation == lexicalGeneration, lexicalDocumentURL == url else { return nil }
        guard !Task.isCancelled else { return nil }
        selectionThread.documentIndex = index
        return index
    }

    private var referenceIndexingAvailability: ReadingAssistantAvailability {
        let local = FoundationModelsReadingAssistantService.localAvailability
        if local.isAvailable {
            return local
        }
        if let provider = AssistantPreferences.activeCloudProvider {
            return .available(provider.connectorID)
        }
        return local
    }

    private func referenceIndexModel() -> any LanguageModel {
        if FoundationModelsReadingAssistantService.localAvailability.isAvailable {
            return SystemLanguageModel.default
        }
        if let model = AssistantPreferences.activeCloudModel() {
            return model
        }
        return SystemLanguageModel.default
    }

    private func referenceIndexUnavailableMessage(for availability: ReadingAssistantAvailability) -> String {
        switch availability {
        case .available:
            "Reference indexing is unavailable."
        case .deviceNotEligible:
            "Reference indexing unavailable — this device does not support Apple Intelligence."
        case .intelligenceNotEnabled:
            "Reference indexing unavailable — enable Apple Intelligence or add an API key."
        case .modelNotReady:
            "Reference indexing unavailable — the on-device model is not ready."
        case .apiKeyMissing(let provider):
            "Reference indexing unavailable — add your \(provider.vendor) API key in Settings."
        case .cliNotInstalled:
            "Reference indexing unavailable — add an API key or enable Apple Intelligence."
        case .unavailable:
            "Reference indexing unavailable — add an API key or enable Apple Intelligence."
        }
    }

    /// Bumps the preparation gate before the actor hears about it, so a document
    /// that closes while a walk is inside PDFKit cannot publish a partial result
    /// onto the next open of the same path.
    private func cancelBackgroundPreparation() {
        textPreparationTask?.cancel()
        textPreparationTask = nil
        var seen = Set<String>()
        let urls = [pdfDocument?.documentURL, workspace?.documentURL, securityScopedURL]
        for case let url? in urls where seen.insert(url.path).inserted {
            let epoch = DocumentPreparationGate.shared.bump(url)
            Task {
                await DocumentTextPreparation.shared.cancel(documentURL: url, epoch: epoch)
                await SidebarThumbnailRenderer.shared.close(documentURL: url, epoch: epoch)
            }
        }
    }

    private func scheduleTextPreparation(for url: URL) {
        textPreparationTask?.cancel()
        textPreparationTask = Task {
            await DocumentTextPreparation.shared.prewarm(documentURL: url)
        }
    }

    private func stopSecurityScopedAccess() {
        referenceIndexTask?.cancel()
        referenceIndexTask = nil
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
    }
}
