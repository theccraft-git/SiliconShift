import Foundation

/// SiliconShift is the app's registry of Apple guests that install on the phone
/// through cloudOS and vphone. HomePod and HomeView are the pattern; iOS is the
/// phone guest. Apple Watch, Apple TV and iPad install the same way.
enum SiliconPlatform: String, Codable, Equatable {
    case iOS
    case iPad
    case homePod
    case homeView
    case appleTV
    case watch
    case mac
}

struct SiliconScreen: Equatable {
    var width: Int
    var height: Int
    var pixelsPerInch: Int
    var scale: Double
}

struct SiliconFrame: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// What the session draws on top of the guest picture.
enum SiliconSurface: Equatable {
    case homePodCap
    case touch
    case trackpad
}

/// The controls under the picture. A HomePod has none: its buttons are on the cap.
enum SiliconControls: Equatable {
    case trackpad
    case remote
    case phone
    case homeView
    case watch
    case none
}

struct SiliconTarget: Equatable {
    var platform: SiliconPlatform
    var productType: String
    var title: String
    var symbol: String
    var preset: String
    var ramMB: Int
    var note: String?
    var screen: SiliconScreen
    /// Free space the install tells the user to keep, in gigabytes.
    var storageGB: Int

    var available: Bool { note == nil || !note!.hasPrefix("Not yet") }
}

/// How a running guest is presented. `identified` is true when the product type
/// was stored with the machine, so a wide iPhone is not mistaken for a television.
struct SiliconPresentation: Equatable {
    var platform: SiliconPlatform
    var surface: SiliconSurface
    var controls: SiliconControls
    var pixelsPerInch: Double
    var identified: Bool
}

enum SiliconShift {
    /// iPhone 16 (D47AP): 1179×2556 at 460 ppi, 3×. The boot chain is cloudOS;
    /// the userland is that phone's IPSW, patched with vphone's `standard` preset.
    static let iPhone = SiliconTarget(
        platform: .iOS,
        productType: "iPhone17,3",
        title: "iPhone",
        symbol: "iphone",
        preset: "standard",
        ramMB: 4096,
        note: "Beta: touch the screen. Home, the side button and volume are under it. The first start takes several minutes.",
        screen: SiliconScreen(width: 1179, height: 2556, pixelsPerInch: 460, scale: 3),
        storageGB: 28
    )

    /// iPhone Duo (V68AP): the cover panel is 1398×2034 at 460 ppi, 3×.
    /// The userland is iOS 27.1 through 27.3.1, patched with the same `standard`
    /// preset as the iPhone 16. Opening the guest lights the inner display
    /// on that same panel.
    static let iPhoneDuo = SiliconTarget(
        platform: .iOS,
        productType: "iPhone19,4",
        title: "iPhone Duo",
        symbol: "iphone",
        preset: "standard",
        ramMB: 4096,
        note: "Beta: touch the screen. Home, the side button and volume are under it. Closed, Book and Open fold the guest. The first start takes several minutes.",
        screen: SiliconScreen(width: 1398, height: 2034, pixelsPerInch: 460, scale: 3),
        storageGB: 32
    )

    /// iPad mini (A17 Pro), J410AP: 1488×2266 at 326 ppi, 2×. The userland is
    /// that iPad's IPSW, patched with the same `standard` preset as the iPhone.
    static let iPad = SiliconTarget(
        platform: .iPad,
        productType: "iPad16,1",
        title: "iPad",
        symbol: "ipad",
        preset: "standard",
        ramMB: 4096,
        note: "Beta: touch the screen. Home, the side button and volume are under it. The first start takes several minutes.",
        screen: SiliconScreen(width: 1488, height: 2266, pixelsPerInch: 326, scale: 2),
        storageGB: 32
    )

    static let homePodMini = SiliconTarget(
        platform: .homePod,
        productType: "AudioAccessory5,1",
        title: "HomePod mini",
        symbol: "homepodmini",
        preset: "homepod-mini",
        ramMB: 2048,
        note: nil,
        screen: SiliconScreen(width: 320, height: 320, pixelsPerInch: 72, scale: 1),
        storageGB: 20
    )

