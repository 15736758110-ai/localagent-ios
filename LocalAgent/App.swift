import SwiftUI
import UIKit

/// 后台下载必需：App 被系统杀掉后，下载任务完成时 iOS 会重新拉起进程并回调这里。
/// 不接这个回调，系统给的运行时间收不回去，会被直接强杀。
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        ModelDownloader.shared.adoptBackgroundEvents(identifier: identifier,
                                                     completionHandler: completionHandler)
    }
}

@main
struct LocalAgentApp: App {

    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}