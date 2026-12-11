import SwiftUI
import WebKit
import UniformTypeIdentifiers
import UIKit
import AVFoundation
import Network

@main
struct OmyaruApp: App {
    @UIApplicationDelegateAdaptor(OmyaruAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var browser = BrowserModel()
    @ObservedObject private var appLock = AppLockManager.shared
    @ObservedObject private var bookshelfLock = BookshelfLockManager.shared
    @ObservedObject private var driveSync = DriveSyncManager.shared
    @ObservedObject private var sharedFolder = SharedSyncFolderManager.shared
    @State private var showInitialSyncFolderPrompt = false
    @State private var promptedFolderThisLaunch = false

    private var shouldShowInactivePrivacyShield: Bool {
        guard scenePhase != .active else { return false }
        guard appLock.isEnabled || appLock.appSwitchBlackShield else { return false }
        // Never flash the lock-icon shield during Face ID/Touch ID authentication or right after biometric unlock
        // while iOS transitions scenePhase back from .inactive -> .active!
        if scenePhase == .inactive && (appLock.suppressInactiveShield || bookshelfLock.suppressInactiveShield) {
            return false
        }
        return true
    }

    private var effectiveRootColorScheme: ColorScheme? {
        if appLock.isLocked { return .dark }
        if browser.preferences.pageColorScheme == .light { return .light }
        if !browser.isStartPage && !browser.isDarkChromeOverlayActive && browser.activePageTopIsLight {
            return .light
        }
        return browser.preferences.pageColorScheme.swiftUIColorScheme
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                BrowserScreen()
                    .environmentObject(browser)

                if appLock.isLocked {
                    AppLockOverlayView()
                }

                if shouldShowInactivePrivacyShield {
                    Color.black
                        .ignoresSafeArea()
                        .overlay {
                            if !appLock.appSwitchBlackShield {
                                Image(systemName: "lock.shield.fill")
                                    .font(.system(size: 56))
                                    .foregroundStyle(.blue)
                            }
                        }
                }
            }
            .preferredColorScheme(effectiveRootColorScheme)
            .sheet(isPresented: $showInitialSyncFolderPrompt) {
                SharedSyncFolderSetupSheet(
                    shelf: .shared,
                    accountEmail: driveSync.connectedEmail
                ) {
                    if driveSync.isConnected && !driveSync.busy {
                        Task {
                            await driveSync.syncWithGoogleDrive(browser: browser, shelf: .shared, isBackground: false)
                        }
                    }
                }
            }
            .onAppear {
                OmyaruBackgroundSyncScheduler.shared.browserRef = browser
                OmyaruBackgroundSyncScheduler.shared.scheduleIfNeeded(
                    enabled: driveSync.backgroundSyncEnabled,
                    isConnected: driveSync.isConnected
                )
                if driveSync.isConnected && sharedFolder.needsInitialFolderSetup && !promptedFolderThisLaunch {
                    promptedFolderThisLaunch = true
                    showInitialSyncFolderPrompt = true
                }
            }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .background:
                    appLock.lockIfNeeded()
                    BookshelfLockManager.shared.onAppBackgrounded()
                    browser.persist()
                    OmyaruSyncLiveActivityController.shared.onAppMovedToBackground(isSyncing: driveSync.busy)
                    if browser.preferences.clearDataOnExit {
                        Task { await browser.clearBrowsingData() }
                    }
                    if driveSync.backgroundSyncEnabled && driveSync.isConnected {
                        OmyaruBackgroundSyncScheduler.shared.scheduleIfNeeded(enabled: true, isConnected: true)
                        if !driveSync.busy {
                            Task {
                                await driveSync.syncWithGoogleDrive(browser: browser, shelf: .shared, isBackground: true)
                            }
                        }
                    }
                case .active:
                    appLock.clearBiometricGrace()
                    OmyaruBackgroundSyncScheduler.shared.browserRef = browser
                    BookshelfLockManager.shared.onAppForegrounded()
                    OmyaruSyncLiveActivityController.shared.onAppMovedToForeground()
                    if driveSync.isConnected && sharedFolder.needsInitialFolderSetup && !promptedFolderThisLaunch {
                        promptedFolderThisLaunch = true
                        showInitialSyncFolderPrompt = true
                    } else if driveSync.autoSyncEnabled && driveSync.isConnected && !driveSync.busy {
                        Task {
                            await driveSync.syncWithGoogleDrive(browser: browser, shelf: .shared, isBackground: false)
                        }
                    }
                default:
                    break
                }
            }
            .onOpenURL { url in
                browser.open(url.absoluteString)
            }
        }
    }
}

// MARK: - Core Models (100% Android v0.15.18 Parity)

struct BrowserProfile: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var icon: String = "person.fill"
    var colorHex: String = "#0A84FF"
}

struct BrowserGroup: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var profileID: UUID
    var name: String
}

struct BrowserTab: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String = "새 탭"
    var url: String = "about:blank"
    var profileID: UUID
    var groupID: UUID
    var isPrivate: Bool = false
    var isDesktopMode: Bool = false
    var pageZoom: Double = 1.0
    var isPinned: Bool = false
    var openerTabID: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, url, profileID, groupID, isPrivate, isDesktopMode, pageZoom, isPinned, openerTabID
    }

    init(
        id: UUID = UUID(),
        title: String = "새 탭",
        url: String = "about:blank",
        profileID: UUID,
        groupID: UUID,
        isPrivate: Bool = false,
        isDesktopMode: Bool = false,
        pageZoom: Double = 1.0,
        isPinned: Bool = false,
        openerTabID: UUID? = nil
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.profileID = profileID
        self.groupID = groupID
        self.isPrivate = isPrivate
        self.isDesktopMode = isDesktopMode
        self.pageZoom = pageZoom
        self.isPinned = isPinned
        self.openerTabID = openerTabID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "새 탭"
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? "about:blank"
        profileID = try c.decode(UUID.self, forKey: .profileID)
        groupID = try c.decode(UUID.self, forKey: .groupID)
        isPrivate = try c.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        isDesktopMode = try c.decodeIfPresent(Bool.self, forKey: .isDesktopMode) ?? false
        pageZoom = try c.decodeIfPresent(Double.self, forKey: .pageZoom) ?? 1.0
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        openerTabID = try c.decodeIfPresent(UUID.self, forKey: .openerTabID)
    }
}

struct BookmarkFolder: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var name: String
    var parentID: String? = nil
}

struct BrowserBookmark: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String
    var folderID: String? = nil
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String
    var visitedAtEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
}

struct PendingDownloadPrompt: Identifiable {
    let id = UUID()
    let suggestedFilename: String
    let mimeType: String
    let isImage: Bool
    let tempFileURL: URL
}

struct UrlSuggestionRecord: Codable, Hashable {
    var url: String
    var title: String
    var visits: Int
    var lastVisit: Double
}

struct WebContextElement: Identifiable {
    enum Kind: String {
        case image
        case video
        case link
    }
    let id = UUID()
    let kind: Kind
    let mediaURL: String?
    let linkURL: String?
    let title: String
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: BrowserModel?
    init(owner: BrowserModel) {
        self.owner = owner
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let name = message.name
        let body = message.body
        let wv = message.webView
        Task { @MainActor [weak owner, weak wv] in
            owner?.handleScriptMessage(name: name, body: body, webView: wv)
        }
    }
}

// MARK: - Settings Enums (Exact Android BrowserSettings.kt Parity)

enum SearchEngineChoice: String, CaseIterable, Codable, Identifiable {
    case google = "Google"
    case duckduckgo = "DuckDuckGo"
    case brave = "Brave Search"
    case startpage = "Startpage"
    case naver = "Naver"
    case bing = "Bing"
    case custom = "사용자 지정"

    var id: String { rawValue }

    func searchURL(for query: String, customTemplate: String) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch self {
        case .google: return URL(string: "https://www.google.com/search?q=\(encoded)")
        case .duckduckgo: return URL(string: "https://duckduckgo.com/?q=\(encoded)")
        case .brave: return URL(string: "https://search.brave.com/search?q=\(encoded)")
        case .startpage: return URL(string: "https://www.startpage.com/sp/search?query=\(encoded)")
        case .naver: return URL(string: "https://search.naver.com/search.naver?query=\(encoded)")
        case .bing: return URL(string: "https://www.bing.com/search?q=\(encoded)")
        case .custom:
            let tpl = customTemplate.contains("%s") ? customTemplate : "https://duckduckgo.com/?q=%s"
            return URL(string: tpl.replacingOccurrences(of: "%s", with: encoded))
        }
    }
}

enum TrackingProtectionLevel: String, CaseIterable, Codable, Identifiable {
    case off = "끄기"
    case standard = "표준"
    case strict = "엄격"
    var id: String { rawValue }
}

enum CookiePolicyLevel: String, CaseIterable, Codable, Identifiable {
    case isolateCrossSite = "교차 사이트 쿠키 격리"
    case firstPartyOnly = "자사 쿠키만 허용"
    case blockAll = "모든 쿠키 차단"
    var id: String { rawValue }
}

enum PageColorSchemeChoice: String, CaseIterable, Codable, Identifiable {
    case system = "시스템 설정"
    case light = "라이트 모드"
    case dark = "다크 모드"
    var id: String { rawValue }

    var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var resolvedSheetColorScheme: ColorScheme {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system:
            return UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light
        }
    }
}

enum AddressBarPositionChoice: String, CaseIterable, Codable, Identifiable {
    case bottom = "하단"
    case top = "상단"
    var id: String { rawValue }
}

enum TabAspectRatioChoice: String, CaseIterable, Codable, Identifiable {
    case square = "1:1"
    case portrait = "3:4"
    case wide = "16:9"
    var id: String { rawValue }

    var heightRatio: CGFloat {
        switch self {
        case .square: return 1.0
        case .portrait: return 4.0 / 3.0
        case .wide: return 9.0 / 16.0
        }
    }
}

/// Exact 20-item parity with Android `ToolbarShortcuts.kt`!
enum ToolbarShortcutAction: String, CaseIterable, Codable, Identifiable {
    case back = "back"
    case forward = "forward"
    case home = "home"
    case newTab = "new_tab"
    case tabs = "tabs"
    case menu = "menu"
    case findInPage = "find"
    case contentBlocking = "blocking"
    case desktopSite = "desktop"
    case extensions = "extensions"
    case capture = "capture"
    case watermark = "watermark"
    case bookshelf = "bookshelf"
    case vpn = "vpn"
    case history = "history"
    case bookmarks = "bookmarks"
    case share = "share"
    case copyAddress = "copy"
    case reopenClosedTab = "restore"
    case closeAllTabs = "close_all"
    case settings = "settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .back: return "뒤로"
        case .forward: return "앞으로"
        case .home: return "홈"
        case .newTab: return "새 탭"
        case .tabs: return "탭 목록"
        case .menu: return "메뉴"
        case .findInPage: return "페이지에서 찾기"
        case .contentBlocking: return "콘텐츠 차단"
        case .desktopSite: return "데스크톱 사이트"
        case .extensions: return "확장 프로그램"
        case .capture: return "화면 캡처"
        case .watermark: return "워터마크 삭제"
        case .bookshelf: return "책장"
        case .vpn: return "VPN · 보안 DNS"
        case .history: return "방문 기록"
        case .bookmarks: return "북마크"
        case .share: return "공유"
        case .copyAddress: return "주소 복사"
        case .reopenClosedTab: return "닫은 탭 복원"
        case .closeAllTabs: return "모든 탭 닫기"
        case .settings: return "설정"
        }
    }

    var systemImage: String {
        switch self {
        case .back: return "chevron.left"
        case .forward: return "chevron.right"
        case .home: return "house"
        case .newTab: return "plus"
        case .tabs: return "square.on.square"
        case .menu: return "ellipsis.circle"
        case .findInPage: return "magnifyingglass"
        case .contentBlocking: return "shield.lefthalf.filled"
        case .desktopSite: return "desktopcomputer"
        case .extensions: return "puzzlepiece.extension"
        case .capture: return "viewfinder"
        case .watermark: return "wand.and.stars"
        case .bookshelf: return "books.vertical"
        case .vpn: return "network.badge.shield.half.filled"
        case .history: return "clock"
        case .bookmarks: return "book"
        case .share: return "square.and.arrow.up"
        case .copyAddress: return "doc.on.doc"
        case .reopenClosedTab: return "arrow.uturn.backward"
        case .closeAllTabs: return "xmark.square"
        case .settings: return "gearshape"
        }
    }

    static let defaultOrder: [ToolbarShortcutAction] = [.back, .forward, .home, .capture, .bookshelf, .tabs, .menu]
}

/// Customizable items shown in the URL-bar left button ("페이지 도구") popover!
enum PageToolsMenuItem: String, CaseIterable, Codable, Identifiable, Hashable {
    case zoomControls = "zoomControls"
    case bookmarkEdit = "bookmarkEdit"
    case findInPage = "findInPage"
    case contentBlocking = "contentBlocking"
    case desktopSite = "desktopSite"
    case capture = "capture"
    case watermark = "watermark"
    case mediaPiP = "mediaPiP"
    case imagePreloader = "imagePreloader"
    case userScripts = "userScripts"
    case extensions = "extensions"
    case bookshelf = "bookshelf"
    case bookmarks = "bookmarks"
    case history = "history"
    case downloads = "downloads"
    case copyAddress = "copyAddress"
    case share = "share"
    case duplicateTab = "duplicateTab"
    case newTab = "newTab"
    case reopenClosedTab = "reopenClosedTab"
    case vpn = "vpn"
    case driveSync = "driveSync"
    case settings = "settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zoomControls: return "페이지 배율 조절 (- / % / +)"
        case .bookmarkEdit: return "북마크 추가 · 편집"
        case .findInPage: return "페이지에서 찾기"
        case .contentBlocking: return "콘텐츠 차단기 켜기/끄기"
        case .desktopSite: return "데스크톱 / 모바일 사이트"
        case .capture: return "실시간 영역 캡처"
        case .watermark: return "워터마크 제거"
        case .mediaPiP: return "미디어 PiP · 건너뛰기 바"
        case .imagePreloader: return "이미지 고속 선로딩"
        case .userScripts: return "유저스크립트 빠른 토글"
        case .extensions: return "확장 프로그램 설정"
        case .bookshelf: return "책장 열기"
        case .bookmarks: return "북마크 목록"
        case .history: return "방문 기록"
        case .downloads: return "다운로드"
        case .copyAddress: return "주소 복사"
        case .share: return "공유"
        case .duplicateTab: return "현재 탭 복제"
        case .newTab: return "새 탭"
        case .reopenClosedTab: return "닫은 탭 다시 열기"
        case .vpn: return "VPN · 보안 DNS"
        case .driveSync: return "Google Drive 동기화"
        case .settings: return "설정"
        }
    }

    var systemImage: String {
        switch self {
        case .zoomControls: return "textformat.size"
        case .bookmarkEdit: return "bookmark"
        case .findInPage: return "doc.text.magnifyingglass"
        case .contentBlocking: return "shield.lefthalf.filled"
        case .desktopSite: return "desktopcomputer"
        case .capture: return "viewfinder"
        case .watermark: return "wand.and.stars"
        case .mediaPiP: return "pip.enter"
        case .imagePreloader: return "bolt.fill"
        case .userScripts: return "puzzlepiece.extension.fill"
        case .extensions: return "puzzlepiece.extension"
        case .bookshelf: return "books.vertical"
        case .bookmarks: return "book"
        case .history: return "clock"
        case .downloads: return "arrow.down.circle"
        case .copyAddress: return "doc.on.doc"
        case .share: return "square.and.arrow.up"
        case .duplicateTab: return "plus.square.on.square"
        case .newTab: return "plus.square"
        case .reopenClosedTab: return "arrow.uturn.backward"
        case .vpn: return "network.badge.shield.half.filled"
        case .driveSync: return "arrow.triangle.2.circlepath.icloud"
        case .settings: return "gearshape"
        }
    }

    static let defaultOrder: [PageToolsMenuItem] = [
        .zoomControls,
        .bookmarkEdit,
        .findInPage,
        .contentBlocking,
        .desktopSite,
        .capture,
        .watermark,
        .mediaPiP,
        .imagePreloader,
        .userScripts,
        .extensions
    ]
}

struct BrowserPreferences: Codable, Equatable {
    // General
    var searchEngine: SearchEngineChoice = .google
    var customSearchTemplate: String = "https://duckduckgo.com/?q=%s"
    var homePage: String = "about:blank"
    var pipSeekSeconds: Int = 10

