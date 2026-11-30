import Foundation
import Observation
import PDFKit

/// When a thread is written to the highlight store. The question is saved
/// before the model is asked, so a failure still has a highlight to retry.
enum ThreadPersistMoment: Sendable {
    case questionSent(SelectionThread)
    case answerFinished(SelectionThread)
}

@MainActor
@Observable
final class SelectionThreadViewModel {
    var activeThread: SelectionThread?
    var isResponding = false

    /// Built on first use, not at init. Making one reads the user's connector
    /// choice and, for a BYOK provider, their Keychain — and a workspace is
    /// constructed while its window is being put on screen, so doing it eagerly
    /// blocks the first window behind a Keychain call (and, when the binary's
    /// signature has changed, behind an authorization prompt).
    private var loadedAssistant: (any ReadingAssistantProtocol)?

    private var assistant: any ReadingAssistantProtocol {
        if let loadedAssistant { return loadedAssistant }
        let made = ReadingAssistantFactory.makeAssistant()
        loadedAssistant = made
        return made
    }
    /// Hybrid passage index for the open document. Nil until the first ask
    /// builds it or loads the per-document cache. Asks wait on
    /// `documentIndexProvider` so retrieval sees a finished fused ranking.
    var documentIndex: (any DocumentIndexProtocol)?
    var documentIndexProvider: (@MainActor () async -> (any DocumentIndexProtocol)?)?
    /// The workspace's reference index — exact statements of numbered
    /// definitions/theorems, injected into asks as ground truth. Wired once by
    /// WorkspaceViewModel (the same instance is cleared/refilled per document).
    var referenceIndex: DocumentReferenceIndex?
    /// The current document is used only to revalidate exact source locations
    /// before they are saved with a reply.
    var pdfDocument: PDFDocument?

    /// `assistant` is for tests and previews; production leaves it nil so the
    /// real one is made the first time it is actually needed.
    init(assistant: (any ReadingAssistantProtocol)? = nil) {
        self.loadedAssistant = assistant
    }

    var hasSelection: Bool {
        activeThread != nil && !(activeThread?.selectedText.isEmpty ?? true)
    }

    /// Whether the live session's instructions include the selected passage.
    /// The composer chip decides this. A follow-up while the chip is showing
    /// leaves the session alone; dismissing the chip rebuilds it without
    /// the passage on the next question.
    private var promptIncludesSelectedPassage = false

    /// Swaps in the newly selected provider. The active thread's session is
    /// restored onto the new assistant. `includeSelectedPassage` follows the
    /// composer chip, so a dismissed chip does not put the passage back.
    func reloadAssistant(documentTitle: String? = nil, includeSelectedPassage: Bool = true) {
        loadedAssistant = ReadingAssistantFactory.makeAssistant()
        guard let thread = activeThread, let documentTitle else { return }
        let readingContext = promptContext(
            for: thread,
            documentTitle: documentTitle,
            includePassage: includeSelectedPassage
        )
        assistant.restoreSession(context: readingContext, messages: thread.messages)
        promptIncludesSelectedPassage = includeSelectedPassage
    }

    func updateSelection(
        _ context: TextSelectionContext?,
        documentTitle: String,
        existingHighlights: [Highlight]
    ) {
        guard let context, !context.selectedText.isEmpty else {
            activeThread = nil
            promptIncludesSelectedPassage = false
            return
        }

        if let current = activeThread,
           current.pageIndex == context.pageIndex && current.selectedText == context.selectedText {
            activeThread?.selectedText = context.selectedText
            activeThread?.surroundingText = context.surroundingText
            activeThread?.bounds = context.bounds
            activeThread?.lines = context.lines
            return
        }

        if let existing = existingHighlights.first(where: {
            $0.pageIndex == context.pageIndex && $0.selectedText == context.selectedText
        }) {
            restoreThread(from: existing, documentTitle: documentTitle)
            activeThread?.bounds = context.bounds ?? existing.bounds
            activeThread?.lines = context.lines ?? existing.lines
            activeThread?.surroundingText = context.surroundingText
            return
        }

        let anchorID = UUID()
        activeThread = SelectionThread(
            anchorID: anchorID,
            pageIndex: context.pageIndex,
            selectedText: context.selectedText,
            surroundingText: context.surroundingText,
            bounds: context.bounds,
            lines: context.lines,
            messages: [],
            isPersisted: false
        )

        let readingContext = ReadingContextBuilder.from(
            anchor: activeThread!.anchor,
            documentTitle: documentTitle,
            index: documentIndex
        )
        assistant.resetSession(context: readingContext)
        promptIncludesSelectedPassage = true
    }

