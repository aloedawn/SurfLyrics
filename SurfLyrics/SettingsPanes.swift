import AppKit
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case display
    case behavior
    case lyrics
    case about

    var id: Self { self }

    var title: String {
        switch self {
        case .display: "표시"
        case .behavior: "동작"
        case .lyrics: "가사 소스"
        case .about: "정보"
        }
    }

    var systemImage: String {
        switch self {
        case .display: "textformat"
        case .behavior: "slider.horizontal.3"
        case .lyrics: "music.note.list"
        case .about: "info.circle"
        }
    }
}

struct DisplaySettingsPane: View {
    @AppStorage(AppPreferenceKey.displayMode) private var displayModeRawValue = DisplayMode.trackAndArtist.rawValue

    private var displayModeSelection: Binding<DisplayMode> {
        Binding(
            get: {
                DisplayMode(rawValue: displayModeRawValue) ?? .trackAndArtist
            },
            set: { newValue in
                guard displayModeRawValue != newValue.rawValue else { return }
                displayModeRawValue = newValue.rawValue
                NotificationCenter.default.post(name: .settingsDisplayModeChanged, object: nil)
            }
        )
    }

    var body: some View {
        SettingsPane(title: "표시") {
            LabeledRow("표시 모드") {
                RadioButtonGroup(
                    options: DisplayMode.allCases.map { ($0.title, $0) },
                    selection: displayModeSelection
                )
            }
        }
    }
}

struct RadioButtonGroup<Option: Hashable>: NSViewRepresentable {
    let options: [(title: String, value: Option)]
    @Binding var selection: Option

    func makeCoordinator() -> Coordinator {
        Coordinator(options: options, selection: $selection)
    }

    func makeNSView(context: Context) -> NSStackView {
        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 6
        stackView.setHuggingPriority(.required, for: .horizontal)
        stackView.setHuggingPriority(.required, for: .vertical)

        context.coordinator.buttons = options.enumerated().map { index, option in
            let button = NSButton(
                radioButtonWithTitle: option.title,
                target: context.coordinator,
                action: #selector(Coordinator.selectOption(_:))
            )
            button.tag = index
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentHuggingPriority(.required, for: .vertical)
            stackView.addArrangedSubview(button)
            return button
        }
        context.coordinator.syncSelection(selection)
        return stackView
    }

    func updateNSView(_ nsView: NSStackView, context: Context) {
        context.coordinator.options = options
        context.coordinator.selection = $selection
        context.coordinator.syncSelection(selection)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSStackView, context: Context) -> CGSize? {
        nsView.fittingSize
    }

    @MainActor
    final class Coordinator: NSObject {
        var options: [(title: String, value: Option)]
        var selection: Binding<Option>
        var buttons: [NSButton] = []

        init(options: [(title: String, value: Option)], selection: Binding<Option>) {
            self.options = options
            self.selection = selection
        }

        func syncSelection(_ current: Option) {
            for (index, button) in buttons.enumerated() where options.indices.contains(index) {
                button.state = options[index].value == current ? .on : .off
            }
        }

        @objc func selectOption(_ sender: NSButton) {
            let index = sender.tag
            guard options.indices.contains(index) else { return }
            let selectedValue = options[index].value
            syncSelection(selectedValue)
            if selection.wrappedValue != selectedValue {
                selection.wrappedValue = selectedValue
            }
        }
    }
}

struct BehaviorSettingsPane: View {
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled()

    var body: some View {
        SettingsPane(title: "동작") {
            Toggle("로그인 시 자동 실행", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) {
                    LaunchAtLoginManager.toggle()
                    launchAtLogin = LaunchAtLoginManager.isEnabled()
                }
        }
    }
}

struct LyricsSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var connection = SpotifyClientConnection.shared
    @AppStorage(AppPreferenceKey.lyricsSourceSpotifyClient) private var useSpotifyClient = true
    @AppStorage(AppPreferenceKey.lyricsSourceLRCLIB) private var useLRCLIB = true
    @AppStorage(AppPreferenceKey.lyricsSourceMusixmatch) private var useMusixmatch = true
    @State private var musixmatchTokenExists = AppPreferences().musixmatchTokenExists

    var body: some View {
        SettingsPane(title: "가사 소스") {
            Toggle("Spotify 가사 자동 연결 (개인용)", isOn: $useSpotifyClient)
            Text("Spotify → LRCLIB → Musixmatch 순서로 켜진 소스에서 동기화 가사를 찾습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if useSpotifyClient {
                Text(connection.state.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("연결 준비가 필요할 때 Spotify가 잠시 재시작됩니다. Spotify를 종료하면 로컬 연결도 닫힙니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("현재 곡 가사 다시 조회") {
                connection.retry()
                notifyLyricsSourcesChanged()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("현재 표시")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if appState.statusText.isEmpty {
                    Image(systemName: MusicNoteAppearance.symbolName)
                        .font(.system(size: MusicNoteAppearance.pointSize, weight: .regular))
                        .accessibilityLabel(appState.sourceText == nil ? "대기 중" : "간주")
                } else {
                    Text(appState.statusText)
                        .textSelection(.enabled)
                }
                if let source = appState.sourceText {
                    Text(source)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            Toggle("LRCLIB (공개 API)", isOn: $useLRCLIB)
            Toggle("Musixmatch (비공개 API)", isOn: $useMusixmatch)

            if musixmatchTokenExists {
                Divider()

                LabeledRow("토큰") {
                    Button("캐시 초기화") {
                        AppPreferences().clearMusixmatchToken()
                        musixmatchTokenExists = false
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                }
            }
        }
        .onChange(of: useSpotifyClient) {
            notifyLyricsSourcesChanged()
        }
        .onChange(of: useLRCLIB) {
            notifyLyricsSourcesChanged()
        }
        .onChange(of: useMusixmatch) {
            notifyLyricsSourcesChanged()
        }
    }

    private func notifyLyricsSourcesChanged() {
        NotificationCenter.default.post(name: .settingsLyricsSourcesChanged, object: nil)
    }
}

struct AboutSettingsPane: View {
    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
    }

    private var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
    }

    var body: some View {
        SettingsPane(title: "정보") {
            VStack(alignment: .leading, spacing: 6) {
                Text("SurfLyrics")
                    .font(.title3)
                    .fontWeight(.semibold)
                Text("개인용 Spotify 가사 표시 앱")
                    .foregroundStyle(.secondary)
                Text("버전 \(version) (\(build))")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SettingsPane<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title)
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 16) {
                content()
            }

            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct LabeledRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .frame(width: 80, alignment: .trailing)
                .foregroundStyle(.secondary)
            content()
        }
    }
}
