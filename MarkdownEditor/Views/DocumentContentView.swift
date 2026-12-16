import SwiftUI
import WebKit
import MarkdownCore

// MARK: - 문서 콘텐츠 뷰
// NSHostingView에서 호스팅되는 SwiftUI 루트 뷰
// DocumentManager를 외부(DocumentWindowController)에서 주입받음

struct DocumentContentView: View {
    // DocumentManager는 외부에서 주입됨 (DocumentWindowController가 소유)
    @ObservedObject var documentManager: DocumentManager

    // 앱 상태 및 에디터 상태
    @StateObject private var appState = AppState()
    @StateObject private var actionHandler = EditorActionHandler()
    @StateObject private var scrollSyncManager = ScrollSyncManager()
    @StateObject private var previewDebouncer = PreviewDebouncer(delay: 0.3)
    @StateObject private var findReplaceManager = FindReplaceManager()

    // HTML 콘텐츠 (프리뷰용)
    @State private var htmlContent: String = ""

    // 디렉토리 접근 요청 여부 (뷰 생성 시마다 리셋 — 의도적)
    @State private var hasRequestedDirectoryAccess = false

    // 아웃라인 표시 여부
    @State private var showOutline: Bool = false

    // 현재 커서 라인 (아웃라인 하이라이트용)
    // @State로 "보관"만 한다 — @StateObject로 두면 이 뷰가 구독하게 되어
    // 커서 라인이 바뀔 때마다 에디터·프리뷰까지 전체 body가 재평가된다.
    @State private var outlineState = OutlineState()

    // 포커스 모드 표시 여부
    @State private var focusMode: Bool = false

    // Typewriter Mode 상태
    @State private var typewriterMode: Bool = false

    private let markdownProcessor = MarkdownProcessor()

