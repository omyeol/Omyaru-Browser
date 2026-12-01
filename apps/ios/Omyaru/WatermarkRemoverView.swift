import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import WebKit
import UIKit

// MARK: - Dual-Mode Private Watermark Remover (Web Auto-Inject + Offline Inpainting + Destination Picker)

enum WatermarkResultAction: Equatable {
    case bookshelf
    case copy
    case savePng
}

struct NormalizedBox: Identifiable, Equatable {
    var id = UUID()
    var left: Double
    var top: Double
    var right: Double
    var bottom: Double
}

private final class WeakWatermarkScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
final class WebWatermarkSession: NSObject, ObservableObject, WKNavigationDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    static let defaultUploadURL = "https://www.watermarkremover.io/ko/upload"
    private static let downloadMessageName = "omyaruWatermarkDownload"

    @Published var isLoading = false
    @Published var statusMessage = "시크릿 세션 · 결과 다운로드 시 책장 저장·복사·PNG 저장을 선택할 수 있습니다."

    let webView: WKWebView
    var pendingAutoInjectImage: UIImage?
    var onDownloadedImage: ((Data) -> Void)?

    private var downloadTempURL: URL?
    private var didAutoInjectCurrentLoad = false

    override init() {
        let config = WKWebViewConfiguration()
        // Ephemeral non-persistent data store (true Private / Incognito mode — zero history/cookie retention)
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true

        let controller = WKUserContentController()
        let blobDownloadHook = WKUserScript(
            source: """
            (() => {
              if (window.__omyaruWatermarkDownloadHookInstalled) return;
              window.__omyaruWatermarkDownloadHookInstalled = true;
              const postResult = (dataUrl, filename) => {
                try {
                  if (typeof dataUrl === 'string' && dataUrl.startsWith('data:image/')) {
                    window.webkit?.messageHandlers?.omyaruWatermarkDownload?.postMessage({
                      dataUrl,
                      filename: filename || 'watermark-removed.png'
                    });
                    return true;
                  }
                } catch (_) {}
                return false;
              };
              const interceptUrl = (href, filename, hasDownloadAttr) => {
                if (!href || typeof href !== 'string') return false;
                const lowerName = (filename || '').toLowerCase();
                const looksImageName = /\\.(png|jpe?g|webp|gif|bmp)$/i.test(lowerName);
                if (href.startsWith('data:image/')) {
                  return postResult(href, filename);
                }
                if (href.startsWith('blob:') && (hasDownloadAttr || looksImageName)) {
                  fetch(href).then(r => r.blob()).then(blob => {
                    if (!blob) return;
                    if (!blob.type.startsWith('image/') && !looksImageName) return;
                    const reader = new FileReader();
                    reader.onloadend = () => {
                      if (typeof reader.result === 'string') {
                        postResult(reader.result, filename);
                      }
                    };
                    reader.readAsDataURL(blob);
                  }).catch(() => {});
                  return true;
                }
                return false;
              };
              const origClick = HTMLAnchorElement.prototype.click;
              HTMLAnchorElement.prototype.click = function() {
                try {
                  const href = this.getAttribute('href') || this.href || '';
                  const dl = this.getAttribute('download');
                  if (interceptUrl(href, dl || '', this.hasAttribute('download'))) {
                    return;
                  }
                } catch (_) {}
                return origClick.apply(this, arguments);
              };
              document.addEventListener('click', (e) => {
                const a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
                if (!a) return;
                const href = a.getAttribute('href') || a.href || '';
                const dl = a.getAttribute('download') || '';
                if (interceptUrl(href, dl, true)) {
                  e.preventDefault();
                  e.stopPropagation();
                }
              }, true);
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        controller.addUserScript(blobDownloadHook)
        config.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        controller.add(WeakWatermarkScriptHandler(self), name: Self.downloadMessageName)
        webView.navigationDelegate = self
        webView.backgroundColor = UIColor(red: 0.07, green: 0.08, blue: 0.09, alpha: 1)
    }

    deinit {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.downloadMessageName)
    }

    func load(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let target: String
        if trimmed.isEmpty {
            target = Self.defaultUploadURL
        } else if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            target = trimmed
        } else {
            target = "https://" + trimmed
        }
        if let url = URL(string: target) {
            didAutoInjectCurrentLoad = false
            webView.load(URLRequest(url: url))
        }
    }

    /// Universal DataTransfer + React onChange + watermarkremover.io sessionStorage File Injection
    func injectCapturedImage(_ image: UIImage) {
        Task { @MainActor in
            _ = await injectCapturedImageAsync(image, showFailureHint: true)
        }
    }

    @discardableResult
    func injectCapturedImageAsync(_ image: UIImage, showFailureHint: Bool = false) async -> Bool {
        guard let png = image.pngData() else {
            if showFailureHint { statusMessage = "주입할 이미지가 없습니다." }
            return false
        }
        let b64 = png.base64EncodedString()
        let js = """
        (() => {
          try {
            const b64 = "\(b64)";
            const bin = atob(b64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            const blob = new Blob([bytes], { type: 'image/png' });
            const file = new File([blob], 'omyaru-capture.png', { type: 'image/png', lastModified: Date.now() });

            if (location.hostname.toLowerCase().includes('watermarkremover.io')) {
              try {
                const dataUrl = 'data:image/png;base64,' + b64;
                sessionStorage.setItem('ebg-upload-method', 'explorer');
                sessionStorage.setItem('temp-file-data', JSON.stringify({ name: 'omyaru-capture.png', type: 'image/png', size: bytes.length }));
                sessionStorage.setItem('temp-file-url', dataUrl);
                sessionStorage.setItem('cta-button', 'upload_btn');
              } catch (_) {}
            }

            let injected = 0;
            for (const input of document.querySelectorAll('input[type="file"]')) {
              try {
                const dt = new DataTransfer();
                dt.items.add(file);
                input.files = dt.files;
                if (input._valueTracker) input._valueTracker.setValue('');
                input.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
                input.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
                for (const k of Object.keys(input)) {
                  if (k.startsWith('__reactProps$') || k.startsWith('__reactEventHandlers$')) {
                    const props = input[k];
                    if (props && typeof props.onChange === 'function') {
                      props.onChange({ target: input, currentTarget: input, bubbles: true });
                    }
                  }
                }
                injected++;
              } catch (_) {}
            }
            if (injected === 0) {
              const target = document.querySelector('[data-dropzone], [class*="drop" i], [class*="upload" i], main, body');
              if (target) {
                const dt = new DataTransfer();
                dt.items.add(file);
                const ev = new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer: dt });
                target.dispatchEvent(ev);
              }
            }
            return injected;
          } catch (_) {
            return -1;
          }
        })();
        """

        let count: Int = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in
                continuation.resume(returning: (result as? Int) ?? 0)
            }
        }
        if count > 0 {
            statusMessage = "⚡ 캡처 이미지를 자동 주입했습니다 · 결과 다운로드 시 저장 방식을 선택하세요."
            return true
        } else if showFailureHint {
            statusMessage = "⚡ 업로드 영역으로 전달했습니다 · 페이지 업로드 버튼을 누르거나 다시 눌러보세요."
        }
        return false
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.downloadMessageName,
              let body = message.body as? [String: Any],
              let dataUrl = body["dataUrl"] as? String,
              let commaIdx = dataUrl.firstIndex(of: ",") else { return }
        let base64Part = String(dataUrl[dataUrl.index(after: commaIdx)...])
        guard let rawData = Data(base64Encoded: base64Part, options: .ignoreUnknownCharacters),
              !rawData.isEmpty else { return }
        onDownloadedImage?(rawData)
        statusMessage = "✓ 워터마크 제거 결과 이미지 수신 완료 · 아래에서 저장 방식을 선택하세요."
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        didAutoInjectCurrentLoad = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        guard let image = pendingAutoInjectImage, !didAutoInjectCurrentLoad else { return }
        didAutoInjectCurrentLoad = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self else { return }
            let ok = await self.injectCapturedImageAsync(image, showFailureHint: false)
            if !ok {
                try? await Task.sleep(nanoseconds: 650_000_000)
                _ = await self.injectCapturedImageAsync(image, showFailureHint: false)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // Keep target="_blank" popups inside the same private overlay instead of failing or escaping
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disp.contains("attachment") {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("wm-\(UUID().uuidString)-\(suggestedFilename)")
        downloadTempURL = temp
        completionHandler(temp)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = downloadTempURL, let data = try? Data(contentsOf: url) else { return }
        try? FileManager.default.removeItem(at: url)
        downloadTempURL = nil
        onDownloadedImage?(data)
        statusMessage = "✓ 워터마크 제거 결과 이미지 수신 완료 · 아래에서 저장 방식을 선택하세요."
    }
}

struct WatermarkRemoverView: View {
    @Environment(\.dismiss) private var dismiss
    let webView: WKWebView?
    let sourceURL: String
    var initialCapturedImage: UIImage? = nil
    var initialTargetFolder: String = ""
    var preferredResultAction: WatermarkResultAction = .bookshelf
    var configuredWebToolURL: String = ""
    @ObservedObject var shelf: ShelfModel = .shared

    @State private var mode: Int = 1 // 1 = Private Web Tool (⚡ 자동 주입), 0 = Offline Inpainting
    @State private var originalImage: UIImage? = nil
    @State private var processedImage: UIImage? = nil
    @State private var downloadedResultImage: UIImage? = nil
    @State private var downloadedResultPngData: Data? = nil
    @State private var boxes: [NormalizedBox] = [
        NormalizedBox(left: 0.72, top: 0.90, right: 0.98, bottom: 0.98)
    ]
    @State private var selectedBoxID: UUID? = nil
    @State private var showOriginal: Bool = false
    @State private var processing: Bool = false
    @State private var selectedPhoto: PhotosPickerItem? = nil
    @State private var showFileImporter = false
    @State private var targetFolder: String = ""
    @State private var showFolderPicker = false
    @State private var webToolURLInput: String = ""
    @State private var statusMessage: String = "워터마크 영역을 지정한 뒤 [워터마크 제거 실행]을 누르거나 상단에서 시크릿 웹 도구(⚡ 자동 주입)를 사용하세요."
    @State private var feedbackToast: String? = nil
    @State private var exportingPNG = false
    @State private var exportDoc = CapturePNGDocument(data: Data())
    @StateObject private var webSession = WebWatermarkSession()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash.fill")
                            .font(.caption2)
                        Text("시크릿")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(Color(red: 0.84, green: 0.78, blue: 1.0))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.28), in: Capsule())

                    Picker("제거 방식", selection: $mode) {
                        Text("웹 도구 (⚡ 자동 주입)").tag(1)
                        Text("내장 즉시 복원").tag(0)
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(red: 0.11, green: 0.11, blue: 0.12))

                if mode == 1 {
                    webToolWorkspace
                } else {
                    offlineToolbar
                    imageWorkspace
                    offlineControlsBar
                }
            }
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("워터마크 삭제")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        Image(systemName: "photo")
                    }
                    Button {
                        showFileImporter = true
                    } label: {
                        Image(systemName: "folder")
                    }
                }
            }
            .task {
                if targetFolder.isEmpty {
                    targetFolder = initialTargetFolder.isEmpty ? shelf.activeFolder : initialTargetFolder
                }
                if webToolURLInput.isEmpty {
                    webToolURLInput = configuredWebToolURL.isEmpty ? WebWatermarkSession.defaultUploadURL : configuredWebToolURL
                }
                webSession.onDownloadedImage = { rawData in
                    handleWebDownloadedImage(rawData)
                }
                if let initial = initialCapturedImage {
                    originalImage = initial
                    webSession.pendingAutoInjectImage = initial
                    selectedBoxID = boxes.first?.id
                    mode = 1
                } else if originalImage == nil, let webView {
                    if let snap = await WebpageCaptureEngine.captureStitchedViewportPages(webView: webView, viewportCount: 1) {
                        originalImage = snap
                        webSession.pendingAutoInjectImage = snap
                        selectedBoxID = boxes.first?.id
                    }
                }
                if mode == 1 && webSession.webView.url == nil {
                    webSession.load(urlString: webToolURLInput)
                }
            }
            .onChange(of: mode) { newMode in
                if newMode == 1 && webSession.webView.url == nil {
                    webSession.load(urlString: webToolURLInput)
                }
            }
            .onChange(of: selectedPhoto) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        originalImage = img
                        webSession.pendingAutoInjectImage = img
                        processedImage = nil
                        statusMessage = "사진을 불러왔습니다."
                        if mode == 1 {
                            webSession.injectCapturedImage(img)
                        }
                    }
                    selectedPhoto = nil
                }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image]) { result in
                if case let .success(url) = result {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                        originalImage = img
                        webSession.pendingAutoInjectImage = img
                        processedImage = nil
                        statusMessage = "파일에서 이미지를 불러왔습니다."
                        if mode == 1 {
                            webSession.injectCapturedImage(img)
                        }
                    }
                }
            }
            .fileExporter(
                isPresented: $exportingPNG,
                document: exportDoc,
                contentType: .png,
                defaultFilename: "Omyaru-watermark-\(Int(Date().timeIntervalSince1970)).png"
            ) { result in
                if case .success = result {
                    showFeedback("✓ PNG 파일로 저장 완료!")
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                CaptureFolderPickerSheet(shelf: shelf, selectedFolder: $targetFolder)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Downloaded Image Handling & Shared Destination Picker

    private func handleWebDownloadedImage(_ rawData: Data) {
        guard let image = UIImage(data: rawData),
              let pngData = image.pngData() else {
            webSession.statusMessage = "수신한 파일을 이미지로 열 수 없습니다."
            return
        }
        withAnimation(.easeOut(duration: 0.2)) {
            downloadedResultImage = image
            downloadedResultPngData = pngData
        }
        feedbackToast = nil
    }

    private func showFeedback(_ text: String) {
        feedbackToast = text
        statusMessage = text
        webSession.statusMessage = text
    }

    private func saveResultToBookshelf(pngData: Data) {
        let folder = targetFolder.isEmpty ? shelf.activeFolder : targetFolder
        if shelf.addImageData(pngData, fileExtension: "png", toFolder: folder, sourceUrl: sourceURL) != nil {
            showFeedback("✓ 책장 ‘\(BookshelfPath.leaf(folder))’에 저장 완료!")
        } else {
            showFeedback("책장 저장에 실패했습니다.")
        }
    }

    private func copyResultToClipboard(image: UIImage, pngData: Data) {
        UIPasteboard.general.setData(pngData, forPasteboardType: UTType.png.identifier)
        UIPasteboard.general.image = image
        showFeedback("✓ 클립보드에 복사 완료!")
    }

    private func exportResultAsPNG(pngData: Data) {
        exportDoc = CapturePNGDocument(data: pngData)
        exportingPNG = true
    }

    // MARK: - Mode 1: Private Web Watermark Remover Tool

    private var webToolWorkspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let thumb = originalImage {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                TextField("워터마크 삭제 사이트 주소", text: $webToolURLInput)
                    .font(.caption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.16, green: 0.16, blue: 0.18), in: RoundedRectangle(cornerRadius: 8))
                    .onSubmit {
                        webSession.load(urlString: webToolURLInput)
                    }
                Button("이동") {
                    webSession.load(urlString: webToolURLInput)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    if let img = originalImage {
                        webSession.injectCapturedImage(img)
                    }
                } label: {
                    Text("⚡ 사진 주입")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.49, green: 0.36, blue: 1.0))
                .controlSize(.small)
                .disabled(originalImage == nil)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(red: 0.12, green: 0.12, blue: 0.14))

            if webSession.isLoading {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            BrowserWebView(webView: webSession.webView)

            if let resultImg = downloadedResultImage, let resultPng = downloadedResultPngData {
                webDownloadResultBar(image: resultImg, pngData: resultPng)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                Text(webSession.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.10, green: 0.10, blue: 0.12))
            }
        }
    }

    private func webDownloadResultBar(image: UIImage, pngData: Data) -> some View {
        let pxW = Int(image.size.width * image.scale)
        let pxH = Int(image.size.height * image.scale)
        let folderLeaf = BookshelfPath.leaf(targetFolder.isEmpty ? shelf.activeFolder : targetFolder)

        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.green.opacity(0.75), lineWidth: 1.5)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(feedbackToast ?? "✓ 워터마크 제거 완료 (\(pxW) × \(pxH))")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color(red: 0.49, green: 0.91, blue: 0.66))
                        .lineLimit(1)
                    Text("책장 저장 · 복사 · PNG 저장 중 원하는 방식을 선택하세요")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    showFolderPicker = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(folderLeaf).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.17, green: 0.18, blue: 0.22), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        downloadedResultImage = nil
                        downloadedResultPngData = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                .buttonStyle(.plain)
            }

            destinationActionButtons(image: image, pngData: pngData)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(red: 0.10, green: 0.11, blue: 0.14))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.green.opacity(0.55))
                .frame(height: 1.5)
        }
    }

    @ViewBuilder
    private func destinationActionButtons(image: UIImage, pngData: Data) -> some View {
        HStack(spacing: 8) {
            if preferredResultAction == .copy {
                Button {
                    copyResultToClipboard(image: image, pngData: pngData)
                } label: {
                    Label("복사", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    copyResultToClipboard(image: image, pngData: pngData)
                } label: {
                    Label("복사", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
            }

            if preferredResultAction == .savePng {
                Button {
                    exportResultAsPNG(pngData: pngData)
                } label: {
                    Label("PNG 저장", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    exportResultAsPNG(pngData: pngData)
                } label: {
                    Label("PNG 저장", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
            }

            if preferredResultAction == .bookshelf {
                Button {
                    saveResultToBookshelf(pngData: pngData)
                } label: {
                    Label("책장에 저장", systemImage: "books.vertical.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    saveResultToBookshelf(pngData: pngData)
                } label: {
                    Label("책장에 저장", systemImage: "books.vertical.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Mode 0: Built-in Offline Inpainting

    private var offlineToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    let box = NormalizedBox(left: 0.30, top: 0.40, right: 0.70, bottom: 0.55)
                    boxes.append(box)
                    selectedBoxID = box.id
                    processedImage = nil
                } label: {
                    Label("영역 추가", systemImage: "plus.rectangle.on.rectangle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.17, green: 0.17, blue: 0.19), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    boxes = [
                        NormalizedBox(left: 0.70, top: 0.91, right: 0.99, bottom: 0.99),
                        NormalizedBox(left: 0.01, top: 0.91, right: 0.30, bottom: 0.99)
                    ]
                    selectedBoxID = boxes.first?.id
                    processedImage = nil
                    statusMessage = "하단 좌/우 코너 워터마크 영역을 자동 선택했습니다."
                } label: {
                    Label("코너 자동 감지", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.17, green: 0.17, blue: 0.19), in: Capsule())
                }
                .buttonStyle(.plain)

                if boxes.count > 1, let selected = selectedBoxID {
                    Button {
                        boxes.removeAll { $0.id == selected }
                        selectedBoxID = boxes.first?.id
                        processedImage = nil
                    } label: {
                        Label("영역 삭제", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.17, green: 0.17, blue: 0.19), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if processedImage != nil {
                    Toggle("원본 비교", isOn: $showOriginal)
                        .toggleStyle(.button)
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
    }

    private var imageWorkspace: some View {
        ZStack {
            if let displayImage = (showOriginal || processedImage == nil) ? originalImage : processedImage {
                GeometryReader { geo in
                    let fitted = fitSize(imageSize: displayImage.size, in: geo.size)
                    let originX = (geo.size.width - fitted.width) / 2
                    let originY = (geo.size.height - fitted.height) / 2

                    ZStack(alignment: .topLeading) {
                        Image(uiImage: displayImage)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)

                        if processedImage == nil || showOriginal {
                            ForEach($boxes) { $box in
                                let isSelected = box.id == selectedBoxID
                                let rect = CGRect(
                                    x: originX + fitted.width * box.left,
                                    y: originY + fitted.height * box.top,
                                    width: fitted.width * (box.right - box.left),
                                    height: fitted.height * (box.bottom - box.top)
                                )
                                ZStack {
                                    Rectangle()
                                        .fill(Color.cyan.opacity(0.20))
                                        .overlay(
                                            Rectangle().strokeBorder(isSelected ? Color.cyan : Color.white.opacity(0.75), lineWidth: isSelected ? 2.5 : 1.5)
                                        )
                                        .frame(width: max(8, rect.width), height: max(8, rect.height))
                                        .position(x: rect.midX, y: rect.midY)
                                        .gesture(
                                            DragGesture()
                                                .onChanged { value in
                                                    selectedBoxID = box.id
                                                    let w = box.right - box.left
                                                    let h = box.bottom - box.top
                                                    let cx = Double((value.location.x - originX) / max(1, fitted.width))
                                                    let cy = Double((value.location.y - originY) / max(1, fitted.height))
                                                    let newLeft = min(1 - w, max(0, cx - w / 2))
                                                    let newTop = min(1 - h, max(0, cy - h / 2))
                                                    box.left = newLeft
                                                    box.right = newLeft + w
                                                    box.top = newTop
                                                    box.bottom = newTop + h
                                                }
                                        )

                                    Circle()
                                        .fill(Color.cyan)
                                        .frame(width: 18, height: 18)
                                        .position(x: rect.maxX, y: rect.maxY)
                                        .gesture(
                                            DragGesture()
                                                .onChanged { value in
                                                    selectedBoxID = box.id
                                                    let nx = Double((value.location.x - originX) / max(1, fitted.width))
                                                    let ny = Double((value.location.y - originY) / max(1, fitted.height))
                                                    box.right = min(1, max(box.left + 0.03, nx))
                                                    box.bottom = min(1, max(box.top + 0.03, ny))
                                                }
                                        )
                                }
                            }
                        }
                    }
                }
                .padding(12)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 44))
                        .foregroundStyle(.cyan)
                    Text("우측 상단에서 사진을 선택하거나 웹페이지에서 실행해 주세요.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if processing {
                ProgressView("워터마크 영역 복원 중...")
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var offlineControlsBar: some View {
        let folderLeaf = BookshelfPath.leaf(targetFolder.isEmpty ? shelf.activeFolder : targetFolder)
        let activeOut = processedImage ?? originalImage
        let activePng = activeOut?.pngData()

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    showFolderPicker = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(folderLeaf).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.17, green: 0.18, blue: 0.22), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                runInpainting()
            } label: {
                Label(processedImage == nil ? "워터마크 제거 실행" : "다시 복원", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(originalImage == nil || processing)

            if let out = activeOut, let png = activePng {
                destinationActionButtons(image: out, pngData: png)
            }
        }
        .padding(12)
        .background(Color(red: 0.11, green: 0.11, blue: 0.13))
    }

    private func fitSize(imageSize: CGSize, in container: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    private func runInpainting() {
        guard let source = originalImage else { return }
        let targetBoxes = boxes
        processing = true
        Task {
            let output = await Task.detached(priority: .userInitiated) {
                Self.inpaintBoxes(in: source, boxes: targetBoxes)
            }.value
            processedImage = output
            showOriginal = false
            processing = false
            statusMessage = "워터마크 제거 완료! 책장 저장 · 복사 · PNG 저장 중 선택하세요."
        }
    }

    nonisolated private static func inpaintBoxes(in image: UIImage, boxes: [NormalizedBox]) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let width = cg.width
        let height = cg.height
        guard width > 4, height > 4 else { return image }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return image }

        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        for box in boxes {
            let x0 = max(1, min(width - 2, Int(Double(width) * box.left)))
            let x1 = max(x0 + 1, min(width - 2, Int(Double(width) * box.right)))
            let y0 = max(1, min(height - 2, Int(Double(height) * box.top)))
            let y1 = max(y0 + 1, min(height - 2, Int(Double(height) * box.bottom)))
            let boxW = Double(max(1, x1 - x0))
            let boxH = Double(max(1, y1 - y0))

            for y in y0...y1 {
                let ty = Double(y - y0) / boxH
                let leftIdx = (y * width + (x0 - 1)) * 4
                let rightIdx = (y * width + (x1 + 1)) * 4
                for x in x0...x1 {
                    let tx = Double(x - x0) / boxW
                    let topIdx = ((y0 - 1) * width + x) * 4
                    let botIdx = ((y1 + 1) * width + x) * 4

                    let wx = 1.0 / max(0.001, min(tx, 1.0 - tx))
                    let wy = 1.0 / max(0.001, min(ty, 1.0 - ty))
                    let totalW = wx + wy

                    let dstIdx = (y * width + x) * 4
                    for c in 0..<3 {
                        let horiz = (1.0 - tx) * Double(pixels[leftIdx + c]) + tx * Double(pixels[rightIdx + c])
                        let vert = (1.0 - ty) * Double(pixels[topIdx + c]) + ty * Double(pixels[botIdx + c])
                        let blended = (horiz * wx + vert * wy) / totalW
                        pixels[dstIdx + c] = UInt8(max(0, min(255, Int(blended.rounded()))))
                    }
                    pixels[dstIdx + 3] = 255
                }
            }
        }

        guard let outCG = ctx.makeImage() else { return image }
        return UIImage(cgImage: outCG, scale: image.scale, orientation: image.imageOrientation)
    }
}