    func restoreThread(from highlight: Highlight, documentTitle: String) {
        activeThread = SelectionThread(
            anchorID: highlight.id,
            pageIndex: highlight.pageIndex,
            selectedText: highlight.selectedText,
            surroundingText: highlight.surroundingText,
            bounds: highlight.bounds,
            lines: highlight.lines,
            messages: highlight.messages,
            isPersisted: true
        )

        let readingContext = ReadingContextBuilder.from(
            anchor: highlight.anchor,
            documentTitle: documentTitle,
            index: documentIndex
        )
        assistant.restoreSession(context: readingContext, messages: highlight.messages)
        activeThread?.failureNotice = highlight.askFailure
        promptIncludesSelectedPassage = true
    }

    /// × on the composer chip. Drops the selected passage from the live
    /// session immediately. An ask that is already streaming keeps the
    /// passage it was sent with; the next question observes the chip.
    func omitSelectedPassageFromPrompt(documentTitle: String) {
        guard promptIncludesSelectedPassage, !isResponding, let thread = activeThread else { return }
        let context = promptContext(for: thread, documentTitle: documentTitle, includePassage: false)
        if thread.messages.isEmpty {
            assistant.resetSession(context: context)
        } else {
            assistant.restoreSession(context: context, messages: thread.messages)
        }
        promptIncludesSelectedPassage = false
    }