    // Appearance
    var pageColorScheme: PageColorSchemeChoice = .dark
    var liquidGlassUi: Bool = false
    var addressBarPosition: AddressBarPositionChoice = .bottom
    var hideToolbarOnScroll: Bool = true
    var expandToolbarOnScrollUp: Bool = true
    var captureSideMargins: Bool = true
    var fontScale: Double = 1.0
    var compactToolbar: Bool = false
    var toolbarShortcuts: [ToolbarShortcutAction] = ToolbarShortcutAction.defaultOrder
    var pageToolsItems: [PageToolsMenuItem] = PageToolsMenuItem.defaultOrder

    // Tabs
    var tabThumbnailAspectRatio: TabAspectRatioChoice = .portrait
    var tabGridColumns: Int = 2
    var tabsStartFromBottom: Bool = true
    var showKeyboardOnNewTab: Bool = false
    var keepKeyboardAcrossTabSwitch: Bool = false
    var restoreTabs: Bool = true
    var openLinksInNewTab: Bool = true
    var showTabThumbnails: Bool = true

    // Privacy & Security
    var trackingProtection: TrackingProtectionLevel = .standard
    var cookiePolicy: CookiePolicyLevel = .isolateCrossSite
    var globalPrivacyControl: Bool = true
    var automaticHTTPS: Bool = true
    var clearDataOnExit: Bool = false
    var blockPopups: Bool = true
    var contentBlockingExceptions: [String] = []

    // Advanced & Extensions
    var showFullURL: Bool = true
    var backgroundAudio: Bool = true
    var javaScriptEnabled: Bool = true
    var desktopModeDefault: Bool = false
    var watermarkRemoverUrl: String = ""
    var enableImagePreloader: Bool = true
    var hideCookieNotices: Bool = true
    var unlockCopyAndContextMenu: Bool = true
    var enableMediaPiPHelper: Bool = true
    var forceWebDarkMode: Bool = false

    // DNS & Proxy
    var dnsPreset: DnsProviderPreset = .system
    var customDoHURL: String = "https://cloudflare-dns.com/dns-query"
    var proxyEnabled: Bool = false
    var proxyIsSOCKS5: Bool = true
    var proxyHost: String = "127.0.0.1"
    var proxyPort: Int = 1080

    enum CodingKeys: String, CodingKey {
        case searchEngine, customSearchTemplate, homePage, pipSeekSeconds
        case pageColorScheme, liquidGlassUi, addressBarPosition, hideToolbarOnScroll
        case expandToolbarOnScrollUp, captureSideMargins, fontScale, compactToolbar
        case toolbarShortcuts, pageToolsItems
        case tabThumbnailAspectRatio, tabGridColumns, tabsStartFromBottom
        case showKeyboardOnNewTab, keepKeyboardAcrossTabSwitch, restoreTabs
        case openLinksInNewTab, showTabThumbnails
        case trackingProtection, cookiePolicy, globalPrivacyControl, automaticHTTPS
        case clearDataOnExit, blockPopups, contentBlockingExceptions
        case showFullURL, backgroundAudio, javaScriptEnabled, desktopModeDefault
        case watermarkRemoverUrl, enableImagePreloader, hideCookieNotices
        case unlockCopyAndContextMenu, enableMediaPiPHelper, forceWebDarkMode
        case dnsPreset, customDoHURL, proxyEnabled, proxyIsSOCKS5, proxyHost, proxyPort
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        searchEngine = try c.decodeIfPresent(SearchEngineChoice.self, forKey: .searchEngine) ?? .google
        customSearchTemplate = try c.decodeIfPresent(String.self, forKey: .customSearchTemplate) ?? "https://duckduckgo.com/?q=%s"
        homePage = try c.decodeIfPresent(String.self, forKey: .homePage) ?? "about:blank"
        pipSeekSeconds = try c.decodeIfPresent(Int.self, forKey: .pipSeekSeconds) ?? 10

        pageColorScheme = try c.decodeIfPresent(PageColorSchemeChoice.self, forKey: .pageColorScheme) ?? .dark
        liquidGlassUi = try c.decodeIfPresent(Bool.self, forKey: .liquidGlassUi) ?? false
        addressBarPosition = try c.decodeIfPresent(AddressBarPositionChoice.self, forKey: .addressBarPosition) ?? .bottom
        hideToolbarOnScroll = try c.decodeIfPresent(Bool.self, forKey: .hideToolbarOnScroll) ?? true
        expandToolbarOnScrollUp = try c.decodeIfPresent(Bool.self, forKey: .expandToolbarOnScrollUp) ?? true
        captureSideMargins = try c.decodeIfPresent(Bool.self, forKey: .captureSideMargins) ?? true
        fontScale = try c.decodeIfPresent(Double.self, forKey: .fontScale) ?? 1.0
        compactToolbar = try c.decodeIfPresent(Bool.self, forKey: .compactToolbar) ?? false
        toolbarShortcuts = try c.decodeIfPresent([ToolbarShortcutAction].self, forKey: .toolbarShortcuts) ?? ToolbarShortcutAction.defaultOrder
        pageToolsItems = try c.decodeIfPresent([PageToolsMenuItem].self, forKey: .pageToolsItems) ?? PageToolsMenuItem.defaultOrder

        tabThumbnailAspectRatio = try c.decodeIfPresent(TabAspectRatioChoice.self, forKey: .tabThumbnailAspectRatio) ?? .portrait
        tabGridColumns = try c.decodeIfPresent(Int.self, forKey: .tabGridColumns) ?? 2
        tabsStartFromBottom = try c.decodeIfPresent(Bool.self, forKey: .tabsStartFromBottom) ?? true
        showKeyboardOnNewTab = try c.decodeIfPresent(Bool.self, forKey: .showKeyboardOnNewTab) ?? false
        keepKeyboardAcrossTabSwitch = try c.decodeIfPresent(Bool.self, forKey: .keepKeyboardAcrossTabSwitch) ?? false
        restoreTabs = try c.decodeIfPresent(Bool.self, forKey: .restoreTabs) ?? true
        openLinksInNewTab = try c.decodeIfPresent(Bool.self, forKey: .openLinksInNewTab) ?? true
        showTabThumbnails = try c.decodeIfPresent(Bool.self, forKey: .showTabThumbnails) ?? true

        trackingProtection = try c.decodeIfPresent(TrackingProtectionLevel.self, forKey: .trackingProtection) ?? .standard
        cookiePolicy = try c.decodeIfPresent(CookiePolicyLevel.self, forKey: .cookiePolicy) ?? .isolateCrossSite
        globalPrivacyControl = try c.decodeIfPresent(Bool.self, forKey: .globalPrivacyControl) ?? true
        automaticHTTPS = try c.decodeIfPresent(Bool.self, forKey: .automaticHTTPS) ?? true
        clearDataOnExit = try c.decodeIfPresent(Bool.self, forKey: .clearDataOnExit) ?? false
        blockPopups = try c.decodeIfPresent(Bool.self, forKey: .blockPopups) ?? true
        contentBlockingExceptions = try c.decodeIfPresent([String].self, forKey: .contentBlockingExceptions) ?? []

        showFullURL = try c.decodeIfPresent(Bool.self, forKey: .showFullURL) ?? true
        backgroundAudio = try c.decodeIfPresent(Bool.self, forKey: .backgroundAudio) ?? true
        javaScriptEnabled = try c.decodeIfPresent(Bool.self, forKey: .javaScriptEnabled) ?? true
        desktopModeDefault = try c.decodeIfPresent(Bool.self, forKey: .desktopModeDefault) ?? false
        watermarkRemoverUrl = try c.decodeIfPresent(String.self, forKey: .watermarkRemoverUrl) ?? ""
        enableImagePreloader = try c.decodeIfPresent(Bool.self, forKey: .enableImagePreloader) ?? true
        hideCookieNotices = try c.decodeIfPresent(Bool.self, forKey: .hideCookieNotices) ?? true
        unlockCopyAndContextMenu = try c.decodeIfPresent(Bool.self, forKey: .unlockCopyAndContextMenu) ?? true
        enableMediaPiPHelper = try c.decodeIfPresent(Bool.self, forKey: .enableMediaPiPHelper) ?? true
        forceWebDarkMode = try c.decodeIfPresent(Bool.self, forKey: .forceWebDarkMode) ?? false

        dnsPreset = try c.decodeIfPresent(DnsProviderPreset.self, forKey: .dnsPreset) ?? .system
        customDoHURL = try c.decodeIfPresent(String.self, forKey: .customDoHURL) ?? "https://cloudflare-dns.com/dns-query"
        proxyEnabled = try c.decodeIfPresent(Bool.self, forKey: .proxyEnabled) ?? false
        proxyIsSOCKS5 = try c.decodeIfPresent(Bool.self, forKey: .proxyIsSOCKS5) ?? true
        proxyHost = try c.decodeIfPresent(String.self, forKey: .proxyHost) ?? "127.0.0.1"
        proxyPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort) ?? 1080
    }
}

