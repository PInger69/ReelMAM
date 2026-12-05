import AppKit
import SwiftUI
import WebKit

/// The desktop workspace renders the exact application served to browser S.A.M.
/// Project data, clip review, cuts and search have one implementation and one host.
struct StudioDesktopView: View {
    @Environment(RemoteSharingModel.self) private var remote
    @Environment(\.openSettings) private var openSettings
    @State private var pageProblem: String?

    var body: some View {
        Group {
            if let url = remote.desktopURL {
                StudioWebView(url: url, problem: $pageProblem) { openSettings() }
                    .overlay(alignment: .bottom) {
                        if let pageProblem {
                            HStack {
                                Text(pageProblem).textSelection(.enabled)
                                Button("Reconnect") { Task { await remote.showDesktop() } }
                            }
                            .padding().background(.regularMaterial)
                        }
                    }
            } else {
                VStack(spacing: 16) {
                    if let message = remote.desktopProblem {
                        ContentUnavailableView("Workspace unavailable", systemImage: "network",
                                               description: Text(message))
                        Button("Retry") { Task { await remote.showDesktop() } }
                    } else {
                        ProgressView("Opening S.A.M.…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