    static let homeView = SiliconTarget(
        platform: .homeView,
        productType: "HomeAccessory17,1",
        title: "HomeView",
        symbol: "homekit",
        preset: "homeview",
        ramMB: 3072,
        note: "Beta: the first start takes a few minutes. Settings: pull down from the top-right corner, or Apps below the screen.",
        screen: SiliconScreen(width: 1088, height: 1088, pixelsPerInch: 264, scale: 2),
        storageGB: 20
    )

    /// Apple TV 4K (3rd generation). Apple ships it no IPSW: the restore is the
    /// Apple TV HD's, and the tvOS userland comes from the 4K's OTA. `tvos-4k`
    /// is the preset for that arm64e userland.
    static let appleTV = SiliconTarget(
        platform: .appleTV,
        productType: "AppleTV14,1",
        title: "Apple TV 4K",
        symbol: "appletv",
        preset: "tvos-4k",
        ramMB: 3072,
        note: "Beta: swipe the remote to move, tap to select. The first start takes several minutes.",
        screen: SiliconScreen(width: 3840, height: 2160, pixelsPerInch: 144, scale: 2),
        storageGB: 24
    )

    /// Apple Watch Series 11. The kernel and TXM stay stock, so the restore is
    /// sealed again after Monolith writes the watch additions. 4096 MB is the
    /// size the patched LLB was checked at.
    static let watch = SiliconTarget(
        platform: .watch,
        productType: "Watch7,18",
        title: "Apple Watch",
        symbol: "applewatch",
        preset: "watchos-monolith",
        ramMB: 4096,
        note: "Beta: touch the screen. The Digital Crown and the side button are under it. The first start takes several minutes.",
        screen: SiliconScreen(width: 416, height: 496, pixelsPerInch: 326, scale: 2),
        storageGB: 20
    )

    /// Install-tab order.
    static let installCatalog: [SiliconTarget] = [homePodMini, homeView, appleTV, iPhone, iPhoneDuo, iPad, watch]

    static func target(productType: String?) -> SiliconTarget? {
        guard let productType else { return nil }
        return installCatalog.first { $0.productType == productType }
    }

    /// Points of the guest picture that count as its bezel. Control Center and the
    /// home indicator start in that band. vphone's digitizer uses the same reach.
    static let touchEdgeBandPoints = 22.0

    /// 1 top, 2 bottom, 4 right, 8 left, 0 inside. `x` and `y` are 0...1 of the picture.
    static func touchEdge(x: Double, y: Double, viewWidth: Double, viewHeight: Double) -> Int {
        guard viewWidth > 0, viewHeight > 0 else { return 0 }
        let mx = touchEdgeBandPoints / viewWidth
        let my = touchEdgeBandPoints / viewHeight
        if y < my { return 1 }
        if y > 1 - my { return 2 }
        if x > 1 - mx { return 4 }
        if x < mx { return 8 }
        return 0
    }

    /// Portrait session for an iPhone guest. The panel is narrowed so the toolbar
    /// and the hardware buttons still fit under it. Sizes are the host's points.
    static func iPhonePortraitViewport(
        fullWidth: Double,
        fullHeight: Double,
        insetTop: Double,
        insetBottom: Double,
        aspect: Double,
        typing: Bool
    ) -> (screen: SiliconFrame, toolsY: Double, pad: SiliconFrame) {
        let room = fullHeight - insetTop - insetBottom - 6 - 10 - 54 - 10 - 120
        var width = fullWidth - 16
        var height = aspect > 0 ? width / aspect : width
        if height > room, room > 100 {
            height = room
            width = height * aspect
        }
        let screen = SiliconFrame(x: (fullWidth - width) / 2, y: insetTop + 6, width: width, height: height)
        let toolsY = screen.y + screen.height + 10
        let top = typing ? screen.y + screen.height + 8 : toolsY + 54 + 10
        let bottom = fullHeight - insetBottom - (typing ? 8 : 0)
        let pad = SiliconFrame(x: 8, y: top, width: fullWidth - 16, height: max(bottom - top, 60))
        return (screen, toolsY, pad)
    }

