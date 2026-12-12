import SwiftUI

struct SettingsView: View {
    let appState: AppState
    @State private var selection: SettingsSection? = .display

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $selection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationTitle("설정")
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 210)
        } detail: {
            detailView(for: selection ?? .display)
                .navigationTitle((selection ?? .display).title)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 580, idealWidth: 660, minHeight: 360, idealHeight: 420)
    }

    @ViewBuilder
    private func detailView(for section: SettingsSection) -> some View {
        switch section {
        case .display:
            DisplaySettingsPane()
        case .behavior:
            BehaviorSettingsPane()
        case .lyrics:
            LyricsSettingsPane(appState: appState)
        case .about:
            AboutSettingsPane()
        }
    }
}