    var body: some View {
        EditorPreviewSplitView(
            documentManager: documentManager,
            appState: appState,
            actionHandler: actionHandler,
            scrollSyncManager: scrollSyncManager,
            htmlContent: $htmlContent,
            onFileDrop: handleFileDrop,
            onImageDrop: handleImageDrop,
            onContentChange: { newContent in
                documentManager.updateContent(newContent)
                // 디바운스: 편집 중에는 프리뷰 업데이트 지연
                previewDebouncer.debounce {
                    updatePreview()
                }
                // 찾기 패널 열려있으면 매치 갱신
                if findReplaceManager.isVisible {
                    findReplaceManager.findAll()
                }
            },
            findReplaceManager: findReplaceManager,
            onCursorLineChange: { line in
                // 아웃라인이 닫혀 있으면 갱신 자체를 스킵 (구독자가 없으므로 순수 낭비)
                guard showOutline else { return }
                guard outlineState.currentLine != line else { return }
                outlineState.currentLine = line
            },
            showOutline: showOutline,
            outlineState: outlineState,
            onSelectHeading: { lineNumber, headingIndex in
                DebugLogger.shared.log("[Outline] === HEADING CLICKED === line:\(lineNumber), index:\(headingIndex), currentLine(before):\(outlineState.currentLine)")
                // 아웃라인 클릭 타임스탬프 기록 (프리뷰 smooth scroll 동안 스크롤 기반 덮어쓰기 방지)
                scrollSyncManager.lastOutlineClickTime = CACurrentMediaTime()
                if !scrollSyncManager.isEditorVisible {
                    // 에디터가 숨겨져 있으면 커서 이동 콜백이 없으므로 하이라이트를 직접 갱신한다
                    outlineState.currentLine = lineNumber
                }
                moveCursorToLine(lineNumber)
                DebugLogger.shared.log("[Outline] after moveCursorToLine, currentLine:\(outlineState.currentLine)")
                // 에디터와 프리뷰를 같은 제목으로 이동시킨다.
                // 클릭 직후에는 에디터 스크롤 기반 동기화가 억제되므로 프리뷰를 직접 이동시킨다.
                scrollEditorToLine(lineNumber)
                if let webView = scrollSyncManager.previewWebView {
                    scrollSyncManager.scrollPreviewToLine(lineNumber, in: webView)
                }
                DebugLogger.shared.log("[Outline] after scroll, currentLine:\(outlineState.currentLine)")
            },
            focusMode: focusMode,
            typewriterMode: typewriterMode,
            onInsertImageFromFile: handleInsertImageFromFile,
            onImageFilesDrop: handleImageFilesDrop
        )
        .frame(minWidth: 800, minHeight: 600)
        .onAppear {
            DebugLogger.shared.log("DocumentContentView.onAppear")
            updatePreview()
            scrollSyncManager.onPreviewLineChange = { line in
                guard showOutline,
                      CACurrentMediaTime() - scrollSyncManager.lastOutlineClickTime >= 1.0,
                      outlineState.currentLine != line else { return }
                outlineState.currentLine = line
            }
        }
        .onChange(of: documentManager.currentFileURL) { _ in
            // 다른 문서의 위치를 이어받지 않는다
            scrollSyncManager.lastPreviewLine = 0
        }
        .onChange(of: documentManager.content) { _ in
            // DocumentManager의 content가 외부에서 변경될 때 (파일 로드 등)
            previewDebouncer.updateNow {
                updatePreview()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleOutline"))) { n in
            guard isMyWindow(n) else { return }
            showOutline.toggle()
        }
        .onChange(of: showOutline) { visible in
            // 아웃라인이 닫혀 있는 동안에는 currentLine 갱신을 스킵하므로 값이 낡아 있다.
            // 열리는 순간 현재 커서 위치로 시딩해 하이라이트가 즉시 맞게 표시되도록 한다.
            guard visible else { return }
            seedOutlineCurrentLine()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleFocusMode"))) { n in
            guard isMyWindow(n) else { return }
            focusMode.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleTypewriterMode"))) { n in
            guard isMyWindow(n) else { return }
            typewriterMode.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowFindPanel"))) { n in
            guard isMyWindow(n) else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                findReplaceManager.show(withReplace: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowReplacePanel"))) { n in
            guard isMyWindow(n) else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                findReplaceManager.show(withReplace: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FindNext"))) { n in
            guard isMyWindow(n) else { return }
            findReplaceManager.findNext()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FindPrevious"))) { n in
            guard isMyWindow(n) else { return }
            findReplaceManager.findPrevious()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("CloseFindPanel"))) { n in
            guard isMyWindow(n) else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                findReplaceManager.close()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("InsertImageFromFile"))) { n in
            guard isMyWindow(n) else { return }
            handleInsertImageFromFile()
        }
        .onChange(of: appState.showPreviewPane) { show in
            if show { updatePreview() }
        }
        .onChange(of: appState.showEditorPane) { show in
            guard appState.showPreviewPane else { return }
            // 폭 변화로 생기는 스크롤 이벤트가 덮어쓰기 전에 현재 위치를 기억한다
            let line = scrollSyncManager.lastPreviewLine
            scrollSyncManager.beginLoadSettling()
            // 패널 추가·제거와 폭 변경이 반영된 다음에 처리한다
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                scrollSyncManager.realign(toLine: line, restoresEvenSplit: show)
                if !show && findReplaceManager.isVisible {
                    findReplaceManager.searchTarget = .preview
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RequestSaveBeforeImage"))) { notification in
            handleSaveBeforeImageDrop(notification: notification)
        }
    }

    // MARK: - 윈도우 스코핑
    private func isMyWindow(_ notification: NotificationCenter.Publisher.Output) -> Bool {
        guard let senderWindow = notification.object as? NSWindow else { return true }
        // 에디터가 숨겨져 있으면 프리뷰가 속한 윈도우로 판단한다
        guard let myWindow = actionHandler.textView?.window
                ?? scrollSyncManager.previewWebView?.window else { return false }
        return senderWindow === myWindow
    }

    // MARK: - 아웃라인 하이라이트 시딩

    /// 아웃라인이 열릴 때 현재 커서 라인을 outlineState에 반영한다.
    /// (닫혀 있는 동안 갱신을 스킵하므로 열리는 시점에 한 번 맞춰준다)
    private func seedOutlineCurrentLine() {
        guard let textView = actionHandler.textView else {
            outlineState.currentLine = Int(scrollSyncManager.lastPreviewLine)
            return
        }
        let nsText = textView.string as NSString
        let location = min(textView.selectedRange().location, nsText.length)
        let line = nsText.substring(to: location).components(separatedBy: "\n").count - 1
        if outlineState.currentLine != line {
            outlineState.currentLine = line
        }
    }

    // MARK: - 프리뷰 업데이트

    private func updatePreview() {
        // 프리뷰가 꺼져 있으면 HTML 변환 스킵
        guard appState.showPreviewPane else { return }

        var html = markdownProcessor.convertToHTML(documentManager.content)
        // 로컬 이미지를 me-asset:// 스킴으로 재작성 — LocalImageSchemeHandler가 온디맨드 서빙
        if let docURL = documentManager.currentFileURL {
            let rewritten = MarkdownImageHelper.rewriteLocalImages(in: html, documentURL: docURL)
            html = rewritten.html

            // 해석 실패한 이미지가 있으면 sandbox 차단일 수 있으므로 디렉토리 접근 권한 요청
            if rewritten.unresolvedCount > 0 && !hasRequestedDirectoryAccess {
                hasRequestedDirectoryAccess = true
                DirectoryBookmarkManager.shared.requestAccess(forDirectoryOf: docURL) { granted in
                    if granted {
                        // 접근 권한 획득 후 재시도
                        DispatchQueue.main.async {
                            self.updatePreview()
                        }
                    }
                }
            }
        }
        htmlContent = html
    }

    // MARK: - 커서 이동 (스크롤 없이)
    // 에디터 커서만 해당 라인으로 이동 → textViewDidChangeSelection 발동
    // → currentLine 업데이트 + lastSelectionTime 설정 (scrollViewDidScroll 덮어쓰기 방지)
    private func moveCursorToLine(_ lineNumber: Int) {
        guard let scrollView = scrollSyncManager.editorScrollView,
              let textView = scrollView.documentView as? NSTextView else {
            DebugLogger.shared.log("[Outline] moveCursorToLine FAILED: no scrollView or textView")
            return
        }

        let nsText = textView.string as NSString
        let lines = textView.string.components(separatedBy: "\n")

        var charIndex = 0
        for i in 0..<min(lineNumber, lines.count) {
            charIndex += (lines[i] as NSString).length + 1
        }

        let location = min(charIndex, nsText.length)
        DebugLogger.shared.log("[Outline] moveCursorToLine(\(lineNumber)) → charIndex:\(charIndex), location:\(location), totalLength:\(nsText.length)")
        textView.setSelectedRange(NSRange(location: location, length: 0))
        DebugLogger.shared.log("[Outline] setSelectedRange done, actual selectedRange: \(textView.selectedRange())")
    }

    // MARK: - 에디터 헤딩으로 스크롤
    private func scrollEditorToLine(_ lineNumber: Int) {
        guard let scrollView = scrollSyncManager.editorScrollView,
              let textView = scrollView.documentView as? NSTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let lines = textView.string.components(separatedBy: "\n")
        var charIndex = 0
        for i in 0..<min(lineNumber, lines.count) {
            charIndex += (lines[i] as NSString).length + 1
        }

        let nsText = textView.string as NSString
        let location = min(charIndex, nsText.length)
        let range = NSRange(location: location, length: 0)

        // 절대 좌표로 스크롤하기 전에 선행 구간 레이아웃을 확정한다.
        // (연속 레이아웃에서는 대개 이미 확정돼 즉시 반환되는 방어적 호출)
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: location))
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        // 문서 끝을 넘겨 빈 영역이 보이지 않게 한다
        let maxY = max(0, textView.frame.height - scrollView.contentView.bounds.height)
        let targetY = min(lineRect.origin.y + textView.textContainerInset.height, maxY)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - 드래그 앤 드롭 처리 (파일)

    private func handleFileDrop(_ fileURLs: [URL]) {
        guard !fileURLs.isEmpty else { return }

        DebugLogger.shared.log("DocumentContentView.handleFileDrop: \(fileURLs.count) files")

        // 현재 문서가 비어있으면 첫 번째 파일을 현재 윈도우에서 열기
        if documentManager.currentFileURL == nil && documentManager.content.isEmpty {
            // 이미 열린 파일인지 확인
            if let existingController = TabService.shared.findController(for: fileURLs[0]) {
                existingController.window?.makeKeyAndOrderFront(nil)
                // 나머지 파일들은 새 윈도우에서 열기
                for url in fileURLs.dropFirst() {
                    TabService.shared.openDocument(url: url)
                }
            } else {
                documentManager.loadFile(from: fileURLs[0])
                updatePreview()

                // 나머지 파일들은 새 윈도우에서 열기
                for url in fileURLs.dropFirst() {
                    TabService.shared.openDocument(url: url)
                }
            }
        } else {
            // 현재 문서가 있으면 모든 파일을 새 윈도우에서 열기
            for url in fileURLs {
                TabService.shared.openDocument(url: url)
            }
        }
    }

    // MARK: - 파일에서 이미지 삽입 (NSOpenPanel)

    private func handleInsertImageFromFile() {
        if documentManager.currentFileURL == nil {
            let alert = NSAlert()
            alert.messageText = L("alert.save_required.title")
            alert.informativeText = L("alert.save_required.message")
            alert.addButton(withTitle: L("button.ok"))
            alert.addButton(withTitle: L("button.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            documentManager.saveDocumentAs()
            guard documentManager.currentFileURL != nil else { return }
        }

        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseDirectories = false
        openPanel.allowedContentTypes = [.png, .jpeg, .gif, .svg, .webP, .tiff, .bmp]
        openPanel.message = L("panel.image_open.message")

        // 문서 디렉토리를 기본 위치로
        if let docURL = documentManager.currentFileURL {
            openPanel.directoryURL = docURL.deletingLastPathComponent()
        }

        guard openPanel.runModal() == .OK, !openPanel.urls.isEmpty else { return }

        guard let textView = actionHandler.textView else { return }

        guard let docURL = documentManager.currentFileURL else { return }
        let docDir = docURL.deletingLastPathComponent()
        let markdownSnippets = openPanel.urls.map { MarkdownImageHelper.markdownImageSnippet(imageURL: $0, docDir: docDir) }

        let insertion = markdownSnippets.joined(separator: "\n") + "\n"
        let selectedRange = textView.selectedRange()

        if textView.shouldChangeText(in: selectedRange, replacementString: insertion) {
            textView.textStorage?.replaceCharacters(in: selectedRange, with: insertion)
            textView.didChangeText()
            let newPosition = selectedRange.location + (insertion as NSString).length
            textView.setSelectedRange(NSRange(location: newPosition, length: 0))
        }

        // 콘텐츠 변경 반영
        documentManager.updateContent(textView.string)
        previewDebouncer.debounce {
            updatePreview()
        }
    }

    // MARK: - 이미 존재하는 이미지 파일 드롭 처리 (저장 불필요)
    private func handleImageFilesDrop(_ imageURLs: [URL]) {
        if documentManager.currentFileURL == nil {
            // Untitled 문서면 notification으로 저장 유도
            NotificationCenter.default.post(
                name: NSNotification.Name("RequestSaveBeforeImage"),
                object: nil,
                userInfo: [
                    "textView": actionHandler.textView as Any,
                    "imageURLs": imageURLs
                ]
            )
            return
        }

        guard let textView = actionHandler.textView,
              let docURL = documentManager.currentFileURL else { return }

        let docDir = docURL.deletingLastPathComponent()
        let markdownSnippets = imageURLs.map { MarkdownImageHelper.markdownImageSnippet(imageURL: $0, docDir: docDir) }

        let insertion = markdownSnippets.joined(separator: "\n") + "\n"
        let selectedRange = textView.selectedRange()

        if textView.shouldChangeText(in: selectedRange, replacementString: insertion) {
            textView.textStorage?.replaceCharacters(in: selectedRange, with: insertion)
            textView.didChangeText()
            let newPosition = selectedRange.location + (insertion as NSString).length
            textView.setSelectedRange(NSRange(location: newPosition, length: 0))
        }

        documentManager.updateContent(textView.string)
        previewDebouncer.debounce { updatePreview() }
    }

    // MARK: - 미저장 문서 이미지 드롭 시 저장 유도
    private func handleSaveBeforeImageDrop(notification: NotificationCenter.Publisher.Output) {
        guard let userInfo = notification.userInfo,
              let sourceTextView = userInfo["textView"] as? NSTextView,
              sourceTextView === actionHandler.textView else { return }

        guard let imageURLs = userInfo["imageURLs"] as? [URL] else { return }

        let alert = NSAlert()
        alert.messageText = L("alert.save_required.title")
        alert.informativeText = L("alert.save_required.message")
        alert.addButton(withTitle: L("button.ok"))
        alert.addButton(withTitle: L("button.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        documentManager.saveDocumentAs()
        guard let docURL = documentManager.currentFileURL,
              let textView = actionHandler.textView else { return }

        let docDir = docURL.deletingLastPathComponent()
        let markdownSnippets = imageURLs.map { MarkdownImageHelper.markdownImageSnippet(imageURL: $0, docDir: docDir) }

        let insertion = markdownSnippets.joined(separator: "\n") + "\n"
        let selectedRange = textView.selectedRange()
        if textView.shouldChangeText(in: selectedRange, replacementString: insertion) {
            textView.textStorage?.replaceCharacters(in: selectedRange, with: insertion)
            textView.didChangeText()
            let newPosition = selectedRange.location + (insertion as NSString).length
            textView.setSelectedRange(NSRange(location: newPosition, length: 0))
        }
        documentManager.updateContent(textView.string)
        previewDebouncer.debounce { updatePreview() }
    }

    // MARK: - 이미지 드롭 처리

    private func handleImageDrop(image: NSImage, suggestedName: String) -> String? {
        if documentManager.currentFileURL == nil {
            let alert = NSAlert()
            alert.messageText = L("alert.save_required.title")
            alert.informativeText = L("alert.save_required.message")
            alert.addButton(withTitle: L("button.ok"))
            alert.addButton(withTitle: L("button.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            documentManager.saveDocumentAs()
            guard documentManager.currentFileURL != nil else { return nil }
        }

        // PNG 데이터 생성
        guard let tiffData = image.tiffRepresentation,
              let bitmapRep = NSBitmapImageRep(data: tiffData),
              let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            DebugLogger.shared.log("[ImageDrop] Image data conversion failed")
            return nil
        }

        // NSSavePanel로 사용자에게 저장 위치 선택 (Sandbox 권한 자동 획득)
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = suggestedName
        savePanel.allowedContentTypes = [.png]
        savePanel.canCreateDirectories = true

        // 문서 디렉토리의 images/ 폴더를 기본 위치로 제안
        if let docURL = documentManager.currentFileURL {
            let imageDir = docURL.deletingLastPathComponent().appendingPathComponent("images")
            savePanel.directoryURL = imageDir
        }

        guard savePanel.runModal() == .OK, let savedURL = savePanel.url else {
            return nil
        }

        do {
            try pngData.write(to: savedURL)
            DebugLogger.shared.log("[ImageDrop] Saved image: \(savedURL.path)")

            // 문서 기준 상대 경로 계산
            if let docURL = documentManager.currentFileURL {
                let docDir = docURL.deletingLastPathComponent()
                let imagePath = savedURL.path
                let docPath = docDir.path

                if imagePath.hasPrefix(docPath + "/") {
                    let relativePath = String(imagePath.dropFirst(docPath.count + 1))
                    return relativePath
                }
            }

            // 상대 경로 계산 실패 시 절대 경로
            return savedURL.path
        } catch {
            DebugLogger.shared.log("[ImageDrop] Image save failed: \(error)")
            return nil
        }
    }
}

#Preview {
    DocumentContentView(documentManager: DocumentManager())
}