    func sendMessage(
        _ question: String,
        documentTitle: String,
        passage: MessagePassage? = nil,
        onPersist: (ThreadPersistMoment) -> Void
    ) async throws {
        guard var thread = activeThread else { return }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // The chip captured by the caller is the source of truth. Rebuilding
        // only when that changes leaves a follow-up on the same session, and
        // it uses the messages from before this question so the ask does not
        // send the new question twice.
        let includePassage = passage != nil
        if includePassage != promptIncludesSelectedPassage {
            let context = promptContext(
                for: thread,
                documentTitle: documentTitle,
                includePassage: includePassage
            )
            if thread.messages.isEmpty {
                assistant.resetSession(context: context)
            } else {
                assistant.restoreSession(context: context, messages: thread.messages)
            }
            promptIncludesSelectedPassage = includePassage
        }

        thread.messages.append(ThreadMessage(role: .user, content: trimmed, passage: passage))
        thread.streamingAssistantText = ""
        thread.failureNotice = nil
        thread.isPersisted = true
        activeThread = thread
        isResponding = true
        // The highlight has to exist before the model speaks. Waiting for the
        // answer left the page and the thread list empty for the whole request.
        onPersist(.questionSent(thread))

        // Freeze answer provenance before the async call. A model-picker
        // change while tokens are streaming must not relabel this reply as if
        // the newly selected connector had produced it.
        let answeringAssistant = assistant
        let answerProvider = answeringAssistant.provider
        let answerModelID: String? = switch AssistantPreferences.modelChoice(for: answerProvider) {
        case .model(let id): id
        case .connectorDefault: nil
        }

        let coalescer = StreamingTextCoalescer()
        coalescer.onFlush = { [weak self] partial in
            let visible = AnswerVoice.shape(AssistantAnswerBoundary.displayContent(partial))
            self?.activeThread?.streamingAssistantText = visible
        }

        defer {
            coalescer.cancel()
            isResponding = false
            activeThread?.streamingAssistantText = nil
        }

        // Retrieval happens now — at ask time — because the query needs the
        // question; the session context predates it. The index build waits
        // here too, after the question is on screen, and only when this
        // document does not already have one. Structure is built off the
        // main thread; a stop or a document change drops it.
        if documentIndex == nil, let documentIndexProvider {
            _ = await documentIndexProvider()
            guard !Task.isCancelled else { throw CancellationError() }
        }
        var retrieval = await retrieveContext(
            question: trimmed,
            thread: thread,
            provider: answerProvider
        ).clippedForPrompt(provider: answerProvider)
        guard !Task.isCancelled else { return }
        let sourceAnchors = resolvedSourceAnchors(thread: thread, retrieval: retrieval)
        retrieval.citableSources = sourceAnchors

        // onPartial already runs on the main actor (ReadingAssistantProtocol is
        // @MainActor); the coalescer keeps re-renders at ~12/s instead of per token.
        let assistantText = try await answeringAssistant.ask(question: trimmed, retrieval: retrieval) { partial in
            coalescer.submit(partial)
        }
        let parsed = AssistantAnswerBoundary.parse(assistantText)
        let spoken = AnswerVoice.shape(parsed.content)
        let citationAudit = AnswerCitationAudit.evaluate(spoken, sources: sourceAnchors)
        let acceptedBasis: AnswerBasis = parsed.basis == .pdf && citationAudit.status != .idsResolve
            ? .unverified : parsed.basis
        let pages = Array(Set([thread.pageIndex + 1] + retrieval.sourcePageNumbers)).sorted()
        let evidence = AnswerEvidence(
            basis: acceptedBasis,
            sourcePages: pages,
            referencedStatementCount: retrieval.statements.count,
            retrievedPassageCount: retrieval.passages.count,
            providerID: answerProvider.rawValue,
            modelID: answerModelID,
            sourceAnchors: sourceAnchors,
            citationStatus: citationAudit.status,
            citedSourceIDs: citationAudit.citedSourceIDs,
            declaredBasis: parsed.basis
        )
        thread.messages.append(ThreadMessage(
            role: .assistant,
            content: spoken,
            answerEvidence: evidence
        ))
        thread.isPersisted = true
        thread.failureNotice = nil
        activeThread = thread
        isResponding = false
        ProviderReadinessStore.shared.markReady(connectorID: answerProvider, modelID: answerModelID)
        onPersist(.answerFinished(thread))
    }

    func noteFailure(_ message: String) {
        guard var thread = activeThread else { return }
        thread.failureNotice = message
        thread.streamingAssistantText = nil
        activeThread = thread
    }

    func currentMessagesForSave() -> [ThreadMessage] {
        activeThread?.messages ?? []
    }

    /// Pops the trailing user message when an ask was stopped before it was
    /// answered, and returns its text so the composer can offer it back.
    /// Providers only record a turn once it completes, so leaving the orphan
    /// visible would show history the model will never see.
    func discardUnansweredQuestion() -> String? {
        guard var thread = activeThread,
              let last = thread.messages.last,
              last.role == .user else { return nil }
        thread.messages.removeLast()
        activeThread = thread
        return last.content
    }

    /// `includePassage` follows the composer chip. Dismissing the chip drops
    /// the selected passage and leaves the rest of the nearby paragraphs.
    /// The prompt template and the retrieval query are unchanged.
    private func promptContext(
        for thread: SelectionThread,
        documentTitle: String,
        includePassage: Bool
    ) -> ReadingContext {
        ReadingContext(
            documentTitle: documentTitle,
            selectedText: includePassage ? thread.selectedText : "",
            surroundingText: includePassage
                ? thread.surroundingText
                : Self.surroundingText(thread.surroundingText, omitting: thread.selectedText),
            retrievedPassages: []
        )
    }

