import SwiftUI
import UIKit

struct ContentView: View {

    @StateObject private var store = LocalModelStore()

    var body: some View {
        TabView {
            NavigationView {
                ChatView(store: store)
            }
            .navigationViewStyle(.stack)
            .tabItem {
                Label("对话", systemImage: "bubble.left.and.bubble.right")
            }

            ModelView(store: store, downloader: store.downloader)
                .tabItem {
                    Label("模型", systemImage: "cpu")
                }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            store.handleMemoryWarning()
        }
    }
}

struct StatusRow: View {
    let title: String
    let detail: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(detail)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}