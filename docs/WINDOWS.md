# SurfLyrics for Windows

Windows 미디어 세션의 Spotify 또는 Apple Music 곡 정보와 재생 위치에 맞춰, 작업 표시줄 오른쪽 알림 아이콘 바로 왼쪽에 동기화 가사를 표시합니다. 상주 앱은 **Rust · Win32 · DirectWrite**로 구현하고, 설정창을 열 때만 WinUI 3 프로세스를 실행합니다. 가사 처리 코드는 macOS와 공유하는 `rust/core/`에, 작업 표시줄과 미디어 세션 연동은 `rust/windows/`에 있습니다.

## 설치 및 실행

Windows 11 x64 또는 .NET 10이 지원하는 Windows 10 LTSC/Enterprise x64 환경을 사용하세요. Windows API 대상은 Windows 10 2004 (19041) 이상입니다.

### 설치 프로그램과 WinGet

[Windows 1.3.0 릴리스](https://github.com/aloedawn/SurfLyrics/releases/tag/windows-v1.3.0)의 `SurfLyrics-1.3.0-windows-x64-setup.exe`를 사용하면 개발 도구 없이 현재 사용자 계정에 설치할 수 있습니다. 설치 후 시작 메뉴에서 SurfLyrics를 실행하세요. 이전 PowerShell 설치본이 있으면 먼저 트레이에서 종료하고 설치된 앱에서 제거하세요. 개인 설정 파일은 유지됩니다.

WinGet 공개 카탈로그 등록 여부는 `winget search --id aloedawn.SurfLyrics --exact --source winget`으로 확인할 수 있습니다. 검색될 때는 `winget install --id aloedawn.SurfLyrics --exact --source winget`을 사용하세요. 로컬 매니페스트 사용이 허용된 PC에서는 릴리스의 WinGet 파일을 한 폴더에 풀고 `winget install --manifest .\winget`으로도 설치할 수 있습니다. 설치 경로는 `%LOCALAPPDATA%\Programs\SurfLyrics`로 고정됩니다.

### 소스에서 설치

저장소에서 직접 설치하려면 아래 [빌드와 검증](#빌드와-검증)의 도구를 먼저 준비하세요. 설치 스크립트는 `%LOCALAPPDATA%\Programs\SurfLyrics`에 앱을 설치하고 시작 메뉴 바로가기와 설치된 앱 항목을 등록합니다. 처음 설치할 때 로그인 시 실행을 원하지 않으면 `-SkipStartupUpdate`를 추가하세요. 업데이트할 때는 기존 선택을 유지합니다.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/install-windows.ps1
```

업데이트·제거 전에는 트레이 메뉴에서 앱을 종료하세요. 설치 폴더는 비어 있거나 SurfLyrics의 파일 목록과 SHA-256이 일치해야 합니다. 사용자가 추가하거나 수정한 파일이 있으면 작업이 중단되므로 그 파일을 먼저 별도 보관하세요. 연결된 폴더와 다른 앱이 등록한 경로는 사용하지 않습니다. 파일 목록을 지원하기 전의 설치본이 등록 정보와 일치하면 해당 폴더 전체를 `SurfLyrics.previous-…`로 보존하고 새 앱을 설치합니다. 이전 폴더의 제거 스크립트에는 원래 경로가 기록되어 있으니 실행하지 마세요.

등록에 실패하면 기존 폴더와 등록 정보를 복구합니다. 제거하려면 Windows의 **설치된 앱 → SurfLyrics → 제거**를 사용하세요. 개인 설정 파일은 유지됩니다.

수동 실행 시에는 배포 폴더 전체를 원하는 위치에 보관합니다. `SurfLyrics.exe`와 `Settings/` 폴더가 함께 있어야 합니다.

1. Spotify 또는 Apple Music 데스크톱 앱에서 음악을 재생합니다. Windows 미디어 컨트롤에 곡 정보를 제공하는 앱이어야 합니다.
2. `SurfLyrics.exe`를 실행합니다. 기본적으로 작업 표시줄에 가사를 표시하고 간주와 대기 상태에는 음표를 표시합니다.
3. 실행 중인 음악 앱이 없을 때는 SMTC 이벤트 대기 상태로 전환하여 불필요한 주기적 폴링을 멈추며, 재생 중에는 자체 재생 시계와 저빈도 동기화로 동작합니다.

설정창에 필요한 .NET과 Windows App SDK 런타임은 `Settings/`에 포함됩니다. 가사에는 **Pretendard JP 1.3.9 Light (굵기 300)**를 앱에 포함하여 사용합니다. 시스템 폰트 설치는 필요하지 않습니다.

가사 영역은 클릭이 아래 작업 표시줄로 통과하는 표시 전용입니다. **트레이 음표 아이콘을 우클릭**하면 설정·재생/일시정지·가사 다시 불러오기·종료 메뉴가 열립니다. 메뉴의 배경과 글자색은 Windows 앱의 밝은/어두운 테마를 함께 따르고 고대비 모드에서는 시스템 색상을 사용합니다.

표시줄 배경이 보이는 투명 창을 알림 영역 옆에 배치합니다. 기본 모니터의 위쪽/아래쪽 가로 작업 표시줄에 맞춰 이동하고 자동 숨김 또는 전체 화면 앱에서는 숨깁니다. 가사는 말줄임이나 고정 너비 제한 없이 전체를 렌더링합니다. 전환 중에는 알림 아이콘과 겹칠 수 있고 화면 경계 밖은 화면에 표시되지 않습니다. 보조 모니터 작업 표시줄은 현재 지원하지 않습니다.

## 설정

WinUI 3의 네이티브 ToggleSwitch·Slider·Button·ContentDialog와 Mica 배경을 사용합니다. Windows 테마가 컨트롤의 색상을 결정합니다. 설정창은 별도 프로세스로 실행되며 현재 사용자만 접근 가능한 임시 이름의 named pipe로 가사 앱과 연결됩니다.

가사 소스, 자동 Spotify 연결, 작업 표시줄 표시·글자 크기, 시간 보정(-5~+5초), Windows 로그인 시 실행을 설정할 수 있습니다. 시간 보정이 양수이면 가사가 더 일찍 표시됩니다. 로그인 시 실행은 가사 앱 실행 파일의 경로를 저장하므로 폴더를 옮겼다면 다시 설정하세요.

**가사 전환 시 페이드**는 기본적으로 켜져 있습니다. 새 가사와 실제 글자 너비는 즉시 교체되고, 이전 가사는 120ms 동안 사라지며 새 가사는 180ms 동안 나타납니다. 페이드를 끄거나 Windows의 애니메이션이 꺼져 있으면 글자와 위치가 즉시 바뀝니다.

이동은 macOS에서 측정한 response 0.5초·damping 0.8 스프링 모델을 사용합니다. 현재 왼쪽 위치에서 전체 새 가사를 렌더링하고, 길어지면 왼쪽으로, 짧아지면 오른쪽으로 이동합니다. 약 1.516%의 작은 오버슈트가 있고 정착 시간은 이동 거리에 따라 달라집니다. 전환 도중 다른 가사가 들어오면 현재 위치와 속도를 이어받으며 같은 가사는 애니메이션을 다시 시작하지 않습니다. 글자를 가로로 늘리거나 줄이지 않습니다.

120Hz 모델의 정착 판정과 화면 렌더링을 분리하고 프레임 사이의 위치를 계산합니다. 전환 중에만 별도 스레드가 `DwmFlush`로 화면 합성 주기에 맞춰 다음 프레임을 요청합니다. 실제 표시 속도는 주사율과 Windows 렌더링 성능에 따라 달라집니다. [Windows 애니메이션 검증](WINDOWS_ANIMATION.md)은 스프링 모델의 출처와 자동 검증 범위를 설명합니다.

설정은 `%LOCALAPPDATA%\SurfLyrics\settings.json`에 저장됩니다. 실제 가사, Spotify 쿠키와 접근 토큰은 파일에 저장하지 않습니다. Musixmatch 임시 토큰은 앱 메모리에만 보관합니다.

## 가사 소스와 Spotify 연결

켜진 소스를 **Spotify 클라이언트 → LRCLIB → Musixmatch** 순서로 확인합니다. 가사를 찾지 못하거나 요청이 실패하면 다음 소스로 넘어갑니다. 시간 정보가 없는 가사에는 시간을 만들지 않습니다. 곡 변경 시 이전 요청을 취소하고 이전 곡의 응답을 새 곡에 표시하지 않습니다.

LRCLIB와 Musixmatch는 Spotify 연결 준비 없이 사용할 수 있습니다. 제목·아티스트·길이·에디션을 확인하며 서로 다른 녹음이 모호하게 일치하면 선택하지 않습니다.

Spotify 자체 가사는 **설정 → Spotify 연결**로 준비합니다. 확인 후 현재 로그인된 Spotify를 `127.0.0.1:43827` 디버깅 연결로 실행합니다. Spotify가 다시 시작되면 음악이 멈출 수 있습니다. **Spotify 자동 연결**은 기본적으로 꺼져 있고 사용자가 허용하면 필요할 때 다시 시작합니다. 자동 재시도 간격은 최소 2분입니다.

일반 설치본과 **Microsoft Store 설치본**을 지원합니다. 일반 설치본은 실행 중인 앱 경로 또는 `%APPDATA%\Spotify\Spotify.exe`를 사용합니다. Store 설치본은 패키지를 찾고 Windows 앱 활성화 API의 기본 `Spotify` 진입점을 통해 실행합니다. 실행 파일 직접 호출이나 별도의 SpotifyLauncher 진입점은 사용하지 않습니다. 재시작 대상은 현재 세션에서 실행 경로가 확인된 Spotify 창입니다.

Windows 미디어 세션은 곡 ID를 제공하지 않습니다. Spotify의 현재 재생 링크가 곡을 가리키면 이를 사용하고, 앨범을 가리키면 현재 재생 컴포넌트의 제한된 상태에서 곡 ID를 확인합니다. 표시 제목·아티스트와 상태가 일치하고 곡 ID가 유일한 경우에만 가사를 요청합니다. React의 현재/대체 상태가 달라도 이전 곡을 선택하지 않도록 검증합니다.

가사 요청은 macOS와 같은 `SpotifyClientBridge.js`로 Spotify 내부의 인증된 클라이언트를 사용합니다. 인증은 Spotify 내부에 남고 곡 ID·검증용 메타데이터·시간이 있는 가사만 반환합니다. 내부 구조가 달라지거나 재생 정보를 확인할 수 없으면 다른 소스를 사용합니다.

디버깅 포트는 루프백에만 열려야 하며 외부 주소·다른 포트·다른 페이지·자격 증명이나 쿼리가 포함된 WebSocket은 거부합니다. 같은 PC의 다른 프로세스도 이 로컬 디버깅 연결에 접근할 수 있습니다. 자동 연결을 끄면 이후 자동 재시작을 중단하고 Spotify를 완전히 종료하면 연결도 닫힙니다.

## 빌드와 검증

Windows x64에서 다음 도구를 준비하세요.

- Rust stable MSVC와 `x86_64-pc-windows-msvc` 대상
- Visual Studio Build Tools의 x64 C++ 도구와 Windows 10/11 SDK. 리소스 컴파일러를 자동으로 찾지 못하면 환경 변수 `RC`에 `rc.exe` 경로를 지정하세요.
- 설정창을 빌드할 .NET 10 SDK, 검사에 사용할 Node.js 및 PowerShell

```powershell
pwsh -File scripts/test-windows.ps1
pwsh -File scripts/build-windows.ps1 -Run
```

도구가 PATH에 없으면 `-Dotnet C:\path\to\dotnet.exe` 및 `-Cargo C:\path\to\cargo.exe`를 사용하세요. 기본 배포 폴더는 `build/windows/win-x64/`이며, 기존 빌드에 파일 목록이 없으면 `-OutputDirectory`로 새 폴더를 지정하세요. 가사 앱, WinUI 3 설정 앱과 런타임, 라이선스와 이 안내가 포함됩니다.

설치·제거 보호 동작만 확인하는 `pwsh -File scripts/test-windows-package.ps1`는 임시 디렉터리와 모의 등록 정보만 사용합니다.

회귀 검사는 LRC 시간·간주·탐색, 후보 매칭, 응답·루프백 검증, 소스 우선순위·실패 대체·캐시·취소, 재생 시간 계산, 공유 Spotify 브리지와 Windows 곡 ID 추출을 확인합니다. 설정 앱의 WinUI 3 빌드도 검증합니다.

`SurfLyrics.exe --diagnostics C:\path\result.json`은 실제 UI·트레이·작업 표시줄·설정 앱과 Windows 미디어 API를 확인한 뒤 종료합니다. 곡명·가사·인증 정보는 진단 결과에 기록하지 않습니다. `taskbarRenderError`는 렌더링에 실패한 경우 HRESULT를 기록합니다.

### CPU와 메모리 측정

측정 전에 설정창을 닫고 앱이 안정된 상태가 될 때까지 기다리세요. 아래 명령은 현재 실행 중인 앱만 읽습니다. `-Scenario`는 측정 조건을 표시하는 이름이며 재생에는 영향을 주지 않습니다.

```powershell
pwsh -File scripts/benchmark-windows.ps1 -Scenario Playback -Seconds 120
```

대기 상태는 `Idle`, 곡 전환 중에는 `TrackChanges`로 기록하세요. CPU는 한 코어 기준이며, 작업 집합(Working Set)에는 공유 메모리가 포함되고 프로세스 전용 커밋 크기(Private Bytes)에는 디스크로 이동한 메모리가 포함될 수 있습니다.

### 아이콘

트레이 아이콘에는 macOS 앱의 컬러 파도·음표 디자인을 적용했고 16/20/24/32/40/48/64/128/256px 이미지를 포함했습니다. 원본 SVG로 다시 생성하려면 Windows에서 `scripts/build-windows-icon.ps1`을 실행하세요. `--diagnostics` 결과의 `trayIconColored`는 트레이에 로드한 아이콘의 색상을 확인합니다.

Spotify의 비공개 클라이언트 구조는 업데이트로 바뀔 수 있습니다. 전체 음악 카탈로그와 이후 버전의 호환성은 검증 범위에 포함되지 않습니다.

## 라이선스

기존 프로젝트와 동일한 [GNU GPL v3](../LICENSE)입니다. Pretendard JP는 SIL Open Font License 1.1로 배포하며 `Pretendard-JP-LICENSE.txt`를 함께 제공합니다.