    /// Removes the selected passage from the nearby paragraphs so a
    /// dismissed chip cannot still quote it inside the surrounding block.
    private static func surroundingText(_ surrounding: String, omitting passage: String) -> String {
        let focus = passage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !focus.isEmpty, surrounding.contains(focus) else { return surrounding }
        return surrounding.replacingOccurrences(of: focus, with: "")
    }

    private func retrieveContext(
        question: String,
        thread: SelectionThread,
        provider: AssistantConnectorID
    ) async -> AskRetrieval {
        AskContextRetriever.retrieve(
            question: question,
            selectedText: thread.selectedText,
            surroundingText: thread.surroundingText,
            pageIndex: thread.pageIndex,
            referenceIndex: referenceIndex,
            documentIndex: documentIndex,
            // The on-device window is small; cloud/CLI providers can take more.
            passageLimit: provider == .onDevice ? 3 : 5,
            structure: await documentStructure()
        )
    }

    /// The structure of the open document. File-backed documents reuse the
    /// per-URL cache. A document with no URL is copied and read off the main
    /// thread. Nil when this ask was cancelled or the document changed.
    private func documentStructure() async -> AskDocumentStructure? {
        guard let document = pdfDocument else { return nil }
        if let url = document.documentURL {
            guard let built = await DocumentTextPreparation.shared.structure(for: url) else { return nil }
            guard !Task.isCancelled, pdfDocument?.documentURL == url else { return nil }
            return built
        }
        let data = document.dataRepresentation() ?? Data()
        let built = await Task.detached { () -> AskDocumentStructure? in
            guard let copy = PDFDocument(data: data) else { return nil }
            return AskStructureLocator.structure(from: copy)
        }.value
        guard !Task.isCancelled, pdfDocument === document else { return nil }
        return built
    }

    private func resolvedSourceAnchors(
        thread: SelectionThread,
        retrieval: AskRetrieval
    ) -> [AnswerSourceAnchor] {
        guard let document = pdfDocument else { return [] }
        let unlocated = NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        var anchors: [AnswerSourceAnchor] = []
        if let page = document.page(at: thread.pageIndex),
           let pageText = page.string,
           let source = LexicalDocumentIndex.sourceLocation(
               for: thread.selectedText,
               in: pageText,
               pageIndex: thread.pageIndex,
               after: 0
           ) {
            let region = ReferenceEvidenceRegionResolver.exactRegion(
                matchedText: source.matchedText,
                startOffset: source.startOffset,
                endOffset: source.endOffset,
                on: page
            ) ?? unlocated
            anchors.append(AnswerSourceAnchor(
                label: "Selected passage",
                pageIndex: thread.pageIndex,
                region: region,
                sourceID: "S1"
            ))
        }
        for (index, entry) in retrieval.statementReferences.enumerated() {
            guard let source = entry.evidence,
                  source.effectiveSource == .pdfText,
                  let page = document.page(at: entry.pageIndex) else { continue }
            let region = ReferenceEvidenceRegionResolver.exactRegion(for: source, on: page) ?? unlocated
            anchors.append(AnswerSourceAnchor(
                label: entry.reference.displayName,
                pageIndex: entry.pageIndex,
                region: region,
                sourceID: "R\(index + 1)"
            ))
        }
        for (index, record) in retrieval.passageRecords.enumerated() {
            guard let source = record.location,
                  let page = document.page(at: source.pageIndex) else { continue }
            let region = ReferenceEvidenceRegionResolver.exactRegion(
                matchedText: source.matchedText,
                startOffset: source.startOffset,
                endOffset: source.endOffset,
                on: page
            ) ?? unlocated
            anchors.append(AnswerSourceAnchor(
                label: "Retrieved passage",
                pageIndex: source.pageIndex,
                region: region,
                sourceID: "P\(index + 1)"
            ))
        }
        return anchors
    }

}
