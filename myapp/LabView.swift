import SwiftUI

/// The audio tests. Details always go to the console.
struct LabView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        Form {
            Section {
                ForEach(CheckSuite.allCases.filter { $0 != .apple }) { suite in
                    Button { model.toggleCheck(suite) } label: {
                        HStack {
                            Text(model.activeCheck == suite ? "Stop \(suite.rawValue)" : suite.rawValue)
                            Spacer()
                            if model.activeCheck == suite { ProgressView() }
                        }
                    }
                }
            } header: {
                Text("Audio Tests")
            } footer: {
                Text("Playback pauses while a test runs. Spatial Check uses the camera. Progress and measurements appear in the console.")
            }
        }
        .navigationTitle("Lab")
    }
}
