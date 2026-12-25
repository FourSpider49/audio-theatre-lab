import SwiftUI
import WebKit

@main struct FaceMirrorApp: App {
  var body: some Scene { WindowGroup { MirrorScreen() } }
}

struct MirrorScreen: View {
  @Environment(\.openURL) private var openURL
  var body: some View {
    VStack(spacing: 0) {
      MirrorDemo()
      Button("Open live camera in Safari") {
        guard let url = URL(string: "https://2u2eijepa2f3ymqd.boba.page/AKpKCrhugZmCrwqT_-PZrQ/index.html") else { return }
        openURL(url)
      }.buttonStyle(.borderedProminent).padding()
    }.background(Color(red: 0.07, green: 0.075, blue: 0.15)).preferredColorScheme(.dark)
  }
}

struct MirrorDemo: UIViewRepresentable {
  func makeUIView(context: Context) -> WKWebView {
    let view = WKWebView()
    if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "www") {
      view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
    return view
  }
  func updateUIView(_ uiView: WKWebView, context: Context) {}
}
