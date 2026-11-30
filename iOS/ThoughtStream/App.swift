import SwiftUI

@main
struct ThoughtStreamApp: App {
    @StateObject private var workspace = Workspace()

    var body: some Scene {
        WindowGroup {
            StreamBrowser().environmentObject(workspace)
        }
    }
}
