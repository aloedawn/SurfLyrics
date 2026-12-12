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
        Form {
            Picker("표시 모드", selection: displayModeSelection) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
        }
        .formStyle(.grouped)
        // Reduce the grouped style's 20-point top padding to an 8-point toolbar gap.
        .contentMargins(.top, -12, for: .scrollContent)
        .clipped()
    }
}

struct BehaviorSettingsPane: View {
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled()

    var body: some View {
        Form {
            Toggle("로그인 시 자동 실행", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) {
                    LaunchAtLoginManager.toggle()
                    launchAtLogin = LaunchAtLoginManager.isEnabled()
                }
        }
        .formStyle(.grouped)
        .contentMargins(.top, -12, for: .scrollContent)
        .clipped()
    }
}

struct LyricsSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var connection = SpotifyClientConnection.shared
    @AppStorage(AppPreferenceKey.lyricsSourceSpotifyClient) private var useSpotifyClient = true
    @AppStorage(AppPreferenceKey.lyricsSourceLRCLIB) private var useLRCLIB = true
    @AppStorage(AppPreferenceKey.lyricsSourceMusixmatch) private var useMusixmatch = true
    @State private var musixmatchTokenExists = AppPreferences().musixmatchTokenExists

    private var connectionColor: Color {
        switch connection.state {
        case .idle: .secondary
        case .connecting: .orange
        case .connected: .green
        case .failed: .red
        }
    }

    static func compactSourceSummary(_ source: String) -> String {
        source.split(whereSeparator: \.isNewline).map { line in
            var text = String(line)
            for prefix in ["재생 앱: ", "가사 소스: "] where text.hasPrefix(prefix) {
                text.removeFirst(prefix.count)
            }
            return text
        }.joined(separator: " · ")
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $useSpotifyClient) {
                    HStack {
                        Text("Spotify")
                        Spacer()
                        if useSpotifyClient {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(connectionColor)
                                    .frame(width: 6, height: 6)
                                Text(connection.state.message)
                                    .foregroundStyle(connectionColor)
                            }
                            .font(.caption)
                        }
                    }
                }
                Toggle("LRCLIB", isOn: $useLRCLIB)
                Toggle("Musixmatch", isOn: $useMusixmatch)
            }

            Section("현재 표시") {
                HStack(spacing: 8) {
                    if appState.statusText.isEmpty {
                        Label(appState.sourceText == nil ? "대기 중" : "간주",
                              systemImage: MusicNoteAppearance.symbolName)
                            .fixedSize()
                    } else {
                        Text(appState.statusText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                    }
                    if let source = appState.sourceText {
                        Text(Self.compactSourceSummary(source))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Button("다시 조회") {
                        connection.retry()
                        notifyLyricsSourcesChanged()
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            if musixmatchTokenExists {
                Section {
                    LabeledContent("Musixmatch 토큰") {
                        Button("초기화", role: .destructive) {
                            AppPreferences().clearMusixmatchToken()
                            musixmatchTokenExists = false
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.top, -12, for: .scrollContent)
        .clipped()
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
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            Text("SurfLyrics")
                .font(.title2.weight(.semibold))
            Text("버전 \(version) (\(build))")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
