import UIKit
import SwiftUI

@main
struct PendantBApp: App {
    var body: some Scene {
        WindowGroup {
            PendantBRootView()
                .ignoresSafeArea(.all, edges: .all)
                .statusBarHidden(true)
        }
    }
}

struct PendantBRootView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> WebViewController {
        WebViewController()
    }

    func updateUIViewController(_ uiViewController: WebViewController, context: Context) {}
}