    /// The guest a machine is, from the product type recorded at install, else from
    /// the panel. A machine that is not a research guest is a Mac.
    static func platform(productType: String?, width: Int, height: Int, research: Bool) -> SiliconPlatform {
        if let known = target(productType: productType) { return known.platform }
        if let productType {
            if productType.hasPrefix("iPhone") { return .iOS }
            if productType.hasPrefix("iPad") { return .iPad }
            if productType.hasPrefix("AudioAccessory") { return .homePod }
            if productType.hasPrefix("HomeAccessory") { return .homeView }
            if productType.hasPrefix("AppleTV") { return .appleTV }
            if productType.hasPrefix("Watch") { return .watch }
        }
        guard research else { return .mac }
        if width == height && width <= 400 { return .homePod }
        if width == height { return .homeView }
        if width >= 1280 && width > height { return .appleTV }
        if height * 10 > width * 16 { return .iOS }
        return .watch
    }

    static func presentation(productType: String?, width: Int, height: Int, research: Bool) -> SiliconPresentation {
        let identified = target(productType: productType) != nil
            || (productType?.hasPrefix("iPhone") ?? false)
            || (productType?.hasPrefix("iPad") ?? false)
            || (productType?.hasPrefix("AudioAccessory") ?? false)
            || (productType?.hasPrefix("HomeAccessory") ?? false)
            || (productType?.hasPrefix("AppleTV") ?? false)
            || (productType?.hasPrefix("Watch") ?? false)
        let kind = platform(productType: productType, width: width, height: height, research: research)
        let density = target(productType: productType).map { Double($0.screen.pixelsPerInch) }
            ?? pixelsPerInch(platform: kind, width: width, height: height)
        return SiliconPresentation(
            platform: kind,
            surface: surface(platform: kind, research: research),
            controls: controls(platform: kind, research: research, width: width, identified: identified),
            pixelsPerInch: density,
            identified: identified
        )
    }

    static func surface(platform: SiliconPlatform, research: Bool) -> SiliconSurface {
        guard research else { return .trackpad }
        return platform == .homePod ? .homePodCap : .touch
    }

    /// Phone buttons follow the iPhone even when its panel is wider than 1280
    /// (a Pro Max). An unidentified wide panel keeps the television remote, which
    /// is what a research guest of that size was given before iOS was identified.
    static func controls(platform: SiliconPlatform, research: Bool, width: Int, identified: Bool) -> SiliconControls {
        guard research else { return .trackpad }
        switch platform {
        case .iOS, .iPad: return .phone
        case .homePod: return .none
        case .homeView: return .homeView
        case .watch: return .watch
        case .appleTV: return .remote
        case .mac: return !identified && width >= 1280 ? .remote : .trackpad
        }
    }

    /// Density the guest is told. iOS stays at 460 even when the panel is drawn
    /// at half resolution (that width would otherwise look like a watch). A square
    /// HomePod or HomeView keeps 72, the density this session already publishes.
    static func pixelsPerInch(platform: SiliconPlatform, width: Int, height: Int) -> Double {
        switch platform {
        case .iOS: return 460
        case .iPad: return 326
        case .homePod, .homeView: return 72
        case .watch: return 326
        case .appleTV: return width >= 3000 ? 144 : 72
        case .mac: return width == height ? 72 : (width < 600 ? 326 : 460)
        }
    }

    static func displayMillimeters(pixels: Int, pixelsPerInch: Double) -> UInt32 {
        guard pixels > 0, pixelsPerInch > 0 else { return 0 }
        return UInt32(Double(pixels) * 25.4 / pixelsPerInch + 0.5)
    }

    /// Full panel, or half of it each way. Half is a quarter of the pixels to draw.
    static func phoneResolution(native: SiliconScreen, half: Bool) -> (width: Int, height: Int) {
        if half { return ((native.width + 1) / 2, (native.height + 1) / 2) }
        return (native.width, native.height)
    }
}
