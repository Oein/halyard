# remote-cl

Linux 서버에서 실행 중인 **Claude Code**를 macOS · Windows · iOS 앱 **Halyard**에서 채팅 화면으로 쓰는 도구입니다.

- **API 크레딧을 쓰지 않습니다.** Agent SDK나 `claude -p`를 쓰지 않고, 서버에서 평소처럼 대화형 `claude`를 실행합니다. 사용량은 터미널에서 직접 쓸 때와 똑같이 구독 한도에서 차감됩니다.
- **포트 포워딩이 필요 없습니다.** 서버가 cloudflared 터널로 바깥쪽 연결만 엽니다. Tailscale 같은 직접 연결도 지원합니다.
- **종단 간 암호화를 합니다.** 앱과 서버 사이는 Noise 프로토콜(IK)로 암호화합니다. 중간의 터널(Cloudflare)은 내용을 볼 수 없습니다.
- **Claude Code만을 위한 것이 아닙니다.** Codex를 비롯해 서버에 설치된 다른 코딩 에이전트로도 세션을 만들 수 있고, Claude Code가 없어도 서버가 동작합니다. Codex와 [pi](https://github.com/badlogic/pi-mono)는 터미널뿐 아니라 채팅 화면으로도 씁니다. pi는 sailboat가 넣는 extension으로 권한 모드에 맞춰 도구 실행을 앱에서 승인받습니다(자동 모드는 편집 자동 허용과 같고, 계획 모드는 읽기만 허용합니다). pi의 모델과 사고 수준은 앱에서 바꾸고, 슬래시 명령(pi 내장 명령, 프롬프트, 스킬)도 입력창에서 고를 수 있습니다. 되감기는 대화만 되돌립니다.
- **[사용자 플러그인](docs/PLUGINS.md)** 으로 에이전트 실행 방식과 프로젝트 탐색 화면을 바꿀 수 있습니다. 서버에 설치한 뒤 기기별로 설정에서 켭니다.
- **여러 프로젝트와 임시 세션을 지원합니다.** 프로젝트마다 세션을 여러 개 동시에 돌릴 수 있고, 프로젝트 없이 바로 쓰는 scratch 세션도 있습니다. scratch 세션은 나중에 프로젝트로 전환할 수 있습니다.
- **권한 요청과 질문에 앱에서 답합니다.** 도구 실행 허용·거부, AskUserQuestion 답변, "항상 허용" 규칙을 모두 앱에서 처리합니다.
- **원시 터미널 화면도 있습니다.** 채팅 화면으로 안 되는 조작은 터미널 화면에서 직접 할 수 있습니다.
- **권한 모드를 앱에서 바꿉니다.** 매번 묻기·편집 자동 허용·계획·자동에 더해 권한 건너뛰기(bypass)까지 세션 중에 전환합니다. bypass 세션은 빨간 방패로 표시됩니다.
- **세션별 worktree를 씁니다.** Claude Code의 `claude -w`로 세션마다 격리된 브랜치에서 작업할 수 있고, 프로젝트별로 기본값을 정할 수 있습니다.
- **Docker 모드가 있습니다.** 서버 설정에서 켜면 세션마다 컨테이너를 따로 띄워 실행합니다. 서버에는 프로젝트 파일만 두고, 개발 환경은 프로젝트의 `Sailfile`(Dockerfile 문법)로 정합니다. Sailfile이 없으면 앱에서 템플릿을 고르거나 직접 작성합니다.
- **GitHub에서 바로 clone합니다.** 서버의 `gh` 로그인으로 저장소 목록을 보여주고 clone합니다. 앱은 GitHub 토큰을 받지 않습니다.
- **세션이나 프로젝트 하나만 공유합니다.** 서버 전체를 넘기지 않고, 고른 세션이나 프로젝트만 다른 사람에게 보여 줍니다. 받는 사람은 링크를 브라우저에서 바로 열거나(같은 앱이 웹으로 뜹니다) Halyard 앱에 추가합니다. 보기 전용 · 승인 불가(메시지만) · 전체 권한(승인·터미널·`!` 명령) 중에서 고르고, 언제든 끝낼 수 있습니다.
- **PC 우선 화면입니다.** 다크 테마 3단 레이아웃(프로젝트 트리 · 세션 탭 · 정보 패널), ⌘K 명령 팔레트, 단축키를 갖췄고 폰에서도 같은 화면을 씁니다.

```
 ┌──────────── 앱 (Flutter) ────────────┐            ┌──────────────── Linux 서버 ─────────────────┐
 │ macOS · Windows · iOS                │            │ Sailboat (Go)                               │
 │  채팅 · 권한 카드 · 터미널            │◀══ Noise ══▶│  ├─ PTY ── claude (대화형 TUI)              │
 └──────────────────────────────────────┘  over WSS  │  ├─ hooks ◀─ sailboat hook <Event> (unix sock) │
                     ▲                               │  ├─ transcript JSONL tail → 채팅 타임라인    │
                     │      cloudflared 터널          │  └─ cloudflared (아웃바운드 전용)            │
                     └────── *.trycloudflare.com ────┘                                             │
                                                     └─────────────────────────────────────────────┘
```

## 빠른 시작

서버(Linux):

```sh
git clone <this repo> remote-cl && cd remote-cl
./scripts/install.sh          # sailboat 빌드·설치, cloudflared 설치, systemd 사용자 서비스 등록
sailboat pair                     # QR 코드와 rcl:// 링크 출력 (5분간 유효)
```

앱: `client/`를 각 플랫폼용으로 빌드한 뒤 QR을 스캔하거나 링크를 붙여 넣습니다. 자세한 내용은 [docs/SETUP.md](docs/SETUP.md)에 있습니다.

## 저장소 구성

| 경로 | 내용 |
|---|---|
| `server/` | `sailboat` 데몬 (Go). 세션 실행, 훅, transcript, API, 터널, 푸시 |
| `client/` | Flutter 앱 Halyard (macOS, Windows, iOS. 개발용으로 Linux 데스크톱도 지원) |
| `rendezvous/` | (선택) quick 터널 주소가 바뀌어도 앱이 서버를 다시 찾게 해 주는 Cloudflare Worker |
| `docs/` | [ARCHITECTURE](docs/ARCHITECTURE.md) · [PROTOCOL](docs/PROTOCOL.md) · [SETUP](docs/SETUP.md) |
| `scripts/install.sh` | 서버 설치 스크립트 |

## 개발

```sh
make test          # Go 테스트(가짜 claude로 하는 종단 간 테스트 포함) + Flutter 테스트 + Dart↔Go 상호운용 테스트
make sailboat          # server/sailboat 빌드
make web sailboat      # 공유 링크를 브라우저에서 여는 웹 앱(Flutter web)까지 넣어 빌드
make web release   # linux/amd64, linux/arm64 바이너리를 dist/에 생성 (web을 빼면 웹 앱 없이 빌드)
```

테스트는 실제 `claude` 대신 가짜 claude(`server/e2e/fakeclaude_test.go`)를 씁니다. 그래서 테스트를 돌려도 구독 사용량이 들지 않습니다.

## 릴리즈

새 버전을 만들 때 아래 순서로 진행하고, 모든 CI와 플랫폼 빌드가 성공했는지 확인합니다.

1. 변경 사항을 커밋하고 기본 브랜치 `main`에 푸시합니다. push-trigger CI의 서버 검사와 클라이언트 검사가 모두 성공해야 합니다.
2. 다음 버전 태그를 생성해 푸시합니다. 예를 들어 `git tag v0.8.58 && git push origin main v0.8.58`처럼 실행합니다.
3. Linux 서버 바이너리를 `make release`로 빌드합니다. 결과물은 `dist/sailboat-linux-amd64`와 `dist/sailboat-linux-arm64`입니다.
4. GitHub 릴리즈와 바이너리를 게시합니다. `gh release create v0.8.58 dist/sailboat-linux-amd64 dist/sailboat-linux-arm64 --repo Oein/halyard --title 'v0.8.58' --notes '변경 내용'` 형식을 사용합니다.
5. GitHub Actions에서 릴리즈 태그로 **macOS DMG**, **Windows**, **iOS unsigned IPA**를 실행하고 성공한 산출물을 내려받습니다. Windows를 `main`에서 실행할 때는 `release_ref`에 릴리즈 태그를 입력합니다.
6. 릴리즈 태그에서 `cd client && flutter build apk --release $(../scripts/app_version.sh)`로 Android APK를 빌드합니다. `build/app/outputs/flutter-apk/app-release.apk`를 `Halyard-<버전>.apk`로 복사합니다.
7. Windows ZIP과 설치 프로그램, macOS DMG, iOS IPA, Android APK를 `gh release upload`로 같은 릴리즈에 첨부합니다. `gh release view`에서 플랫폼별 파일이 모두 있는지 확인합니다.

`make release`는 `server/go.mod`의 Go 버전을 사용합니다. 로컬 Go 설치가 해당 버전을 자동으로 받지 못하면 Go toolchain 다운로드를 확인하고, 성공한 뒤 릴리즈를 만듭니다.