// MARK: - Main Browser ViewModel & WebKit Controller

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    static let privateGroupID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let defaultProfileID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
    static let defaultGroupID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    static let localTabGroupName = "로컬 탭"
    static var localDeviceSymbol: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }
    static let appVersionName = "1.0.10"
    static let appBuildNumber = 124

    var isApplyingRemoteSync: Bool = false
    var isAddressFocused: Bool = false
    private static let interactionStateMagic: [UInt8] = [0x4F, 0x4D, 0x59, 0x53] // "OMYS"
    private static let maxInteractionStateBytes = 4 * 1024 * 1024
    private let interactionStateQueue = DispatchQueue(label: "cuttan.omyaru.interactionState", qos: .utility)

    @Published var profiles: [BrowserProfile]
    @Published var groups: [BrowserGroup]
    @Published var tabs: [BrowserTab]
    @Published var closedTabs: [BrowserTab] = []
    @Published var activeProfileID: UUID
    @Published var activeGroupID: UUID
    @Published var activeID: UUID
    @Published var bookmarkFolders: [BookmarkFolder]
    @Published var bookmarks: [BrowserBookmark]
    @Published var history: [HistoryEntry]
    @Published var userScripts: [UserScriptExtension]
    @Published var wireGuardProfiles: [WireGuardProfile]
    @Published var preferences: BrowserPreferences
    @Published var downloads: [URL] = []
    @Published var pendingDownload: PendingDownloadPrompt? = nil
    @Published var tabSnapshots: [UUID: UIImage] = [:]
    @Published var tabTopColors: [UUID: UIColor] = [:]
    @Published var tabBottomColors: [UUID: UIColor] = [:]
    @Published var tabFixedTopHeaderColors: [UUID: UIColor] = [:]
    @Published var committedTabIDs: Set<UUID> = []
    @Published var isAtTopOfPage: Bool = true
    @Published var isDarkChromeOverlayActive: Bool = false
    @Published var blockedTrackerCount: Int = 0
    @Published var estimatedProgress: Double = 0.0
    @Published var isLoading: Bool = false
    @Published var isChromeCollapsed: Bool = false
    @Published var chromeCollapseProgress: CGFloat = 0.0
    @Published var failedLoadURL: String? = nil
    @Published var failedLoadMessage: String? = nil
    @Published var scrollFraction: Double = 0.0
    @Published var scrollViewportRatio: Double = 1.0
    @Published var isScrollable: Bool = false
    @Published var lastScrollActivity: Date = .distantPast
    @Published var activeContextElement: WebContextElement? = nil
    @Published var findQuery: String = ""
    @Published var findMatchCount: Int = 0
    @Published var findCurrentIndex: Int = 0
    @Published var status: String = "" {
        didSet {
            guard !status.isEmpty else { return }
            statusDismissTask?.cancel()
            statusDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_800_000_000)
                guard !Task.isCancelled else { return }
                self?.status = ""
            }
        }
    }

    private var webViews: [UUID: WKWebView] = [:]
    private var loadedTabIDs: Set<UUID> = []
    private var proxyNormalDataStore: WKWebsiteDataStore? = nil
    private var proxyPrivateDataStore: WKWebsiteDataStore? = nil
    private var appliedProxySignature: String = ""
    private var lastActiveTabByGroup: [UUID: UUID] = [:]
    private var pullRefreshStartedAt: [UUID: Date] = [:]
    var tabCardThumbRects: [UUID: CGRect] = [:]
    var tabCardIsHeroMap: [UUID: Bool] = [:]
    var savedTabOverviewScrollY: [UUID: CGFloat] = [:]
    private var compiledContentRuleList: WKContentRuleList? = nil
    private var lastScrollOffsetY: CGFloat = 0
    private var toolbarScrollAccumulator: CGFloat = 0
    private var chromeSpringPos: CGFloat = 0.0
    private var chromeSpringTarget: CGFloat = 0.0
    private var chromeSpringVelocity: CGFloat = 0.0
    private var chromeSpringDisplayLink: CADisplayLink? = nil
    private var chromeSpringLastTimestamp: CFTimeInterval = 0
    private var chromeSpringElapsed: CFTimeInterval = 0
    private var isChromeSpringCommitting: Bool = false
    private var isChromeSpringTracking: Bool = false
    private var ignoreScrollForCurrentDrag: Bool = false
    private var visitRecordsByProfile: [UUID: [UrlSuggestionRecord]] = [:]
    private var activeDownloadTempInfo: (url: URL, suggestedName: String, mimeType: String)? = nil
    private var statusDismissTask: Task<Void, Never>? = nil

    private static let stateKey = "omyaru.ios.browser.v3"
    private static let prefsKey = "omyaru.ios.preferences.v3"
    private static let visitsKey = "omyaru.ios.url_suggestions.v1"
    private static let snapshotsVersionKey = "omyaru.ios.snapshots.version"
    private static let currentSnapshotsVersion = 3

    private struct PersistedState: Codable {
        var profiles: [BrowserProfile]
        var groups: [BrowserGroup]
        var tabs: [BrowserTab]
        var activeProfileID: UUID
        var activeGroupID: UUID
        var activeID: UUID
        var bookmarkFolders: [BookmarkFolder]
        var bookmarks: [BrowserBookmark]
        var history: [HistoryEntry]
        var userScripts: [UserScriptExtension]
        var wireGuardProfiles: [WireGuardProfile]
        var blockedTrackerCount: Int
        var lastActiveTabByGroup: [String: String]? = nil
    }

    override init() {
        let defaultProfile = BrowserProfile(id: Self.defaultProfileID, name: "개인", icon: "person.fill", colorHex: "#0A84FF")
        let defaultGroup = BrowserGroup(id: Self.defaultGroupID, profileID: Self.defaultProfileID, name: Self.localTabGroupName)
        let defaultBookmarks: [BrowserBookmark] = [
            BrowserBookmark(title: "DuckDuckGo", url: "https://duckduckgo.com"),
            BrowserBookmark(title: "네이버", url: "https://www.naver.com"),
            BrowserBookmark(title: "Google", url: "https://www.google.com"),
            BrowserBookmark(title: "YouTube", url: "https://m.youtube.com"),
            BrowserBookmark(title: "GitHub", url: "https://github.com"),
            BrowserBookmark(title: "나무위키", url: "https://namu.wiki")
        ]

        let savedPrefs = UserDefaults.standard.data(forKey: Self.prefsKey)
            .flatMap { try? JSONDecoder().decode(BrowserPreferences.self, from: $0) } ?? BrowserPreferences()
        preferences = savedPrefs

        if let data = UserDefaults.standard.data(forKey: Self.stateKey),
           let saved = try? JSONDecoder().decode(PersistedState.self, from: data) {
            let resolvedProfiles = saved.profiles.isEmpty ? [defaultProfile] : saved.profiles
            let rawGroups = saved.groups.isEmpty ? [defaultGroup] : saved.groups
            let resolvedGroups = rawGroups.map { g in
                (g.id == Self.defaultGroupID || g.name == "기본")
                    ? BrowserGroup(id: g.id, profileID: g.profileID, name: Self.localTabGroupName)
                    : g
            }
            let regularTabs = savedPrefs.restoreTabs ? saved.tabs.filter { !$0.isPrivate } : []
            let initialTab = BrowserTab(profileID: resolvedProfiles[0].id, groupID: resolvedGroups[0].id)
            let resolvedTabs = regularTabs.isEmpty ? [initialTab] : regularTabs
            profiles = resolvedProfiles
            groups = resolvedGroups
            tabs = resolvedTabs
            activeProfileID = resolvedProfiles.contains(where: { $0.id == saved.activeProfileID }) ? saved.activeProfileID : resolvedProfiles[0].id
            activeGroupID = saved.activeGroupID == Self.privateGroupID ? resolvedGroups[0].id : saved.activeGroupID
            activeID = resolvedTabs.contains(where: { $0.id == saved.activeID }) ? saved.activeID : resolvedTabs[0].id
            bookmarkFolders = saved.bookmarkFolders
            bookmarks = saved.bookmarks.isEmpty ? defaultBookmarks : saved.bookmarks
            history = saved.history
            userScripts = saved.userScripts
            wireGuardProfiles = saved.wireGuardProfiles
            blockedTrackerCount = saved.blockedTrackerCount
            if let savedLastMap = saved.lastActiveTabByGroup {
                var parsed: [UUID: UUID] = [:]
                for (gk, tv) in savedLastMap {
                    if let g = UUID(uuidString: gk), let t = UUID(uuidString: tv) {
                        parsed[g] = t
                    }
                }
                lastActiveTabByGroup = parsed
            }
        } else {
            let initialTab = BrowserTab(profileID: Self.defaultProfileID, groupID: Self.defaultGroupID)
            profiles = [defaultProfile]
            groups = [defaultGroup]
            tabs = [initialTab]
            activeProfileID = Self.defaultProfileID
            activeGroupID = Self.defaultGroupID
            activeID = initialTab.id
            bookmarkFolders = [BookmarkFolder(name: "즐겨찾기"), BookmarkFolder(name: "읽을거리")]
            bookmarks = defaultBookmarks
            history = []
            userScripts = []
            wireGuardProfiles = []
            blockedTrackerCount = 0
        }
        super.init()
        rememberActiveTab(activeID)
        if let vData = UserDefaults.standard.data(forKey: Self.visitsKey),
           let decodedVisits = try? JSONDecoder().decode([String: [UrlSuggestionRecord]].self, from: vData) {
            var map: [UUID: [UrlSuggestionRecord]] = [:]
            for (k, v) in decodedVisits {
                if let uuid = UUID(uuidString: k) { map[uuid] = v }
            }
            visitRecordsByProfile = map
        }
        configureAudioSession()
        refreshDownloadsList()
        loadPersistedSnapshotsAsync()
        pruneInteractionStates()
        for name in [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleAppLifecycleFlush(_:)),
                name: name,
                object: nil
            )
        }
        compileTrackerBlockerRules()
        WireGuardTunnelManager.shared.onTunnelStateChanged = { [weak self] _ in
            Task { @MainActor in
                await self?.applyNetworkProxyConfiguration(forceRebuild: true)
            }
        }
        if preferences.proxyEnabled {
            Task { @MainActor [weak self] in
                await self?.applyNetworkProxyConfiguration(forceRebuild: false)
            }
        }
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if preferences.backgroundAudio {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        } else {
            try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
        }
    }

    // MARK: - Computed Properties

    var activeTab: BrowserTab? { tabs.first { $0.id == activeID } }
    var activeProfile: BrowserProfile { profiles.first { $0.id == activeProfileID } ?? profiles[0] }
    var currentURL: String { activeTab?.url ?? "about:blank" }
    var currentHost: String { URL(string: currentURL)?.host?.lowercased() ?? "" }
    var isStartPage: Bool { currentURL == "about:blank" || currentURL.isEmpty }
    var activeTabOpenerID: UUID? {
        guard let openerID = activeTab?.openerTabID,
              openerID != activeID,
              tabs.contains(where: { $0.id == openerID }) else { return nil }
        return openerID
    }
    var canGoBackInWebView: Bool { webViews[activeID]?.canGoBack ?? false }
    var canGoBackToOpener: Bool { !canGoBackInWebView && activeTabOpenerID != nil }
    var canGoBack: Bool { canGoBackInWebView || activeTabOpenerID != nil }
    var canGoForward: Bool { webViews[activeID]?.canGoForward ?? false }

    var isCurrentBookmarked: Bool {
        guard !isStartPage else { return false }
        return bookmarks.contains { $0.url.caseInsensitiveCompare(currentURL) == .orderedSame }
    }

    var isContentBlockingDisabledForCurrentHost: Bool {
        let host = currentHost
        guard !host.isEmpty else { return false }
        return preferences.contentBlockingExceptions.contains(host)
    }

    var profileGroups: [BrowserGroup] {
        groups.filter { $0.profileID == activeProfileID }
    }

    var workspaceGroupIDs: [UUID] {
        [Self.privateGroupID] + profileGroups.map(\.id)
    }

    func isLocalDefaultGroup(_ groupID: UUID) -> Bool {
        guard groupID != Self.privateGroupID else { return false }
        if groupID == Self.defaultGroupID { return true }
        if let g = groups.first(where: { $0.id == groupID }) {
            if g.name == Self.localTabGroupName || g.name == "기본" { return true }
            if let firstForProfile = groups.first(where: { $0.profileID == g.profileID }), firstForProfile.id == groupID {
                return true
            }
        }
        return false
    }

    var activeGroupDisplayName: String {
        if activeGroupID == Self.privateGroupID { return "비공개" }
        if isLocalDefaultGroup(activeGroupID) { return Self.localTabGroupName }
        if let g = groups.first(where: { $0.id == activeGroupID }) {
            return g.name
        }
        return Self.localTabGroupName
    }

    private static let twoPartPublicSuffixes: Set<String> = [
        "co.kr", "or.kr", "go.kr", "ac.kr", "ne.kr", "re.kr", "pe.kr",
        "co.jp", "ne.jp", "or.jp", "go.jp", "ac.jp",
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "com.au", "net.au", "org.au",
        "com.cn", "net.cn", "org.cn",
        "com.tw", "com.hk", "com.sg", "com.br", "com.mx",
    ]

    static func shortDisplayDomain(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "about:blank" {
            return ""
        }
        let parsed = URL(string: trimmed)
            ?? (trimmed.contains("://") ? nil : URL(string: "https://\(trimmed)"))
        guard var host = parsed?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty else {
            return trimmed
        }
        for prefix in ["www.", "mobile.", "m."] {
            if host.hasPrefix(prefix) {
                let candidate = String(host.dropFirst(prefix.count))
                if candidate.contains(".") && !twoPartPublicSuffixes.contains(candidate) {
                    host = candidate
                    break
                }
            }
        }
        return host
    }

    var collapsedPillTitle: String {
        let domain = Self.shortDisplayDomain(for: currentURL)
        return domain.isEmpty ? "새 탭" : domain
    }

    var visibleTabs: [BrowserTab] {
        tabs(forGroup: activeGroupID)
    }

    func tabs(forGroup groupID: UUID) -> [BrowserTab] {
        let raw: [BrowserTab]
        if groupID == Self.privateGroupID {
            raw = tabs.filter { $0.isPrivate }
        } else {
            raw = tabs.filter { !$0.isPrivate && $0.profileID == activeProfileID && $0.groupID == groupID }
        }
        let pinned = raw.filter { $0.isPinned }
        let unpinned = raw.filter { !$0.isPinned }
        return pinned + unpinned
    }

    func groupDisplayName(for groupID: UUID) -> String {
        if groupID == Self.privateGroupID {
            return "비공개"
        }
        if isLocalDefaultGroup(groupID) {
            return Self.localTabGroupName
        }
        if let g = groups.first(where: { $0.id == groupID }) {
            return g.name
        }
        return Self.localTabGroupName
    }

    func groupHeaderTitle(for groupID: UUID) -> String? {
        if groupID == Self.privateGroupID { return "비공개" }
        if isLocalDefaultGroup(groupID) { return Self.localTabGroupName }
        return groups.first(where: { $0.id == groupID })?.name
    }

    func togglePinTab(_ tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].isPinned.toggle()
        let pinnedNow = tabs[idx].isPinned
        persist()
        status = pinnedNow ? "탭을 고정했습니다." : "탭 고정을 해제했습니다."
    }

    func bookmarkAllVisibleTabs() {
        let valid = visibleTabs.filter { !$0.url.isEmpty && $0.url != "about:blank" }
        guard !valid.isEmpty else {
            status = "북마크에 추가할 페이지가 없습니다."
            return
        }
        let folderName = groupHeaderTitle(for: activeGroupID) ?? "\(activeProfile.name) 탭"
        let folderID: String
        if let existing = bookmarkFolders.first(where: { $0.name.caseInsensitiveCompare(folderName) == .orderedSame }) {
            folderID = existing.id
        } else {
            let created = BookmarkFolder(name: folderName)
            bookmarkFolders.append(created)
            folderID = created.id
        }
        var added = 0
        for t in valid {
            if !bookmarks.contains(where: { $0.url.caseInsensitiveCompare(t.url) == .orderedSame && $0.folderID == folderID }) {
                bookmarks.append(BrowserBookmark(title: t.title, url: t.url, folderID: folderID))
                added += 1
            }
        }
        persist()
        status = added > 0 ? "'\(folderName)' 폴더에 \(added)개 탭을 북마크했습니다." : "이미 모든 탭이 북마크되어 있습니다."
    }

    var activePageTopUIColor: UIColor? {
        guard !isStartPage else { return nil }
        return tabTopColors[activeID]
    }

    var activePageFixedHeaderUIColor: UIColor? {
        guard !isStartPage else { return nil }
        return tabFixedTopHeaderColors[activeID]
    }

    var activePageHasFixedTopHeader: Bool {
        activePageFixedHeaderUIColor != nil
    }

    var activePageBottomUIColor: UIColor? {
        guard !isStartPage else { return nil }
        return tabBottomColors[activeID] ?? tabTopColors[activeID]
    }

    static func isLightUIColor(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return (0.299 * r + 0.587 * g + 0.114 * b) > 0.62
        }
        var white: CGFloat = 0
        if color.getWhite(&white, alpha: &a) {
            return white > 0.62
        }
        return false
    }

    var activePageTopIsLight: Bool {
        guard let c = activePageFixedHeaderUIColor ?? activePageTopUIColor else { return false }
        return Self.isLightUIColor(c)
    }

    var activePageBottomIsLight: Bool {
        guard let c = activePageBottomUIColor else { return false }
        return Self.isLightUIColor(c)
    }

    func updateScrollEdgeBackgroundColor(for webView: WKWebView, tabID: UUID) {
        let topColor = tabTopColors[tabID]
        let bottomColor = tabBottomColors[tabID] ?? topColor
        let sv = webView.scrollView
        let viewportH = max(1, sv.bounds.height)
        let scrollable = max(0, sv.contentSize.height - viewportH)
        let adjustedY = sv.contentOffset.y + sv.adjustedContentInset.top
        let useBottom = scrollable > 160 && adjustedY > scrollable * 0.55
        let edgeColor = (useBottom ? (bottomColor ?? topColor) : (topColor ?? bottomColor))
            ?? UIColor(red: 0.09, green: 0.075, blue: 0.067, alpha: 1.0)
        if webView.underPageBackgroundColor != edgeColor {
            webView.underPageBackgroundColor = edgeColor
        }
        if webView.backgroundColor != edgeColor {
            webView.backgroundColor = edgeColor
        }
        if sv.backgroundColor != edgeColor {
            sv.backgroundColor = edgeColor
        }
        if let rc = sv.refreshControl, let topC = topColor {
            rc.tintColor = Self.isLightUIColor(topC)
                ? UIColor(white: 0.32, alpha: 0.88)
                : UIColor(white: 0.88, alpha: 0.90)
        }
    }

    @objc private func handlePullToRefresh(_ sender: UIRefreshControl) {
        guard let entry = webViews.first(where: { $0.value.scrollView.refreshControl === sender }) else {
            sender.endRefreshing()
            return
        }
        let tabID = entry.key
        let wv = entry.value
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pullRefreshStartedAt[tabID] = Date()
        if wv.url != nil {
            wv.reload()
        } else if let tab = tabs.first(where: { $0.id == tabID }), tab.url != "about:blank", let url = URL(string: tab.url) {
            wv.load(URLRequest(url: url))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.90) { [weak self, weak sender] in
            guard let self, let sender, sender.isRefreshing else { return }
            self.pullRefreshStartedAt.removeValue(forKey: tabID)
            sender.endRefreshing()
        }
    }

    private func endPullRefreshIfNeeded(for webView: WKWebView, tabID: UUID) {
        guard let rc = webView.scrollView.refreshControl, rc.isRefreshing else { return }
        let started = pullRefreshStartedAt[tabID] ?? Date.distantPast
        let elapsed = Date().timeIntervalSince(started)
        let remaining = max(0.0, 0.36 - elapsed)
        pullRefreshStartedAt.removeValue(forKey: tabID)
        if remaining <= 0.01 {
            rc.endRefreshing()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak rc] in
                rc?.endRefreshing()
            }
        }
    }

    func samplePageEdgeColors(for tabID: UUID, webView: WKWebView) {
        let js = """
        (() => {
          function parseRGB(str) {
            if (!str || str === 'transparent') return null;
            const m = str.match(/rgba?\\(\\s*([\\d.]+)\\s*,\\s*([\\d.]+)\\s*,\\s*([\\d.]+)(?:\\s*,\\s*([\\d.]+))?\\s*\\)/i);
            if (!m) return null;
            const a = m[4] !== undefined ? parseFloat(m[4]) : 1;
            if (a < 0.15) return null;
            return [Math.round(parseFloat(m[1])), Math.round(parseFloat(m[2])), Math.round(parseFloat(m[3]))];
          }
          function sameColor(a, b) {
            return a && b && Math.abs(a[0] - b[0]) <= 3 && Math.abs(a[1] - b[1]) <= 3 && Math.abs(a[2] - b[2]) <= 3;
          }
          function colorAt(x, y) {
            let el = document.elementFromPoint(x, y);
            while (el && el !== document.documentElement) {
              const c = parseRGB(getComputedStyle(el).backgroundColor);
              if (c) return c;
              el = el.parentElement;
            }
            return parseRGB(getComputedStyle(document.body || document.documentElement).backgroundColor)
              || parseRGB(getComputedStyle(document.documentElement).backgroundColor)
              || [255, 255, 255];
          }
          const meta = document.querySelector('meta[name="theme-color"]');
          let topColor = null;
          if (meta && meta.content) {
            const probe = document.createElement('div');
            probe.style.color = meta.content;
            document.documentElement.appendChild(probe);
            topColor = parseRGB(getComputedStyle(probe).color);
            probe.remove();
          }
          const w = Math.max(24, window.innerWidth || 320);
          const h = Math.max(24, window.innerHeight || 600);
          const leftTop = colorAt(8, 4);
          const midTop = colorAt(Math.floor(w * 0.5), 4);
          const rightTop = colorAt(Math.max(8, w - 8), 4);
          const sampledTop = topColor || (sameColor(leftTop, rightTop) ? leftTop : midTop);
          const sampledBottom = colorAt(Math.floor(w * 0.5), Math.max(2, h - 2));
          return { top: sampledTop, bottom: sampledBottom };
        })();
        """
        webView.evaluateJavaScript(js) { [weak self, weak webView] result, _ in
            guard let self, let webView else { return }
            Task { @MainActor in
                var topUI: UIColor? = webView.themeColor
                var bottomUI: UIColor? = nil
                if let dict = result as? [String: Any] {
                    if topUI == nil, let arr = dict["top"] as? [NSNumber], arr.count >= 3 {
                        topUI = UIColor(
                            red: CGFloat(arr[0].doubleValue) / 255.0,
                            green: CGFloat(arr[1].doubleValue) / 255.0,
                            blue: CGFloat(arr[2].doubleValue) / 255.0,
                            alpha: 1.0
                        )
                    }
                    if let arr = dict["bottom"] as? [NSNumber], arr.count >= 3 {
                        bottomUI = UIColor(
                            red: CGFloat(arr[0].doubleValue) / 255.0,
                            green: CGFloat(arr[1].doubleValue) / 255.0,
                            blue: CGFloat(arr[2].doubleValue) / 255.0,
                            alpha: 1.0
                        )
                    }
                }
                let resolvedTop = topUI ?? bottomUI ?? UIColor.white
                let resolvedBottom = bottomUI ?? resolvedTop
                self.tabTopColors[tabID] = resolvedTop
                self.tabBottomColors[tabID] = resolvedBottom
                self.updateScrollEdgeBackgroundColor(for: webView, tabID: tabID)
            }
        }
    }

    func activeWebView() -> WKWebView? {
        guard let tab = activeTab else { return nil }
        return webView(for: tab.id)
    }

    // MARK: - Persistence & Cache Management

    func persist() {
        rememberActiveTab(activeID)
        let regularTabs = tabs.filter { !$0.isPrivate }
        var serializedLastMap: [String: String] = [:]
        for (gid, tid) in lastActiveTabByGroup where gid != Self.privateGroupID {
            if regularTabs.contains(where: { $0.id == tid }) {
                serializedLastMap[gid.uuidString] = tid.uuidString
            }
        }
        let state = PersistedState(
            profiles: profiles,
            groups: groups,
            tabs: regularTabs,
            activeProfileID: activeProfileID,
            activeGroupID: activeGroupID,
            activeID: activeID,
            bookmarkFolders: bookmarkFolders,
            bookmarks: bookmarks,
            history: Array(history.prefix(600)),
            userScripts: userScripts,
            wireGuardProfiles: wireGuardProfiles,
            blockedTrackerCount: blockedTrackerCount,
            lastActiveTabByGroup: serializedLastMap
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.stateKey)
        }
        if !isApplyingRemoteSync {
            DriveSyncManager.shared.scheduleQuickTabSync(browser: self)
        }
    }

    func reconcileWebViewsAfterRemoteSync(previousURLs: [UUID: String]) {
        let liveIDs = Set(tabs.map(\.id))
        for (tid, wv) in webViews where !liveIDs.contains(tid) {
            wv.stopLoading()
            wv.removeFromSuperview()
            webViews.removeValue(forKey: tid)
            loadedTabIDs.remove(tid)
            committedTabIDs.remove(tid)
            pullRefreshStartedAt.removeValue(forKey: tid)
            tabSnapshots.removeValue(forKey: tid)
        }
        for tab in tabs {
            if let prevURL = previousURLs[tab.id], prevURL != tab.url {
                deleteInteractionState(for: tab.id)
                if let wv = webViews[tab.id] {
                    if tab.url == "about:blank" {
                        loadedTabIDs.remove(tab.id)
                        wv.loadHTMLString("", baseURL: nil)
                    } else if let url = URL(string: tab.url) {
                        if tab.id == activeID {
                            loadedTabIDs.insert(tab.id)
                            wv.load(URLRequest(url: url))
                        } else {
                            loadedTabIDs.remove(tab.id)
                        }
                    }
                }
            }
        }
        pruneInteractionStates()
        if let active = activeTab, active.url != "about:blank", !loadedTabIDs.contains(active.id) {
            _ = webView(for: active.id, loadIfNeeded: true)
        }
    }

    func savePreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: Self.prefsKey)
        }
        updateAllWebViewContentInsets()
    }

    func resetAllPreferences() {
        preferences = BrowserPreferences()
        savePreferences()
        applyUserScriptsToAllWebViews()
        status = "모든 설정을 기본값으로 초기화했습니다."
    }

    private static var interactionStatesDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("TabInteractionStates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func interactionStateFileURL(for id: UUID) -> URL {
        interactionStatesDirectoryURL.appendingPathComponent("\(id.uuidString).state")
    }

    func saveInteractionState(for id: UUID, webView: WKWebView? = nil) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if tab.isPrivate {
            deleteInteractionState(for: id)
            return
        }
        guard loadedTabIDs.contains(id), let wv = webView ?? webViews[id] else { return }
        guard wv.backForwardList.currentItem != nil else { return }
        let currentURL = wv.url?.absoluteString ?? tab.url
        if currentURL.isEmpty || currentURL == "about:blank" {
            deleteInteractionState(for: id)
            return
        }
        guard let raw = wv.interactionState as? Data,
              !raw.isEmpty,
              raw.count <= Self.maxInteractionStateBytes else { return }
        let urlData = Data(currentURL.utf8)
        guard urlData.count > 0, urlData.count <= 16_384 else { return }
        var lengthBE = UInt32(urlData.count).bigEndian
        var payload = Data(Self.interactionStateMagic)
        withUnsafeBytes(of: &lengthBE) { payload.append(contentsOf: $0) }
        payload.append(urlData)
        payload.append(raw)
        let fileURL = Self.interactionStateFileURL(for: id)
        interactionStateQueue.async {
            try? payload.write(to: fileURL, options: .atomic)
        }
    }

    func saveAllInteractionStates(synchronous: Bool = false) {
        var urlDrifted = false
        for i in tabs.indices {
            let tab = tabs[i]
            guard !tab.isPrivate, loadedTabIDs.contains(tab.id), let wv = webViews[tab.id] else { continue }
            if let liveURL = wv.url?.absoluteString, !liveURL.isEmpty, liveURL != "about:blank", tab.url != liveURL {
                tabs[i].url = liveURL
                urlDrifted = true
            }
            saveInteractionState(for: tab.id, webView: wv)
        }
        if urlDrifted {
            persist()
        }
        if synchronous {
            interactionStateQueue.sync {}
        }
    }

    private func loadInteractionState(for id: UUID, expectedURL: String) -> Data? {
        guard !expectedURL.isEmpty, expectedURL != "about:blank" else { return nil }
        let fileURL = Self.interactionStateFileURL(for: id)
        let data: Data? = interactionStateQueue.sync {
            try? Data(contentsOf: fileURL)
        }
        guard let data, data.count > 8 else { return nil }
        guard Array(data[0..<4]) == Self.interactionStateMagic else {
            deleteInteractionState(for: id)
            return nil
        }
        let urlLen = (Int(data[4]) << 24) | (Int(data[5]) << 16) | (Int(data[6]) << 8) | Int(data[7])
        guard urlLen > 0, 8 + urlLen < data.count else {
            deleteInteractionState(for: id)
            return nil
        }
        let savedURL = String(data: data[8..<(8 + urlLen)], encoding: .utf8)
        guard savedURL == expectedURL else {
            deleteInteractionState(for: id)
            return nil
        }
        return Data(data[(8 + urlLen)...])
    }

    private func deleteInteractionState(for id: UUID) {
        let fileURL = Self.interactionStateFileURL(for: id)
        interactionStateQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func pruneInteractionStates() {
        let validNames = Set(
            tabs.filter { !$0.isPrivate }.map { "\($0.id.uuidString).state" }
            + closedTabs.filter { !$0.isPrivate }.map { "\($0.id.uuidString).state" }
        )
        let dir = Self.interactionStatesDirectoryURL
        interactionStateQueue.async {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for f in files where !validNames.contains(f.lastPathComponent) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    private func loadOrRestoreTab(_ tab: BrowserTab, into view: WKWebView) {
        loadedTabIDs.insert(tab.id)
        if !tab.isPrivate, let stateData = loadInteractionState(for: tab.id, expectedURL: tab.url) {
            view.interactionState = stateData
            if view.backForwardList.currentItem != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.objectWillChange.send()
                }
                return
            }
        }
        if tab.url != "about:blank", let url = URL(string: tab.url) {
            view.load(URLRequest(url: url))
        }
    }

    @objc private func handleAppLifecycleFlush(_ note: Notification) {
        let syncFlush = note.name == UIApplication.didEnterBackgroundNotification ||
            note.name == UIApplication.willTerminateNotification
        saveAllInteractionStates(synchronous: syncFlush)
    }

    private func attachAddressDismissTap(to view: WKWebView) {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleWebViewTapToDismissAddress(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    @objc private func handleWebViewTapToDismissAddress(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, isAddressFocused else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    nonisolated func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private var snapshotsDirectory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TabSnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func clearTabPreviews() {
        tabSnapshots.removeAll()
        if let files = try? FileManager.default.contentsOfDirectory(at: snapshotsDirectory, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
        status = "저장된 모든 탭 미리보기 이미지를 삭제했습니다."
    }

    private func loadPersistedSnapshotsAsync() {
        let dir = snapshotsDirectory
        if UserDefaults.standard.integer(forKey: Self.snapshotsVersionKey) < Self.currentSnapshotsVersion {
            UserDefaults.standard.set(Self.currentSnapshotsVersion, forKey: Self.snapshotsVersionKey)
            if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for f in files { try? FileManager.default.removeItem(at: f) }
            }
            return
        }
        let ids = tabs.map(\.id)
        Task.detached(priority: .utility) {
            var loaded: [UUID: UIImage] = [:]
            for id in ids {
                let path = dir.appendingPathComponent("\(id.uuidString).jpg").path
                if let img = UIImage(contentsOfFile: path) {
                    loaded[id] = img
                }
            }
            await MainActor.run { [loaded] in
                for (k, v) in loaded where self.tabSnapshots[k] == nil {
                    self.tabSnapshots[k] = v
                }
            }
        }
    }

    func captureSnapshot(for id: UUID, completion: (() -> Void)? = nil) {
        guard preferences.showTabThumbnails, let view = webViews[id],
              let tab = tabs.first(where: { $0.id == id }), tab.url != "about:blank",
              !view.isHidden, view.window != nil, view.alpha > 0.01,
              view.bounds.width > 10, view.bounds.height > 10 else {
            completion?()
            return
        }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(min(UIScreen.main.bounds.width * 1.6, 600)))
        let svTop = view.scrollView.adjustedContentInset.top
        let cropTop = svTop > 4 ? svTop : view.safeAreaInsets.top
        if cropTop > 4 && view.bounds.height > cropTop + 120 {
            config.rect = CGRect(x: 0, y: cropTop, width: view.bounds.width, height: view.bounds.height - cropTop)
        }
        view.takeSnapshot(with: config) { [weak self, weak view] image, _ in
            defer { completion?() }
            guard let self, let image, let view, !view.isHidden else { return }
            self.tabSnapshots[id] = image
            if !tab.isPrivate, let jpg = image.jpegData(compressionQuality: 0.78) {
                let target = self.snapshotsDirectory.appendingPathComponent("\(id.uuidString).jpg")
                Task.detached(priority: .background) {
                    try? jpg.write(to: target, options: .atomic)
                }
            }
        }
    }

    // MARK: - Per-Site Content Blocking Toggle (Android PageToolsDialog Parity!)

    func toggleContentBlockingForCurrentHost() {
        let host = currentHost
        guard !host.isEmpty else { return }
        if let idx = preferences.contentBlockingExceptions.firstIndex(of: host) {
            preferences.contentBlockingExceptions.remove(at: idx)
            status = "\(host) 콘텐츠 차단을 다시 켰습니다."
        } else {
            preferences.contentBlockingExceptions.append(host)
            status = "\(host) 사이트에서 콘텐츠 차단을 껐습니다."
        }
        savePreferences()
        applyUserScriptsToAllWebViews()
        webViews[activeID]?.reload()
    }

    func clearContentBlockingExceptions() {
        preferences.contentBlockingExceptions.removeAll()
        savePreferences()
        applyUserScriptsToAllWebViews()
        status = "모든 사이트별 콘텐츠 차단 예외를 초기화했습니다."
    }

    // MARK: - WebKit Engine (Lazy Restore, Image Preloader, GPC, Scroll Toolbar Hide/Show)

    private func resolvedWebsiteDataStore(isPrivate: Bool) -> WKWebsiteDataStore {
        if #available(iOS 17.0, *) {
            if !appliedProxySignature.isEmpty {
                if isPrivate, let s = proxyPrivateDataStore { return s }
                if !isPrivate, let s = proxyNormalDataStore { return s }
            }
        }
        return isPrivate ? .nonPersistent() : .default()
    }

    func applyNetworkProxyConfiguration(forceRebuild: Bool = false) async {
        guard #available(iOS 17.0, *) else { return }
        let wgPort = WireGuardTunnelManager.shared.activePort
        let newSignature: String
        var configs: [ProxyConfiguration] = []

        if wgPort > 0, let nwPort = NWEndpoint.Port(rawValue: wgPort) {
            newSignature = "wg:\(wgPort)"
            var cfg = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: nwPort))
            cfg.allowFailover = false
            configs = [cfg]
        } else if preferences.proxyEnabled {
            let hostStr = preferences.proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !hostStr.isEmpty, preferences.proxyPort > 0, preferences.proxyPort <= 65535,
               let nwPort = NWEndpoint.Port(rawValue: UInt16(preferences.proxyPort)) {
                let ep = NWEndpoint.hostPort(host: NWEndpoint.Host(hostStr), port: nwPort)
                var cfg = preferences.proxyIsSOCKS5
                    ? ProxyConfiguration(socksv5Proxy: ep)
                    : ProxyConfiguration(httpCONNECTProxy: ep)
                cfg.allowFailover = false
                configs = [cfg]
                newSignature = "proxy:\(preferences.proxyIsSOCKS5 ? "s5" : "http"):\(hostStr):\(preferences.proxyPort)"
            } else {
                newSignature = ""
            }
        } else {
            newSignature = ""
        }

        guard forceRebuild || newSignature != appliedProxySignature else { return }

        // Migrate cookies between previous normal store and fresh store so logins stay intact while
        // guaranteeing a brand-new WebKit network process & socket pool (Apple requirement for proxyConfigurations!)
        let oldNormalStore = proxyNormalDataStore ?? WKWebsiteDataStore.default()
        let savedCookies: [HTTPCookie] = await withCheckedContinuation { cont in
            oldNormalStore.httpCookieStore.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }

        appliedProxySignature = newSignature
        if configs.isEmpty {
            proxyNormalDataStore = nil
            proxyPrivateDataStore = nil
            let defaultStore = WKWebsiteDataStore.default()
            defaultStore.proxyConfigurations = []
            for cookie in savedCookies {
                await defaultStore.httpCookieStore.setCookie(cookie)
            }
        } else {
            let freshNormal = WKWebsiteDataStore.nonPersistent()
            freshNormal.proxyConfigurations = configs
            for cookie in savedCookies {
                await freshNormal.httpCookieStore.setCookie(cookie)
            }
            let freshPrivate = WKWebsiteDataStore.nonPersistent()
            freshPrivate.proxyConfigurations = configs
            proxyNormalDataStore = freshNormal
            proxyPrivateDataStore = freshPrivate
        }

        // Recreate WKWebViews cleanly so existing origins immediately route through the new proxy/tunnel!
        let existingIDs = Array(webViews.keys)
        for tid in existingIDs {
            webViews[tid]?.stopLoading()
            webViews[tid]?.navigationDelegate = nil
            webViews[tid]?.uiDelegate = nil
            webViews[tid]?.scrollView.delegate = nil
            webViews[tid]?.removeFromSuperview()
        }
        webViews.removeAll()
        loadedTabIDs.removeAll()
        committedTabIDs.removeAll()
        objectWillChange.send()

        if !isStartPage {
            _ = webView(for: activeID, loadIfNeeded: true)
        }
    }

    func webView(for id: UUID, loadIfNeeded: Bool = true) -> WKWebView {
        if let existing = webViews[id] {
            if loadIfNeeded && !loadedTabIDs.contains(id) {
                if let tab = tabs.first(where: { $0.id == id }) {
                    loadOrRestoreTab(tab, into: existing)
                } else {
                    loadedTabIDs.insert(id)
                }
            }
            return existing
        }

        let tab = tabs.first(where: { $0.id == id })
        let config = WKWebViewConfiguration()
        config.websiteDataStore = resolvedWebsiteDataStore(isPrivate: tab?.isPrivate == true)
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = preferences.javaScriptEnabled
        config.preferences.javaScriptCanOpenWindowsAutomatically = !preferences.blockPopups

        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(owner: self), name: "omyaruContext")
        controller.add(WeakScriptMessageHandler(owner: self), name: "omyaruHeaderState")
        let host = URL(string: tab?.url ?? "")?.host?.lowercased() ?? ""
        let blockingEnabled = preferences.trackingProtection != .off && !preferences.contentBlockingExceptions.contains(host)
        if blockingEnabled, let ruleList = compiledContentRuleList {
            controller.add(ruleList)
        }
        installUserScripts(into: controller, blockingEnabled: blockingEnabled)
        config.userContentController = controller

        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.navigationDelegate = self
        view.uiDelegate = self
        view.scrollView.delegate = self
        attachAddressDismissTap(to: view)
        view.scrollView.showsVerticalScrollIndicator = false
        view.scrollView.contentInsetAdjustmentBehavior = .always
        view.scrollView.bounces = true
        view.scrollView.alwaysBounceVertical = true
        view.isOpaque = true
        let initialBg = tabTopColors[id] ?? tabBottomColors[id] ?? UIColor(red: 0.09, green: 0.075, blue: 0.067, alpha: 1.0)
        view.backgroundColor = initialBg
        view.scrollView.backgroundColor = initialBg
        view.underPageBackgroundColor = initialBg
        let refreshControl = UIRefreshControl()
        refreshControl.tintColor = Self.isLightUIColor(initialBg)
            ? UIColor(white: 0.32, alpha: 0.88)
            : UIColor(white: 0.88, alpha: 0.90)
        refreshControl.addTarget(self, action: #selector(handlePullToRefresh(_:)), for: .valueChanged)
        view.scrollView.refreshControl = refreshControl
        applyContentInsets(to: view)
        if tab?.isDesktopMode == true || preferences.desktopModeDefault {
            view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        }
        let zoom = tab?.pageZoom ?? preferences.fontScale
        if abs(zoom - 1.0) > 0.01 {
            view.pageZoom = CGFloat(zoom)
        }
        webViews[id] = view

        if (loadIfNeeded || id == activeID), let tab {
            loadOrRestoreTab(tab, into: view)
        }
        return view
    }

    private static func applyObscuredContentInsets(_ insets: UIEdgeInsets, to webView: WKWebView) -> Bool {
        // Official iOS 26+ WKWebView.obscuredContentInsets (called dynamically so Xcode 16 / iOS 18 SDK builds cleanly!)
        let sel = NSSelectorFromString("setObscuredContentInsets:")
        guard webView.responds(to: sel), let imp = webView.method(for: sel) else {
            return false
        }
        typealias Setter = @convention(c) (AnyObject, Selector, UIEdgeInsets) -> Void
        let fn = unsafeBitCast(imp, to: Setter.self)
        fn(webView, sel, insets)
        return true
    }

    func applyContentInsets(to webView: WKWebView) {
        let minInsets: UIEdgeInsets
        let maxInsets: UIEdgeInsets
        let activeInsets: UIEdgeInsets
        if preferences.addressBarPosition == .bottom {
            minInsets = UIEdgeInsets(top: 0, left: 0, bottom: 48, right: 0)
            maxInsets = UIEdgeInsets(top: 0, left: 0, bottom: 132, right: 0)
            activeInsets = isChromeCollapsed ? minInsets : maxInsets
        } else {
            minInsets = UIEdgeInsets(top: 52, left: 0, bottom: 0, right: 0)
            maxInsets = UIEdgeInsets(top: 132, left: 0, bottom: 0, right: 0)
            activeInsets = isChromeCollapsed ? minInsets : maxInsets
        }

        webView.setMinimumViewportInset(minInsets, maximumViewportInset: maxInsets)

        if Self.applyObscuredContentInsets(activeInsets, to: webView) {
            // iOS 26+: obscuredContentInsets shifts position:fixed bottom/top site UI cleanly above Omyaru's URL island
            // while keeping full-bleed page scrolling behind it — keep scrollView.contentInset at zero to avoid double padding!
            if webView.scrollView.contentInset != .zero {
                webView.scrollView.contentInset = .zero
            }
            webView.scrollView.verticalScrollIndicatorInsets = activeInsets
        } else {
            // iOS 16–18 fallback (subtract safe area so contentInsetAdjustmentBehavior=.always does not double-count it)
            let safeBot = webView.safeAreaInsets.bottom > 0 ? webView.safeAreaInsets.bottom : 34
            let safeTop = webView.safeAreaInsets.top > 0 ? webView.safeAreaInsets.top : 44
            let fallbackInsets = UIEdgeInsets(
                top: activeInsets.top > 0 ? max(0, activeInsets.top - safeTop) : 0,
                left: 0,
                bottom: activeInsets.bottom > 0 ? max(0, activeInsets.bottom - safeBot) : 0,
                right: 0
            )
            if abs(webView.scrollView.contentInset.bottom - fallbackInsets.bottom) > 1 ||
               abs(webView.scrollView.contentInset.top - fallbackInsets.top) > 1 {
                webView.scrollView.contentInset = fallbackInsets
                webView.scrollView.verticalScrollIndicatorInsets = fallbackInsets
            }
        }
    }

    func updateAllWebViewContentInsets() {
        for view in webViews.values {
            applyContentInsets(to: view)
        }
    }

    func applyUserScriptsToAllWebViews() {
        configureAudioSession()
        for (tid, view) in webViews {
            let tab = tabs.first(where: { $0.id == tid })
            let host = URL(string: tab?.url ?? "")?.host?.lowercased() ?? ""
            let blockingEnabled = preferences.trackingProtection != .off && !preferences.contentBlockingExceptions.contains(host)
            view.configuration.defaultWebpagePreferences.allowsContentJavaScript = preferences.javaScriptEnabled
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = !preferences.blockPopups
            let controller = view.configuration.userContentController
            controller.removeAllUserScripts()
            controller.removeAllContentRuleLists()
            if blockingEnabled, let ruleList = compiledContentRuleList {
                controller.add(ruleList)
            }
            installUserScripts(into: controller, blockingEnabled: blockingEnabled)
            view.pageZoom = CGFloat(tab?.pageZoom ?? preferences.fontScale)
            applyContentInsets(to: view)
        }
    }

    func scrollToFraction(_ fraction: Double) {
        guard let view = webViews[activeID] else { return }
        let sv = view.scrollView
        let viewportH = max(1, sv.bounds.height - sv.adjustedContentInset.top - sv.adjustedContentInset.bottom)
        let maxY = max(0, sv.contentSize.height - viewportH)
        let targetY = -sv.adjustedContentInset.top + CGFloat(min(1, max(0, fraction))) * maxY
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: targetY), animated: false)
        scrollFraction = min(1, max(0, fraction))
        lastScrollActivity = Date()
    }

    private func stopChromeSpring() {
        chromeSpringDisplayLink?.invalidate()
        chromeSpringDisplayLink = nil
        chromeSpringLastTimestamp = 0
        chromeSpringElapsed = 0
    }

    private func startChromeSpringIfNeeded() {
        guard chromeSpringDisplayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepChromeSpring(_:)))
        chromeSpringLastTimestamp = 0
        chromeSpringElapsed = 0
        link.add(to: .main, forMode: .common)
        chromeSpringDisplayLink = link
    }

    private func driveChromeSpring(to target: CGFloat, tracking: Bool, committing: Bool) {
        let clamped = max(0.0, min(1.0, target))
        chromeSpringTarget = clamped
        isChromeSpringTracking = tracking
        if committing {
            isChromeSpringCommitting = true
            chromeSpringElapsed = 0
        }
        if abs(chromeSpringPos - clamped) < 0.003 && abs(chromeSpringVelocity) < 0.03 {
            chromeSpringPos = clamped
            chromeCollapseProgress = clamped
            chromeSpringVelocity = 0
            isChromeSpringCommitting = false
            isChromeSpringTracking = false
            stopChromeSpring()
            return
        }
        startChromeSpringIfNeeded()
    }

    @objc private func stepChromeSpring(_ link: CADisplayLink) {
        let now = link.timestamp
        let rawDt: CGFloat
        if chromeSpringLastTimestamp == 0 {
            rawDt = 1.0 / 60.0
        } else {
            rawDt = CGFloat(now - chromeSpringLastTimestamp)
        }
        chromeSpringLastTimestamp = now
        let dt = min(1.0 / 30.0, max(1.0 / 240.0, rawDt))
        chromeSpringElapsed += CFTimeInterval(dt)

        // Critically-damped fast tracking spring while scrubbing (eliminates 1-frame teleports!),
        // smooth Safari liquid spring on commit / release.
        let omega: CGFloat = isChromeSpringTracking ? 62.0 : 18.0
        let zeta: CGFloat = isChromeSpringTracking ? 1.0 : 0.96
        let k = omega * omega
        let c = 2.0 * zeta * omega

        var x = chromeSpringPos
        var v = chromeSpringVelocity
        let target = chromeSpringTarget
        let subDt = dt * 0.5
        for _ in 0..<2 {
            let accel = k * (target - x) - c * v
            v += accel * subDt
            x += v * subDt
        }
        let clampedX = max(0.0, min(1.0, x))
        if clampedX != x {
            v = 0
        }
        chromeSpringPos = clampedX
        chromeSpringVelocity = v

        let timedOut = !isChromeSpringTracking && chromeSpringElapsed >= 0.65
        if timedOut || (abs(target - clampedX) < 0.004 && abs(v) < 0.04) {
            chromeSpringPos = target
            chromeCollapseProgress = target
            chromeSpringVelocity = 0
            isChromeSpringCommitting = false
            isChromeSpringTracking = false
            stopChromeSpring()
        } else {
            chromeCollapseProgress = clampedX
        }
    }

    func setChromeCollapsed(_ collapsed: Bool, animated: Bool = true, lockCurrentDrag: Bool = false) {
        let target: CGFloat = collapsed ? 1.0 : 0.0
        toolbarScrollAccumulator = 0
        if lockCurrentDrag {
            ignoreScrollForCurrentDrag = true
        }
        let stateChanged = (isChromeCollapsed != collapsed)
        if stateChanged {
            isChromeCollapsed = collapsed
        }
        if animated {
            driveChromeSpring(to: target, tracking: false, committing: true)
        } else {
            stopChromeSpring()
            chromeSpringPos = target
            chromeSpringTarget = target
            chromeSpringVelocity = 0
            isChromeSpringCommitting = false
            isChromeSpringTracking = false
            ignoreScrollForCurrentDrag = false
            chromeCollapseProgress = target
        }
        if stateChanged {
            updateAllWebViewContentInsets()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard let activeWV = webViews[activeID], activeWV.scrollView === scrollView else { return }
        lastScrollOffsetY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        // A brand-new user touch ALWAYS unlocks previous-drag scroll ignore so scrolling down never gets stuck!
        ignoreScrollForCurrentDrag = false
        isChromeSpringCommitting = false
        // Seed accumulator from current visual position so grabbing mid-motion NEVER jumps!
        if !isChromeCollapsed {
            toolbarScrollAccumulator = chromeSpringPos * 80.0
        } else {
            let swell = max(0.0, 1.0 - chromeSpringPos)
            toolbarScrollAccumulator = swell > 0.002 ? -(18.0 + swell * 195.0) : 0
        }
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard let activeWV = webViews[activeID], activeWV.scrollView === scrollView else { return }
        guard preferences.hideToolbarOnScroll else { return }
        if ignoreScrollForCurrentDrag || isChromeSpringCommitting { return }
        let currentY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let targetY = targetContentOffset.pointee.y + scrollView.adjustedContentInset.top
        if !isChromeCollapsed {
            if velocity.y > 0.55 && (toolbarScrollAccumulator >= 10 || (targetY - currentY) >= 48) {
                setChromeCollapsed(true, animated: true, lockCurrentDrag: true)
            } else if velocity.y <= 0.15 && (chromeSpringPos > 0.002 || chromeSpringTarget > 0.002) {
                toolbarScrollAccumulator = 0
                driveChromeSpring(to: 0.0, tracking: false, committing: false)
            }
        } else if preferences.expandToolbarOnScrollUp {
            if (velocity.y < -1.15 && -toolbarScrollAccumulator >= 20) || targetY <= 16 {
                setChromeCollapsed(false, animated: true, lockCurrentDrag: true)
            } else if velocity.y >= -0.15 && (chromeSpringPos < 0.998 || chromeSpringTarget < 0.998) {
                toolbarScrollAccumulator = 0
                driveChromeSpring(to: 1.0, tracking: false, committing: false)
            }
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard let activeWV = webViews[activeID], activeWV.scrollView === scrollView else { return }
        if !decelerate {
            ignoreScrollForCurrentDrag = false
            settleChromeCollapseProgress()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard let activeWV = webViews[activeID], activeWV.scrollView === scrollView else { return }
        ignoreScrollForCurrentDrag = false
        settleChromeCollapseProgress()
    }

    private func settleChromeCollapseProgress() {
        if isChromeSpringCommitting { return }
        let target: CGFloat = isChromeCollapsed ? 1.0 : 0.0
        toolbarScrollAccumulator = 0
        if abs(chromeSpringPos - target) > 0.002 || abs(chromeSpringTarget - target) > 0.002 {
            driveChromeSpring(to: target, tracking: false, committing: false)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let activeWV = webViews[activeID], activeWV.scrollView === scrollView else { return }
        let viewportH = max(1, scrollView.bounds.height)
        let contentH = scrollView.contentSize.height
        let insetTop = scrollView.adjustedContentInset.top
        let insetBot = scrollView.adjustedContentInset.bottom
        let totalScrollable = (contentH + insetTop + insetBot) - viewportH
        let adjustedY = max(0, scrollView.contentOffset.y + insetTop)
        let nowAtTop = adjustedY <= 3
        if isAtTopOfPage != nowAtTop {
            isAtTopOfPage = nowAtTop
        }
        updateScrollEdgeBackgroundColor(for: activeWV, tabID: activeID)
        if totalScrollable > 40 {
            isScrollable = true
            scrollViewportRatio = min(1.0, max(0.12, Double(viewportH / max(contentH + insetTop + insetBot, 1))))
            scrollFraction = min(1.0, max(0.0, Double(adjustedY / max(totalScrollable, 1))))
            if scrollView.isDragging || scrollView.isDecelerating {
                lastScrollActivity = Date()
            }
        } else {
            isScrollable = false
        }

        guard preferences.hideToolbarOnScroll, !isAddressFocused else {
            if isChromeCollapsed || chromeSpringPos > 0.002 || chromeSpringTarget > 0.002 {
                setChromeCollapsed(false, animated: true)
            }
            return
        }
        let y = scrollView.contentOffset.y + insetTop
        let delta = y - lastScrollOffsetY
        lastScrollOffsetY = y
        if y <= 8 {
            toolbarScrollAccumulator = 0
            if (isChromeCollapsed && preferences.expandToolbarOnScrollUp)
                || (!isChromeCollapsed && (chromeSpringPos > 0.002 || chromeSpringTarget > 0.002)) {
                if !(isChromeSpringCommitting && chromeSpringTarget == 0.0) {
                    setChromeCollapsed(false, animated: true, lockCurrentDrag: scrollView.isDragging)
                }
            }
            return
        }
        // Account for adjustedContentInset.top + bottom so pages never falsely hit maxY early!
        let maxY = max(0, totalScrollable)
        if totalScrollable <= 24 || y > maxY + 4 {
            return
        }
        if delta == 0 || abs(delta) > viewportH { return }

        // Only ignore residual deltas from the SAME drag that already committed; a fresh drag always works!
        if ignoreScrollForCurrentDrag || isChromeSpringCommitting { return }

        let isUserInteracting = scrollView.isDragging || scrollView.isTracking

        if !isChromeCollapsed {
            // Track signed downward drag from 0; slight pull-back smoothly reverses morph with finger!
            toolbarScrollAccumulator = max(0, toolbarScrollAccumulator + delta)
            if toolbarScrollAccumulator >= 36 {
                setChromeCollapsed(true, animated: true, lockCurrentDrag: isUserInteracting)
            } else if isUserInteracting {
                let scrub = min(0.45, toolbarScrollAccumulator / 80.0)
                driveChromeSpring(to: scrub, tracking: true, committing: false)
            }
        } else {
            guard preferences.expandToolbarOnScrollUp else {
                toolbarScrollAccumulator = 0
                return
            }
            // Track signed upward drag (negative); dead zone 18pt, gentle pill swell 18..80pt, expand commit at 80pt!
            toolbarScrollAccumulator = min(0, toolbarScrollAccumulator + delta)
            let upDist = -toolbarScrollAccumulator
            if upDist >= 80 {
                setChromeCollapsed(false, animated: true, lockCurrentDrag: isUserInteracting)
            } else if isUserInteracting {
                let swell: CGFloat = upDist > 18 ? min(0.32, (upDist - 18) / 195.0) : 0
                let scrub = 1.0 - swell
                driveChromeSpring(to: scrub, tracking: true, committing: false)
            }
        }
    }

    func handleScriptMessage(name: String, body: Any, webView: WKWebView? = nil) {
        if name == "omyaruHeaderState", let dict = body as? [String: Any] {
            let tabID = webView.flatMap { id(for: $0) } ?? activeID
            let isFixed = (dict["fixed"] as? Bool) ?? false
            if isFixed, let arr = dict["rgb"] as? [NSNumber], arr.count >= 3 {
                let col = UIColor(
                    red: CGFloat(arr[0].doubleValue) / 255.0,
                    green: CGFloat(arr[1].doubleValue) / 255.0,
                    blue: CGFloat(arr[2].doubleValue) / 255.0,
                    alpha: 1.0
                )
                tabFixedTopHeaderColors[tabID] = col
            } else {
                tabFixedTopHeaderColors.removeValue(forKey: tabID)
            }
            return
        }
        guard name == "omyaruContext", let dict = body as? [String: Any] else { return }
        let kindStr = (dict["kind"] as? String) ?? "link"
        let mediaURL = (dict["mediaUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let linkURL = (dict["linkUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = ((dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? mediaURL ?? linkURL ?? "항목"
        let kind: WebContextElement.Kind = kindStr == "image" ? .image : (kindStr == "video" ? .video : .link)
        guard (mediaURL?.isEmpty == false) || (linkURL?.isEmpty == false) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        activeContextElement = WebContextElement(
            kind: kind,
            mediaURL: mediaURL?.isEmpty == true ? nil : mediaURL,
            linkURL: linkURL?.isEmpty == true ? nil : linkURL,
            title: String(title.prefix(64))
        )
    }

    private func installUserScripts(into controller: WKUserContentController, blockingEnabled: Bool) {
        // 0. Global Privacy Control (GPC) Header/Navigator API
        if preferences.globalPrivacyControl {
            let gpcJS = """
            (() => {
              try {
                Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get: () => true, configurable: true });
              } catch (_) {}
            })();
            """
            controller.addUserScript(WKUserScript(source: gpcJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }

        // 1. Web Image Preloader (Android v0.15.17 / v0.15.18 exact parity!)
        if preferences.enableImagePreloader {
            let preloadStartJS = """
            (() => {
              if (window.__omyaruPreloadStartInstalled) return;
              window.__omyaruPreloadStartInstalled = true;
              const NativeIO = window.IntersectionObserver;
              if (typeof NativeIO === 'function') {
                const WrappedIO = function(callback, options) {
                  const opts = Object.assign({}, options || {});
                  if (!opts.root) {
                    opts.rootMargin = '1800px 600px 4500px 600px';
                    if (Array.isArray(opts.threshold) || Number(opts.threshold) > 0.01) {
                      opts.threshold = 0;
                    }
                  }
                  return new NativeIO(callback, opts);
                };
                WrappedIO.prototype = NativeIO.prototype;
                try { Object.defineProperty(window, 'IntersectionObserver', { value: WrappedIO, configurable: true, writable: true }); } catch (_) {}
              }
              window.lazySizesConfig = Object.assign(window.lazySizesConfig || {}, {
                expand: 2400,
                expFactor: 2.5,
                loadMode: 2
              });
            })();
            """
            controller.addUserScript(WKUserScript(source: preloadStartJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))

            let preloadEndJS = """
            (() => {
              if (window.__omyaruPreloadEndInstalled) return;
              window.__omyaruPreloadEndInstalled = true;
              const lazyAttrs = ['data-original', 'data-src', 'data-lazy-src', 'data-lazy', 'data-url', 'data-echo', 'data-img-url'];
              const promoteNearViewport = () => {
                const topLimit = -800;
                const bottomLimit = window.innerHeight + 2200;
                for (const img of document.images) {
                  const rect = img.getBoundingClientRect();
                  if (rect.bottom < topLimit || rect.top > bottomLimit) continue;
                  if (img.loading === 'lazy') img.loading = 'eager';
                  if (img.decoding === 'async') img.decoding = 'auto';
                  const src = img.getAttribute('src') || '';
                  const isPlaceholder = !src || src.startsWith('data:') || /blank|pixel|spacer|loading|placeholder/i.test(src);
                  if (isPlaceholder) {
                    for (const attr of lazyAttrs) {
                      const candidate = img.getAttribute(attr);
                      if (candidate && candidate.length > 4 && !candidate.startsWith('data:')) {
                        img.src = candidate;
                        break;
                      }
                    }
                  }
                }
              };
              promoteNearViewport();
              let ticking = false;
              window.addEventListener('scroll', () => {
                if (ticking) return;
                ticking = true;
                requestAnimationFrame(() => { ticking = false; promoteNearViewport(); });
              }, { passive: true });
              setTimeout(promoteNearViewport, 450);
            })();
            """
            controller.addUserScript(WKUserScript(source: preloadEndJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        }

        // 2. Cosmetic Ad & Tracker Banner Hider
        if blockingEnabled {
            let adHideJS = """
            (() => {
              const style = document.createElement('style');
              style.textContent = `
                ins.adsbygoogle, [data-ad-slot], [data-ad-client],
                iframe[src*="doubleclick"], iframe[src*="googlesyndication"],
                iframe[src*="adnxs"], iframe[src*="criteo"], iframe[src*="taboola"],
                [class*="ad-banner" i], [id*="ad-banner" i], [class*="ads-banner" i] {
                  display: none !important;
                }
              `;
              (document.head || document.documentElement)?.appendChild(style);
            })();
            """
            controller.addUserScript(WKUserScript(source: adHideJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        }

        // 3. Cookie Consent Notice Auto-Hider
        if preferences.hideCookieNotices {
            let cookieJS = """
            (() => {
              const style = document.createElement('style');
              style.textContent = `
                #onetrust-consent-sdk, .onetrust-pc-dark-filter,
                #CybotCookiebotDialog, #cookie-law-info-bar,
                .cc-window, .cc-banner, [id*="cookie-banner" i], [class*="cookie-banner" i],
                [id*="cookie-consent" i], [class*="cookie-consent" i] {
                  display: none !important;
                }
              `;
              (document.head || document.documentElement)?.appendChild(style);
            })();
            """
            controller.addUserScript(WKUserScript(source: cookieJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        }

        // 4. Right-click / Copy / Text Selection Unlocker
        if preferences.unlockCopyAndContextMenu {
            let unlockJS = """
            (() => {
              const style = document.createElement('style');
              style.textContent = '* { -webkit-user-select: auto !important; user-select: auto !important; -webkit-touch-callout: default !important; }';
              (document.head || document.documentElement)?.appendChild(style);
              for (const ev of ['copy', 'cut', 'contextmenu', 'selectstart', 'dragstart']) {
                window.addEventListener(ev, e => e.stopPropagation(), true);
              }
            })();
            """
            controller.addUserScript(WKUserScript(source: unlockJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        }

        // 5. Force Web Dark Mode
        if preferences.forceWebDarkMode {
            let darkJS = """
            (() => {
              const style = document.createElement('style');
              style.id = '__omyaru_force_dark';
              style.textContent = `
                html { filter: invert(0.92) hue-rotate(180deg) !important; background: #111 !important; }
                img, video, picture, canvas, iframe, svg { filter: invert(1) hue-rotate(180deg) !important; }
              `;
              (document.head || document.documentElement)?.appendChild(style);
            })();
            """
            controller.addUserScript(WKUserScript(source: darkJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }

        // 6. Custom UserScripts (.user.js)
        for script in userScripts where script.isEnabled {
            controller.addUserScript(WKUserScript(
                source: script.code,
                injectionTime: script.runAtDocumentStart ? .atDocumentStart : .atDocumentEnd,
                forMainFrameOnly: false
            ))
        }

        // 7. Android-Style Long-Press Context Menu Bridge (Images / Videos / Links -> Save to Bookshelf, Background Tab, Copy, Download)
        let contextBridgeJS = """
        (() => {
          if (window.__omyaruContextInstalled) return;
          window.__omyaruContextInstalled = true;
          let timer = null, startX = 0, startY = 0;
          const findInfo = (el) => {
            if (!el) return null;
            const img = el.closest ? el.closest('img') : null;
            const vid = el.closest ? el.closest('video, audio') : null;
            const link = el.closest ? el.closest('a[href]') : null;
            const mediaUrl = img ? (img.currentSrc || img.src || '') : (vid ? (vid.currentSrc || vid.src || (vid.querySelector('source') ? vid.querySelector('source').src : '')) : '');
            const linkUrl = link ? link.href : '';
            if (!mediaUrl && !linkUrl) return null;
            const kind = img ? 'image' : (vid ? 'video' : 'link');
            const title = (img && (img.alt || img.title)) || (link && (link.innerText || link.title)) || mediaUrl || linkUrl;
            return { kind, mediaUrl, linkUrl, title: (title || '').trim().slice(0, 80) };
          };
          const cancel = () => { if (timer) { clearTimeout(timer); timer = null; } };
          document.addEventListener('touchstart', (e) => {
            if (e.touches.length !== 1) { cancel(); return; }
            const t = e.touches[0];
            startX = t.clientX; startY = t.clientY;
            const target = e.target;
            const info = findInfo(target);
            if (!info) return;
            cancel();
            timer = setTimeout(() => {
              timer = null;
              try { window.webkit.messageHandlers.omyaruContext.postMessage(info); } catch (_) {}
            }, 520);
          }, { passive: true });
          document.addEventListener('touchmove', (e) => {
            if (!timer || !e.touches.length) return;
            const t = e.touches[0];
            if (Math.abs(t.clientX - startX) > 10 || Math.abs(t.clientY - startY) > 10) cancel();
          }, { passive: true });
          document.addEventListener('touchend', cancel, { passive: true });
          document.addEventListener('touchcancel', cancel, { passive: true });
        })();
        """
        controller.addUserScript(WKUserScript(source: contextBridgeJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false))

        // 7. Fixed / Sticky Top Header Detector (keeps status bar area solid opaque like Safari when a site pins a top navbar!)
        let fixedHeaderBridgeJS = """
        (() => {
          if (window.__omyaruHeaderStateInstalled) return;
          window.__omyaruHeaderStateInstalled = true;
          function parseRGBA(str) {
            if (!str) return null;
            const m = str.match(/rgba?\\(\\s*([\\d.]+)\\s*,\\s*([\\d.]+)\\s*,\\s*([\\d.]+)(?:\\s*,\\s*([\\d.]+))?\\s*\\)/i);
            if (!m) return null;
            const a = m[4] === undefined ? 1 : parseFloat(m[4]);
            if (isNaN(a) || a < 0.85) return null;
            return [Math.round(parseFloat(m[1])), Math.round(parseFloat(m[2])), Math.round(parseFloat(m[3]))];
          }
          function detectFixedHeader() {
            const w = Math.max(32, window.innerWidth || 320);
            const ys = [6, 18];
            const xs = [16, Math.floor(w * 0.5), Math.max(16, w - 16)];
            let hits = 0;
            let pickedRGB = null;
            for (const x of xs) {
              let colHit = false;
              for (const y of ys) {
                let el = document.elementFromPoint(x, y);
                let foundFixed = null;
                let foundRGB = null;
                let cur = el;
                while (cur && cur !== document.documentElement && cur !== document.body) {
                  const cs = getComputedStyle(cur);
                  if (!foundRGB) {
                    const c = parseRGBA(cs.backgroundColor);
                    if (c) foundRGB = c;
                  }
                  if (cs.position === 'fixed' || cs.position === 'sticky') {
                    const rect = cur.getBoundingClientRect();
                    if (rect.top <= 14 && rect.bottom >= 24 && rect.width >= w * 0.6) {
                      foundFixed = cur;
                      if (!foundRGB) {
                        foundRGB = parseRGBA(cs.backgroundColor);
                      }
                      break;
                    }
                  }
                  cur = cur.parentElement;
                }
                if (foundFixed && foundRGB) {
                  colHit = true;
                  if (!pickedRGB) pickedRGB = foundRGB;
                  break;
                }
              }
              if (colHit) hits++;
            }
            return (hits >= 2 && pickedRGB) ? { fixed: true, rgb: pickedRGB } : { fixed: false };
          }
          let lastKey = '';
          let timer = null;
          let settleTimer = null;
          function report() {
            timer = null;
            try {
              const res = detectFixedHeader();
              const key = res.fixed ? ('1:' + res.rgb.join(',')) : '0';
              if (key !== lastKey) {
                lastKey = key;
                window.webkit.messageHandlers.omyaruHeaderState.postMessage(res);
              }
            } catch (_) {}
          }
          function schedule() {
            if (!timer) timer = setTimeout(report, 140);
            if (settleTimer) clearTimeout(settleTimer);
            settleTimer = setTimeout(report, 380);
          }
          window.addEventListener('scroll', schedule, { passive: true });
          window.addEventListener('touchend', schedule, { passive: true });
          window.addEventListener('resize', schedule, { passive: true });
          window.addEventListener('load', () => setTimeout(report, 80), { passive: true });
          setTimeout(report, 120);
          setTimeout(report, 600);
        })();
        """
        controller.addUserScript(WKUserScript(source: fixedHeaderBridgeJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    private func compileTrackerBlockerRules() {
        let rulesJSON = """
        [
          {
            "trigger": {
              "url-filter": ".*",
              "if-domain": ["*doubleclick.net", "*googlesyndication.com", "*google-analytics.com", "*adnxs.com", "*criteo.com", "*taboola.com", "*outbrain.com", "*scorecardresearch.com"]
            },
            "action": { "type": "block" }
          },
          {
            "trigger": {
              "url-filter": "https?://([^/]+\\\\.)?(doubleclick\\\\.net|googlesyndication\\\\.com|google-analytics\\\\.com|googletagmanager\\\\.com|adnxs\\\\.com|criteo\\\\.com|taboola\\\\.com|outbrain\\\\.com)/.*",
              "load-type": ["third-party"]
            },
            "action": { "type": "block" }
          }
        ]
        """
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "OmyaruTrackerBlocker",
            encodedContentRuleList: rulesJSON
        ) { [weak self] ruleList, _ in
            guard let self, let ruleList else { return }
            Task { @MainActor in
                self.compiledContentRuleList = ruleList
                self.applyUserScriptsToAllWebViews()
            }
        }
    }

    // MARK: - Navigation & URL Suggestions

    func open(_ rawEntry: String) {
        let value = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        setChromeCollapsed(false, animated: true)
        if value == "about:blank" {
            setTab(activeID) { $0.url = "about:blank"; $0.title = "새 탭" }
            return
        }

        let resolved: URL?
        if value.contains(" ") || (!value.contains(".") && !value.contains("://")) {
            resolved = preferences.searchEngine.searchURL(for: value, customTemplate: preferences.customSearchTemplate)
        } else if value.contains("://") {
            if preferences.automaticHTTPS && value.lowercased().hasPrefix("http://") {
                resolved = URL(string: "https://" + value.dropFirst(7)) ?? URL(string: value)
            } else {
                resolved = URL(string: value)
            }
        } else {
            let scheme = preferences.automaticHTTPS ? "https://" : "http://"
            resolved = URL(string: scheme + value)
        }

        guard let url = resolved else { return }
        loadedTabIDs.insert(activeID)
        webView(for: activeID, loadIfNeeded: false).load(URLRequest(url: url))
        setTab(activeID) { $0.url = url.absoluteString }
    }

    func recordVisitSuggestion(profileID: UUID, url: String, title: String) {
        guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") else { return }
        var rows = visitRecordsByProfile[profileID] ?? []
        let now = Date().timeIntervalSince1970
        if let idx = rows.firstIndex(where: { $0.url.caseInsensitiveCompare(url) == .orderedSame }) {
            var item = rows.remove(at: idx)
            item.title = title.isEmpty ? item.title : title
            item.visits += 1
            item.lastVisit = now
            rows.insert(item, at: 0)
        } else {
            rows.insert(UrlSuggestionRecord(url: url, title: title.isEmpty ? url : title, visits: 1, lastVisit: now), at: 0)
        }
        visitRecordsByProfile[profileID] = Array(rows.prefix(200))
        var rawMap: [String: [UrlSuggestionRecord]] = [:]
        for (k, v) in visitRecordsByProfile { rawMap[k.uuidString] = v }
        if let data = try? JSONEncoder().encode(rawMap) {
            UserDefaults.standard.set(data, forKey: Self.visitsKey)
        }
    }

    func urlSuggestions(for input: String) -> [BrowserBookmark] {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        // Private tabs neither read nor write profile visit ranking (exact UrlSuggestions.kt parity!)
        let isPrivate = activeTab?.isPrivate ?? (activeGroupID == Self.privateGroupID)
        var seen = Set<String>()
        var results: [BrowserBookmark] = []

        if !isPrivate {
            let ranked = (visitRecordsByProfile[activeProfileID] ?? [])
                .filter { $0.url.lowercased().contains(query) || $0.title.lowercased().contains(query) }
                .sorted { a, b in
                    if a.visits != b.visits { return a.visits > b.visits }
                    return a.lastVisit > b.lastVisit
                }
            for row in ranked {
                if seen.insert(row.url.lowercased()).inserted {
                    results.append(BrowserBookmark(title: row.title, url: row.url))
                }
                if results.count >= 6 { return results }
            }
        }

        for bm in bookmarks where bm.title.lowercased().contains(query) || bm.url.lowercased().contains(query) {
            if seen.insert(bm.url.lowercased()).inserted { results.append(bm) }
            if results.count >= 6 { return results }
        }
        if !isPrivate {
            for h in history where h.title.lowercased().contains(query) || h.url.lowercased().contains(query) {
                if seen.insert(h.url.lowercased()).inserted { results.append(BrowserBookmark(title: h.title, url: h.url)) }
                if results.count >= 6 { return results }
            }
        }
        return results
    }

    func openInBackgroundTab(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        _ = newTab(url: url, afterTabID: activeID, background: true, openerTabID: activeID)
        status = "백그라운드 탭을 열었습니다."
    }

    // MARK: - Tab Operations (Including Duplicate Right After Source Tab!)

    @discardableResult
    func newTab(url: URL? = nil, afterTabID: UUID? = nil, background: Bool = false, openerTabID: UUID? = nil) -> UUID {
        let isPriv = activeGroupID == Self.privateGroupID
        let tab = BrowserTab(
            title: url?.host ?? "새 탭",
            url: url?.absoluteString ?? "about:blank",
            profileID: activeProfileID,
            groupID: activeGroupID,
            isPrivate: isPriv,
            isDesktopMode: preferences.desktopModeDefault,
            pageZoom: preferences.fontScale,
            openerTabID: openerTabID
        )
        if let anchorID = afterTabID, let anchorIdx = tabs.firstIndex(where: { $0.id == anchorID }) {
            tabs.insert(tab, at: anchorIdx + 1)
        } else {
            tabs.append(tab)
        }
        if !background {
            activeID = tab.id
            rememberActiveTab(tab.id)
            setChromeCollapsed(false, animated: false)
            failedLoadURL = nil
            failedLoadMessage = nil
        }
        if let url {
            loadedTabIDs.insert(tab.id)
            _ = webView(for: tab.id, loadIfNeeded: true)
        }
        persist()
        return tab.id
    }

    func duplicateTab(_ tabID: UUID) {
        guard let source = tabs.first(where: { $0.id == tabID }),
              let sourceIdx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let duplicate = BrowserTab(
            title: source.title,
            url: source.url,
            profileID: source.profileID,
            groupID: source.groupID,
            isPrivate: source.isPrivate,
            isDesktopMode: source.isDesktopMode,
            pageZoom: source.pageZoom
        )
        tabs.insert(duplicate, at: sourceIdx + 1)
        if let snap = tabSnapshots[tabID] {
            tabSnapshots[duplicate.id] = snap
        }
        activeID = duplicate.id
        persist()
        status = "탭을 바로 뒤에 복제했습니다."
    }

    private func rememberActiveTab(_ tabID: UUID) {
        if let tab = tabs.first(where: { $0.id == tabID }) {
            let gid = tab.isPrivate ? Self.privateGroupID : tab.groupID
            lastActiveTabByGroup[gid] = tabID
        }
    }

    func select(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if activeID != id {
            saveInteractionState(for: activeID)
        }
        activeID = id
        setChromeCollapsed(false, animated: false)
        failedLoadURL = nil
        failedLoadMessage = nil
        if tab.isPrivate {
            activeGroupID = Self.privateGroupID
        } else {
            activeProfileID = tab.profileID
            activeGroupID = tab.groupID
        }
        rememberActiveTab(id)
        let wv = webView(for: id, loadIfNeeded: true)
        let adjustedY = max(0, wv.scrollView.contentOffset.y + wv.scrollView.adjustedContentInset.top)
        isAtTopOfPage = adjustedY <= 3
        updateScrollEdgeBackgroundColor(for: wv, tabID: id)
        if tabTopColors[id] == nil && tab.url != "about:blank" {
            samplePageEdgeColors(for: id, webView: wv)
        }
        persist()
    }

    func close(_ id: UUID) {
        let closingTab = tabs.first(where: { $0.id == id })
        let openerID = closingTab?.openerTabID
        let wasActive = (activeID == id)
        let closingVisibleIdx = visibleTabs.firstIndex(where: { $0.id == id })
        if let closingTab, !closingTab.isPrivate, closingTab.url != "about:blank" {
            saveInteractionState(for: id)
            closedTabs.insert(closingTab, at: 0)
            if closedTabs.count > 25 {
                let dropped = closedTabs.removeLast()
                deleteInteractionState(for: dropped.id)
            }
        } else {
            deleteInteractionState(for: id)
        }
        if let wv = webViews.removeValue(forKey: id) {
            wv.stopLoading()
            wv.removeFromSuperview()
        }
        loadedTabIDs.remove(id)
        committedTabIDs.remove(id)
        pullRefreshStartedAt.removeValue(forKey: id)
        tabs.removeAll { $0.id == id }
        // Relink grandchild tabs if their intermediate popup parent was closed first
        for i in tabs.indices where tabs[i].openerTabID == id {
            tabs[i].openerTabID = openerID
        }
        if visibleTabs.isEmpty {
            _ = newTab()
        } else if wasActive {
            let nextID: UUID
            if let openerID, openerID != id, tabs.contains(where: { $0.id == openerID }) {
                nextID = openerID
            } else if let idx = closingVisibleIdx {
                let fallbackIdx = min(visibleTabs.count - 1, max(0, idx - 1))
                nextID = visibleTabs[fallbackIdx].id
            } else {
                nextID = visibleTabs.last!.id
            }
            select(nextID)
            return
        }
        persist()
    }

    func closeOtherTabs(keeping keepID: UUID) {
        let toClose = visibleTabs.filter { $0.id != keepID && !$0.isPinned }.map(\.id)
        for id in toClose {
            webViews.removeValue(forKey: id)?.stopLoading()
            loadedTabIDs.remove(id)
            deleteInteractionState(for: id)
            tabs.removeAll { $0.id == id }
        }
        activeID = keepID
        persist()
    }

    func closeAllVisibleTabs() {
        let toClose = visibleTabs
        for tab in toClose {
            if !tab.isPrivate && tab.url != "about:blank" {
                closedTabs.insert(tab, at: 0)
            }
            webViews.removeValue(forKey: tab.id)?.stopLoading()
            loadedTabIDs.remove(tab.id)
        }
        let visibleIDs = Set(toClose.map(\.id))
        tabs.removeAll { visibleIDs.contains($0.id) }
        _ = newTab()
        persist()
    }

    func restoreClosedTab() {
        guard !closedTabs.isEmpty else {
            status = "복원할 닫은 탭이 없습니다."
            return
        }
        var restored = closedTabs.removeFirst()
        restored.profileID = activeProfileID
        restored.groupID = activeGroupID == Self.privateGroupID ? (profileGroups.first?.id ?? Self.defaultGroupID) : activeGroupID
        tabs.append(restored)
        activeID = restored.id
        _ = webView(for: restored.id, loadIfNeeded: true)
        persist()
        status = "닫은 탭을 복원했습니다."
    }

    func reorder(_ source: IndexSet, _ destination: Int) {
        let visible = visibleTabs
        var moved = visible
        moved.move(fromOffsets: source, toOffset: destination)
        let visibleSet = Set(visible.map(\.id))
        var iterator = moved.makeIterator()
        tabs = tabs.map { visibleSet.contains($0.id) ? iterator.next()! : $0 }
        persist()
    }

    func moveVisibleTab(fromID: UUID, toID: UUID) {
        guard fromID != toID,
              let fromIdx = tabs.firstIndex(where: { $0.id == fromID }),
              let toIdx = tabs.firstIndex(where: { $0.id == toID }) else { return }
        let item = tabs.remove(at: fromIdx)
        tabs.insert(item, at: toIdx)
        persist()
    }

    // MARK: - Profiles & Tab Groups

    func selectProfile(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
        if groups.filter({ $0.profileID == id }).isEmpty {
            groups.append(BrowserGroup(profileID: id, name: Self.localTabGroupName))
        }
        let targetGroup = groups.first(where: { $0.profileID == id })!.id
        selectGroup(targetGroup)
    }

    func saveProfile(_ profile: BrowserProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else if profiles.count < 8 {
            profiles.append(profile)
            groups.append(BrowserGroup(profileID: profile.id, name: Self.localTabGroupName))
        }
        persist()
    }

    func deleteProfile(_ id: UUID) {
        guard profiles.count > 1, id != Self.defaultProfileID else {
            status = "기본 프로필은 삭제할 수 없습니다."
            return
        }
        let removingTabs = tabs.filter { $0.profileID == id }.map(\.id)
        for tid in removingTabs {
            webViews.removeValue(forKey: tid)?.stopLoading()
        }
        tabs.removeAll { $0.profileID == id }
        groups.removeAll { $0.profileID == id }
        profiles.removeAll { $0.id == id }
        selectProfile(profiles[0].id)
    }

    func selectGroup(_ id: UUID) {
        rememberActiveTab(activeID)
        activeGroupID = id
        let groupVisible = visibleTabs
        if let rememberedID = lastActiveTabByGroup[id],
           let remembered = groupVisible.first(where: { $0.id == rememberedID }) {
            activeID = remembered.id
            _ = webView(for: remembered.id, loadIfNeeded: true)
        } else if let existing = groupVisible.last {
            activeID = existing.id
            lastActiveTabByGroup[id] = existing.id
            _ = webView(for: existing.id, loadIfNeeded: true)
        } else {
            _ = newTab()
        }
        persist()
    }

    func addGroup(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let group = BrowserGroup(profileID: activeProfileID, name: trimmed)
        groups.append(group)
        selectGroup(group.id)
    }

    func renameGroup(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[idx].name = trimmed
        persist()
        status = "탭 그룹 이름을 '\(trimmed)'(으)로 변경했습니다."
    }

    func deleteGroup(_ id: UUID) {
        guard id != Self.privateGroupID else { return }
        if isLocalDefaultGroup(id) {
            status = "로컬 탭 그룹은 삭제할 수 없습니다."
            return
        }
        let siblings = profileGroups
        guard siblings.count > 1, let targetGroup = siblings.first(where: { $0.id != id }) else {
            status = "로컬 탭 그룹은 삭제할 수 없습니다."
            return
        }
        for i in tabs.indices where tabs[i].groupID == id && !tabs[i].isPrivate {
            tabs[i].groupID = targetGroup.id
        }
        groups.removeAll { $0.id == id }
        if activeGroupID == id {
            selectGroup(targetGroup.id)
        } else {
            persist()
        }
        status = "탭 그룹을 삭제하고 탭을 이동했습니다."
    }

    func moveGroup(_ groupID: UUID, toProfile targetProfileID: UUID) {
        guard groupID != Self.privateGroupID,
              !isLocalDefaultGroup(groupID),
              profiles.contains(where: { $0.id == targetProfileID }),
              let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let oldProfileID = groups[idx].profileID
        guard oldProfileID != targetProfileID else { return }
        groups[idx].profileID = targetProfileID
        for i in tabs.indices where tabs[i].groupID == groupID && !tabs[i].isPrivate {
            tabs[i].profileID = targetProfileID
        }
        if groups.filter({ $0.profileID == oldProfileID }).isEmpty {
            groups.append(BrowserGroup(profileID: oldProfileID, name: Self.localTabGroupName))
        }
        activeProfileID = targetProfileID
        selectGroup(groupID)
        status = "탭 그룹을 다른 프로필로 이동했습니다."
    }

    func switchWorkspaceGroup(direction: Int) -> Bool {
        let order = workspaceGroupIDs
        guard let currentIdx = order.firstIndex(of: activeGroupID) else { return false }
        let targetIdx = currentIdx + direction
        guard targetIdx >= 0 && targetIdx < order.count else { return false }
        selectGroup(order[targetIdx])
        return true
    }

    func moveTabs(_ tabIDs: Set<UUID>, toProfile profileID: UUID, groupID: UUID) {
        guard !tabIDs.isEmpty else { return }
        let isPriv = groupID == Self.privateGroupID
        for i in tabs.indices where tabIDs.contains(tabs[i].id) {
            tabs[i].profileID = profileID
            tabs[i].groupID = groupID
            tabs[i].isPrivate = isPriv
        }
        if visibleTabs.isEmpty {
            _ = newTab()
        } else if !visibleTabs.contains(where: { $0.id == activeID }) {
            activeID = visibleTabs.first!.id
        }
        persist()
        status = "\(tabIDs.count)개의 탭을 이동했습니다."
    }

    func closeTabs(_ tabIDs: Set<UUID>) {
        guard !tabIDs.isEmpty else { return }
        let activeOpenerID = activeTab?.openerTabID
        let activeVisibleIdx = visibleTabs.firstIndex(where: { $0.id == activeID })
        for id in tabIDs {
            if let tab = tabs.first(where: { $0.id == id }), !tab.isPrivate, tab.url != "about:blank" {
                closedTabs.insert(tab, at: 0)
            }
            if let wv = webViews.removeValue(forKey: id) {
                wv.stopLoading()
                wv.removeFromSuperview()
            }
            loadedTabIDs.remove(id)
            committedTabIDs.remove(id)
        }
        if closedTabs.count > 25 { closedTabs = Array(closedTabs.prefix(25)) }
        tabs.removeAll { tabIDs.contains($0.id) }
        for i in tabs.indices where tabs[i].openerTabID.map({ tabIDs.contains($0) }) == true {
            tabs[i].openerTabID = nil
        }
        if visibleTabs.isEmpty {
            _ = newTab()
        } else if tabIDs.contains(activeID) {
            let nextID: UUID
            if let activeOpenerID, !tabIDs.contains(activeOpenerID), tabs.contains(where: { $0.id == activeOpenerID }) {
                nextID = activeOpenerID
            } else if let idx = activeVisibleIdx {
                nextID = visibleTabs[min(visibleTabs.count - 1, max(0, idx - 1))].id
            } else {
                nextID = visibleTabs.last!.id
            }
            select(nextID)
            return
        }
        persist()
    }

    // MARK: - Page Controls, Find in Page, Zoom, Desktop Mode, Media PiP/Seek

    struct TabNavHistoryItem: Identifiable {
        let id: String
        let title: String
        let host: String
        let url: String
        let backForwardItem: WKBackForwardListItem?
        let openerTabID: UUID?
    }

    func backHistoryItems() -> [TabNavHistoryItem] {
        var items: [TabNavHistoryItem] = []
        if let wv = webViews[activeID] {
            let backList = wv.backForwardList.backList.reversed()
            for (idx, item) in backList.prefix(30).enumerated() {
                let urlStr = item.url.absoluteString
                if urlStr.isEmpty || urlStr == "about:blank" { continue }
                let host = item.url.host?.replacingOccurrences(of: "www.", with: "") ?? urlStr
                let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                items.append(TabNavHistoryItem(
                    id: "back-\(idx)-\(urlStr)",
                    title: title.isEmpty ? host : title,
                    host: host,
                    url: urlStr,
                    backForwardItem: item,
                    openerTabID: nil
                ))
            }
        }
        if let openerID = activeTabOpenerID, let opener = tabs.first(where: { $0.id == openerID }) {
            let host = URL(string: opener.url)?.host?.replacingOccurrences(of: "www.", with: "") ?? ""
            let title = opener.title.isEmpty ? (host.isEmpty ? "이전 탭" : host) : opener.title
            items.append(TabNavHistoryItem(
                id: "opener-\(openerID.uuidString)",
                title: "이전 탭: \(title)",
                host: host,
                url: opener.url,
                backForwardItem: nil,
                openerTabID: openerID
            ))
        }
        return items
    }

    func forwardHistoryItems() -> [TabNavHistoryItem] {
        guard let wv = webViews[activeID] else { return [] }
        var items: [TabNavHistoryItem] = []
        for (idx, item) in wv.backForwardList.forwardList.prefix(30).enumerated() {
            let urlStr = item.url.absoluteString
            if urlStr.isEmpty || urlStr == "about:blank" { continue }
            let host = item.url.host?.replacingOccurrences(of: "www.", with: "") ?? urlStr
            let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            items.append(TabNavHistoryItem(
                id: "fwd-\(idx)-\(urlStr)",
                title: title.isEmpty ? host : title,
                host: host,
                url: urlStr,
                backForwardItem: item,
                openerTabID: nil
            ))
        }
        return items
    }

    func navigateToHistoryItem(_ item: TabNavHistoryItem) {
        if let bf = item.backForwardItem, let wv = webViews[activeID] {
            wv.go(to: bf)
        } else if let openerID = item.openerTabID {
            close(activeID)
            if activeID != openerID, tabs.contains(where: { $0.id == openerID }) {
                select(openerID)
            }
        }
    }

    func back() {
        if let wv = webViews[activeID], wv.canGoBack {
            wv.goBack()
        } else if let openerID = activeTabOpenerID {
            close(activeID)
            if activeID != openerID, tabs.contains(where: { $0.id == openerID }) {
                select(openerID)
            }
        }
    }
    func forward() { webViews[activeID]?.goForward() }
    func reload() {
        failedLoadURL = nil
        failedLoadMessage = nil
        webViews[activeID]?.reload()
    }
    func stopLoading() {
        webViews[activeID]?.stopLoading()
        isLoading = false
    }
    func retryFailedLoad() {
        let target = failedLoadURL ?? currentURL
        failedLoadURL = nil
        failedLoadMessage = nil
        if let url = URL(string: target), target != "about:blank" {
            webView(for: activeID, loadIfNeeded: false).load(URLRequest(url: url))
        } else {
            reload()
        }
    }
    func home() {
        setChromeCollapsed(false, animated: true)
        failedLoadURL = nil
        failedLoadMessage = nil
        if preferences.homePage == "about:blank" || preferences.homePage.isEmpty {
            setTab(activeID) { $0.url = "about:blank"; $0.title = "새 탭" }
        } else {
            open(preferences.homePage)
        }
    }

    func findBookmark(for url: String) -> BrowserBookmark? {
        bookmarks.first { $0.url.caseInsensitiveCompare(url) == .orderedSame }
    }

    func saveBookmark(editingID: UUID?, title: String, url: String, folderID: String?) {
        var cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return }
        if !cleanURL.contains("://") { cleanURL = "https://" + cleanURL }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? (URL(string: cleanURL)?.host ?? cleanURL) : cleanTitle
        if let editID = editingID, let idx = bookmarks.firstIndex(where: { $0.id == editID }) {
            bookmarks[idx].title = resolvedTitle
            bookmarks[idx].url = cleanURL
            bookmarks[idx].folderID = folderID
            status = "북마크를 수정했습니다."
        } else if let idx = bookmarks.firstIndex(where: { $0.url.caseInsensitiveCompare(cleanURL) == .orderedSame }) {
            bookmarks[idx].title = resolvedTitle
            bookmarks[idx].folderID = folderID
            status = "북마크를 업데이트했습니다."
        } else {
            bookmarks.append(BrowserBookmark(title: resolvedTitle, url: cleanURL, folderID: folderID))
            status = "북마크에 추가했습니다."
        }
        persist()
    }

    func deleteBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
        persist()
        status = "북마크를 삭제했습니다."
    }

    func toggleBookmark(folderID: String? = nil) {
        guard let tab = activeTab, tab.url != "about:blank" else { return }
        if let idx = bookmarks.firstIndex(where: { $0.url.caseInsensitiveCompare(tab.url) == .orderedSame }) {
            bookmarks.remove(at: idx)
            status = "북마크에서 제거됨"
        } else {
            bookmarks.append(BrowserBookmark(title: tab.title, url: tab.url, folderID: folderID))
            status = "북마크에 추가됨"
        }
        persist()
    }

    func seekActiveMedia(by seconds: Int) {
        guard let view = webViews[activeID] else { return }
        let js = """
        (() => {
          const media = Array.from(document.querySelectorAll('video, audio')).find(m => !m.paused)
            || document.querySelector('video, audio');
          if (!media) return false;
          const dur = Number.isFinite(media.duration) ? media.duration : 1e9;
          media.currentTime = Math.max(0, Math.min(dur, (media.currentTime || 0) + (\(seconds))));
          return true;
        })();
        """
        view.evaluateJavaScript(js) { [weak self] result, _ in
            Task { @MainActor in
                if (result as? Bool) == true {
                    self?.status = seconds > 0 ? "\(seconds)초 앞으로 이동" : "\(-seconds)초 뒤로 이동"
                } else {
                    self?.status = "현재 페이지에 제어할 미디어가 없습니다."
                }
            }
        }
    }

    func enterActiveVideoPiP() {
        guard let view = webViews[activeID] else { return }
        let js = """
        (() => {
          const v = Array.from(document.querySelectorAll('video')).find(m => !m.paused) || document.querySelector('video');
          if (!v) return false;
          if (typeof v.webkitSetPresentationMode === 'function') {
            v.webkitSetPresentationMode(v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture');
            return true;
          }
          if (document.pictureInPictureEnabled && typeof v.requestPictureInPicture === 'function') {
            v.requestPictureInPicture().catch(() => {});
            return true;
          }
          return false;
        })();
        """
        view.evaluateJavaScript(js) { [weak self] result, _ in
            Task { @MainActor in
                if (result as? Bool) != true {
                    self?.status = "이 페이지에서 PiP 동영상을 찾지 못했습니다."
                }
            }
        }
    }

    func downloadRemoteURL(_ rawURL: String, saveToBookshelfFolder: String? = nil) async {
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") else {
            status = "이 주소는 직접 다운로드할 수 없습니다."
            return
        }
        status = "다운로드 중…"
        var req = URLRequest(url: url)
        if !isStartPage && currentURL.hasPrefix("http") {
            req.setValue(currentURL, forHTTPHeaderField: "Referer")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let mime = (response as? HTTPURLResponse)?.mimeType ?? "application/octet-stream"
            let suggested = response.suggestedFilename ?? (url.lastPathComponent.isEmpty ? "download.bin" : url.lastPathComponent)
            let ext = (suggested as NSString).pathExtension.lowercased()
            let isImg = mime.lowercased().hasPrefix("image/") || ["png", "jpg", "jpeg", "webp", "gif", "heic", "bmp"].contains(ext)
            if let shelfFolder = saveToBookshelfFolder {
                let targetExt = ext.isEmpty ? "png" : ext
                if ShelfModel.shared.addImageData(data, fileExtension: targetExt, toFolder: shelfFolder, sourceUrl: currentURL) != nil {
                    status = "‘\(BookshelfPath.leaf(shelfFolder))’ 책장에 이미지를 저장했습니다."
                } else {
                    status = "책장 이미지 저장에 실패했습니다."
                }
                return
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)-\(suggested)")
            try data.write(to: temp, options: .atomic)
            pendingDownload = PendingDownloadPrompt(
                suggestedFilename: suggested,
                mimeType: mime,
                isImage: isImg,
                tempFileURL: temp
            )
        } catch {
            status = "다운로드 실패: \(error.localizedDescription)"
        }
    }

    func toggleDesktopMode() {
        guard let tab = activeTab else { return }
        let next = !tab.isDesktopMode
        setTab(tab.id) { $0.isDesktopMode = next }
        if let view = webViews[tab.id] {
            view.customUserAgent = next
                ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
                : nil
            view.reload()
        }
    }

    func setPageZoom(_ zoom: Double) {
        let clamped = min(2.0, max(0.5, (zoom * 20).rounded() / 20.0))
        setTab(activeID) { $0.pageZoom = clamped }
        preferences.fontScale = clamped
        savePreferences()
        webViews[activeID]?.pageZoom = CGFloat(clamped)
    }

    func findInPage(_ query: String, forward: Bool = true) async {
        let isSameQuery = (query == findQuery && findMatchCount > 0)
        findQuery = query
        guard let view = webViews[activeID] else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let clearJS = """
            (() => {
              document.querySelectorAll('mark.__omyaru_find_hl').forEach(el => {
                const parent = el.parentNode;
                if (parent) { parent.replaceChild(document.createTextNode(el.textContent || ''), el); parent.normalize(); }
              });
              window.__omyaruFindIdx = -1;
            })();
            """
            _ = try? await view.evaluateJavaScript(clearJS)
            findMatchCount = 0
            findCurrentIndex = 0
            return
        }
        let escaped = (try? JSONEncoder().encode(trimmed)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let stepDelta = isSameQuery ? (forward ? 1 : -1) : 0
        let js = """
        (() => {
          const q = \(escaped);
          const step = \(stepDelta);
          const rebuild = (step === 0 || window.__omyaruFindQuery !== q);
          if (rebuild) {
            document.querySelectorAll('mark.__omyaru_find_hl').forEach(el => {
              const p = el.parentNode;
              if (p) { p.replaceChild(document.createTextNode(el.textContent || ''), el); p.normalize(); }
            });
            window.__omyaruFindQuery = q;
            window.__omyaruFindIdx = 0;
            const lowerQ = q.toLowerCase();
            const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT, {
              acceptNode(node) {
                if (!node.nodeValue || !node.nodeValue.trim()) return NodeFilter.FILTER_REJECT;
                const tag = node.parentElement ? node.parentElement.tagName : '';
                if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEXTAREA') return NodeFilter.FILTER_REJECT;
                return node.nodeValue.toLowerCase().includes(lowerQ) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
              }
            });
            const nodes = [];
            while (walker.nextNode() && nodes.length < 400) nodes.push(walker.currentNode);
            for (const textNode of nodes) {
              const text = textNode.nodeValue || '';
              const lower = text.toLowerCase();
              let pos = 0, idx = lower.indexOf(lowerQ, pos);
              if (idx < 0) continue;
              const frag = document.createDocumentFragment();
              while (idx >= 0) {
                if (idx > pos) frag.appendChild(document.createTextNode(text.slice(pos, idx)));
                const mark = document.createElement('mark');
                mark.className = '__omyaru_find_hl';
                mark.style.cssText = 'background:#FFE066;color:#111;border-radius:2px;padding:0 1px;';
                mark.textContent = text.slice(idx, idx + q.length);
                frag.appendChild(mark);
                pos = idx + q.length;
                idx = lower.indexOf(lowerQ, pos);
              }
              if (pos < text.length) frag.appendChild(document.createTextNode(text.slice(pos)));
              textNode.parentNode?.replaceChild(frag, textNode);
            }
          }
          const marks = Array.from(document.querySelectorAll('mark.__omyaru_find_hl'));
          if (!marks.length) return [0, 0];
          let cur = typeof window.__omyaruFindIdx === 'number' ? window.__omyaruFindIdx : 0;
          if (!rebuild) cur = (cur + step + marks.length) % marks.length;
          window.__omyaruFindIdx = cur;
          marks.forEach((m, i) => {
            m.style.background = i === cur ? '#FF8A2B' : '#FFE066';
            m.style.color = '#111';
          });
          marks[cur].scrollIntoView({ behavior: 'smooth', block: 'center' });
          return [cur + 1, marks.length];
        })();
        """
        if let pair = try? await view.evaluateJavaScript(js) as? [Int], pair.count == 2 {
            findCurrentIndex = pair[0]
            findMatchCount = pair[1]
        }
    }

    func clearBrowsingData() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)
        history.removeAll()
        clearTabPreviews()
        persist()
        status = "모든 방문 기록·쿠키·캐시·미리보기를 삭제했습니다."
    }

    // MARK: - Downloads & Confirmation Dialog (Android DownloadConfirmationDialog Parity!)

    func commitPendingDownload(fileName: String, saveToBookshelfFolder: String?) {
        guard let pending = pendingDownload else { return }
        defer {
            try? FileManager.default.removeItem(at: pending.tempFileURL)
            pendingDownload = nil
        }
        let safeName = URL(fileURLWithPath: fileName.trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent
        let resolvedName = safeName.isEmpty ? pending.suggestedFilename : safeName
        if let shelfFolder = saveToBookshelfFolder,
           let data = try? Data(contentsOf: pending.tempFileURL) {
            let ext = (resolvedName as NSString).pathExtension
            _ = ShelfModel.shared.addImageData(data, fileExtension: ext.isEmpty ? "png" : ext, toFolder: shelfFolder, sourceUrl: currentURL)
            status = "‘\(BookshelfPath.leaf(shelfFolder))’ 책장에 이미지를 저장했습니다."
            return
        }
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var destination = directory.appendingPathComponent(resolvedName)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = directory.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-" + resolvedName)
            }
            try FileManager.default.copyItem(at: pending.tempFileURL, to: destination)
            refreshDownloadsList()
            status = "다운로드 저장 완료: \(destination.lastPathComponent)"
        } catch {
            status = "다운로드 저장 실패: \(error.localizedDescription)"
        }
    }

    func cancelPendingDownload() {
        if let pending = pendingDownload {
            try? FileManager.default.removeItem(at: pending.tempFileURL)
        }
        pendingDownload = nil
    }

    // MARK: - WebKit Delegates

    private func setTab(_ id: UUID, change: (inout BrowserTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[index])
        persist()
    }

    private func id(for webView: WKWebView) -> UUID? {
        webViews.first { $0.value === webView }?.key
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let tid = id(for: webView) {
            tabFixedTopHeaderColors.removeValue(forKey: tid)
        }
        if id(for: webView) == activeID {
            isLoading = true
            estimatedProgress = 0.15
            failedLoadURL = nil
            failedLoadMessage = nil
            if isChromeCollapsed || chromeCollapseProgress > 0.001 {
                setChromeCollapsed(false, animated: true)
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let id = id(for: webView) else { return }
        committedTabIDs.insert(id)
        saveInteractionState(for: id, webView: webView)
        if id == activeID {
            estimatedProgress = max(0.45, webView.estimatedProgress)
            failedLoadURL = nil
            failedLoadMessage = nil
            isAtTopOfPage = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.samplePageEdgeColors(for: id, webView: webView)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let id = id(for: webView) else { return }
        committedTabIDs.insert(id)
        endPullRefreshIfNeeded(for: webView, tabID: id)
        if id == activeID {
            isLoading = false
            estimatedProgress = 1.0
            failedLoadURL = nil
            failedLoadMessage = nil
        }
        samplePageEdgeColors(for: id, webView: webView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.samplePageEdgeColors(for: id, webView: webView)
        }
        let url = webView.url?.absoluteString ?? "about:blank"
        let title = (webView.title?.isEmpty == false) ? webView.title! : url
        setTab(id) { tab in
            tab.url = url
            tab.title = title
        }
        if let tab = tabs.first(where: { $0.id == id }), !tab.isPrivate && url != "about:blank" {
            saveInteractionState(for: id, webView: webView)
            recordVisitSuggestion(profileID: tab.profileID, url: url, title: title)
            history.removeAll { $0.url == url }
            history.insert(HistoryEntry(title: title, url: url), at: 0)
            persist()
        }
        captureSnapshot(for: id)
        objectWillChange.send()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if let id = id(for: webView) {
            endPullRefreshIfNeeded(for: webView, tabID: id)
            if id == activeID { isLoading = false }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if let id = id(for: webView) {
            endPullRefreshIfNeeded(for: webView, tabID: id)
            if id == activeID { isLoading = false }
        }
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        if id(for: webView) == activeID {
            let failing = (nsErr.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? webView.url?.absoluteString ?? currentURL
            failedLoadURL = failing
            failedLoadMessage = error.localizedDescription
        }
        status = error.localizedDescription
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let parentID = id(for: webView)
        if let url = navigationAction.request.url,
           !url.absoluteString.isEmpty,
           url.absoluteString != "about:blank" {
            if preferences.openLinksInNewTab {
                _ = newTab(url: url, afterTabID: parentID, openerTabID: parentID)
            } else {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        // JS window.open() with empty/deferred URL: create a real child tab bound to WebKit's passed configuration!
        guard preferences.openLinksInNewTab else { return nil }
        let parentTab = parentID.flatMap { pid in tabs.first(where: { $0.id == pid }) }
        let isPriv = parentTab?.isPrivate ?? (activeGroupID == Self.privateGroupID)
        let tab = BrowserTab(
            title: "새 탭",
            url: navigationAction.request.url?.absoluteString ?? "about:blank",
            profileID: parentTab?.profileID ?? activeProfileID,
            groupID: parentTab?.groupID ?? activeGroupID,
            isPrivate: isPriv,
            isDesktopMode: parentTab?.isDesktopMode ?? preferences.desktopModeDefault,
            pageZoom: parentTab?.pageZoom ?? preferences.fontScale,
            openerTabID: parentID
        )
        if let anchorID = parentID, let anchorIdx = tabs.firstIndex(where: { $0.id == anchorID }) {
            tabs.insert(tab, at: anchorIdx + 1)
        } else {
            tabs.append(tab)
        }

        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = preferences.javaScriptEnabled
        let controller = configuration.userContentController
        controller.add(WeakScriptMessageHandler(owner: self), name: "omyaruContext")
        controller.add(WeakScriptMessageHandler(owner: self), name: "omyaruHeaderState")
        let blockingEnabled = preferences.trackingProtection != .off
        if blockingEnabled, let ruleList = compiledContentRuleList {
            controller.add(ruleList)
        }
        installUserScripts(into: controller, blockingEnabled: blockingEnabled)

        let childView = WKWebView(frame: .zero, configuration: configuration)
        childView.allowsBackForwardNavigationGestures = true
        childView.navigationDelegate = self
        childView.uiDelegate = self
        childView.scrollView.delegate = self
        attachAddressDismissTap(to: childView)
        childView.scrollView.showsVerticalScrollIndicator = false
        childView.scrollView.contentInsetAdjustmentBehavior = .always
        childView.scrollView.bounces = true
        childView.scrollView.alwaysBounceVertical = true
        childView.isOpaque = true
        let initialBg = UIColor(red: 0.09, green: 0.075, blue: 0.067, alpha: 1.0)
        childView.backgroundColor = initialBg
        childView.scrollView.backgroundColor = initialBg
        childView.underPageBackgroundColor = initialBg
        applyContentInsets(to: childView)
        webViews[tab.id] = childView
        loadedTabIDs.insert(tab.id)

        activeID = tab.id
        rememberActiveTab(tab.id)
        setChromeCollapsed(false, animated: false)
        failedLoadURL = nil
        failedLoadMessage = nil
        persist()
        return childView
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let tid = id(for: webView) {
            close(tid)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let host = navigationAction.request.url?.host?.lowercased() ?? ""
        if preferences.trackingProtection != .off,
           !preferences.contentBlockingExceptions.contains(currentHost),
           (host.contains("doubleclick.net") || host.contains("googlesyndication.com") ||
            host.contains("adnxs.com") || host.contains("taboola.com")) {
            blockedTrackerCount += 1
            decisionHandler(.cancel)
            return
        }
        decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let safe = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)-\(safe)")
        activeDownloadTempInfo = (temp, safe, response.mimeType ?? "application/octet-stream")
        completionHandler(temp)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let info = activeDownloadTempInfo else { return }
        activeDownloadTempInfo = nil
        let ext = (info.suggestedName as NSString).pathExtension.lowercased()
        let isImg = info.mimeType.lowercased().hasPrefix("image/") || ["png", "jpg", "jpeg", "webp", "gif", "heic", "bmp"].contains(ext)
        pendingDownload = PendingDownloadPrompt(
            suggestedFilename: info.suggestedName,
            mimeType: info.mimeType,
            isImage: isImg,
            tempFileURL: info.url
        )
    }

    func refreshDownloadsList() {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        downloads = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }
}
