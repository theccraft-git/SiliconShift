import Foundation

@main
struct SiliconShiftTests {
    static func main() {
        let phone = SiliconShift.iPhone
        precondition(phone.platform == .iOS)
        precondition(phone.productType == "iPhone17,3")
        precondition(phone.preset == "standard")
        precondition(phone.available)
        precondition(phone.screen == SiliconScreen(width: 1179, height: 2556, pixelsPerInch: 460, scale: 3))
        precondition(phone.ramMB == 4096)

        let offered = SiliconShift.installCatalog.filter(\.available).map(\.platform)
        precondition(offered == [.homePod, .homeView, .iOS])
        precondition(SiliconShift.homePodMini.preset == "homepod-mini")
        precondition(SiliconShift.homeView.preset == "homeview")
        precondition(!SiliconShift.appleTV.available)
        precondition(!SiliconShift.watch.available)
        precondition(SiliconShift.target(productType: "iPhone17,3")?.platform == .iOS)
        precondition(SiliconShift.target(productType: "iPad16,1") == nil)

        let installed = SiliconShift.presentation(productType: "iPhone17,3", width: 1179, height: 2556, research: true)
        precondition(installed.platform == .iOS)
        precondition(installed.surface == .touch)
        precondition(installed.controls == .phone)
        precondition(installed.pixelsPerInch == 460)
        precondition(installed.identified)

        // Half resolution stays a phone at the phone's density, not a watch.
        let half = SiliconShift.phoneResolution(native: phone.screen, half: true)
        precondition(half == (590, 1278))
        let halved = SiliconShift.presentation(productType: "iPhone17,3", width: half.width, height: half.height, research: true)
        precondition(halved.controls == .phone && halved.pixelsPerInch == 460)
        let inferredHalf = SiliconShift.presentation(productType: nil, width: 590, height: 1278, research: true)
        precondition(inferredHalf.platform == .iOS && inferredHalf.pixelsPerInch == 460)

        // A Pro Max is wider than the old television cutoff and is still a phone.
        let proMax = SiliconShift.presentation(productType: "iPhone17,2", width: 1320, height: 2868, research: true)
        precondition(proMax.platform == .iOS && proMax.controls == .phone && proMax.surface == .touch)

        let pod = SiliconShift.presentation(productType: "AudioAccessory5,1", width: 320, height: 320, research: true)
        precondition(pod.platform == .homePod && pod.surface == .homePodCap && pod.controls == .none)
        precondition(pod.pixelsPerInch == 72)

        let home = SiliconShift.presentation(productType: nil, width: 1088, height: 1088, research: true)
        precondition(home.platform == .homeView && home.surface == .touch && home.controls == .homeView)
        precondition(home.pixelsPerInch == 72)

        let tv = SiliconShift.presentation(productType: nil, width: 1920, height: 1080, research: true)
        precondition(tv.platform == .appleTV && tv.controls == .remote && tv.surface == .touch)

        let watch = SiliconShift.presentation(productType: nil, width: 416, height: 496, research: true)
        precondition(watch.platform == .watch && watch.controls == .watch && watch.pixelsPerInch == 326)

        let mac = SiliconShift.presentation(productType: nil, width: 1920, height: 1080, research: false)
        precondition(mac.platform == .mac && mac.surface == .trackpad && mac.controls == .trackpad)

        // An iPhone 16 panel on a 390-point-wide phone, portrait, with the toolbar and buttons under it.
        let view = SiliconShift.iPhonePortraitViewport(
            fullWidth: 390, fullHeight: 844, insetTop: 59, insetBottom: 34, aspect: 1179.0 / 2556.0, typing: false)
        precondition(view.screen.width <= 390 - 16)
        precondition(abs(view.screen.height / view.screen.width - 2556.0 / 1179.0) < 0.001)
        precondition(view.screen.y + view.screen.height <= view.toolsY)
        precondition(view.pad.y >= view.toolsY + 54)
        precondition(view.pad.y + view.pad.height <= 844 - 34 + 0.5)

        precondition(SiliconShift.touchEdge(x: 0.5, y: 0.01, viewWidth: 360, viewHeight: 780) == 1)
        precondition(SiliconShift.touchEdge(x: 0.5, y: 0.99, viewWidth: 360, viewHeight: 780) == 2)
        precondition(SiliconShift.touchEdge(x: 0.99, y: 0.5, viewWidth: 360, viewHeight: 780) == 4)
        precondition(SiliconShift.touchEdge(x: 0.01, y: 0.5, viewWidth: 360, viewHeight: 780) == 8)
        precondition(SiliconShift.touchEdge(x: 0.5, y: 0.5, viewWidth: 360, viewHeight: 780) == 0)

        let mm = SiliconShift.displayMillimeters(pixels: 1179, pixelsPerInch: 460)
        precondition(mm == UInt32(1179.0 * 25.4 / 460.0 + 0.5))
        precondition(SiliconShift.displayMillimeters(pixels: 0, pixelsPerInch: 460) == 0)

        print("SiliconShift: iOS, HomePod and HomeView checks passed")
    }
}
