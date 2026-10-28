# remote-cl 아키텍처 (초안)

원격 Linux 서버에서 실행 중인 Claude Code를 macOS / Windows / iOS 클라이언트에서 채팅형 UI로 사용한다.

- 서버: Go 단일 바이너리 데몬 (`rcld`)
- 클라이언트: Flutter (macOS, Windows, iOS)
- 과금: Agent SDK / `claude -p`를 쓰지 않는다. 실제 대화형 `claude` TUI를 PTY에서 실행하므로 일반 터미널에서 쓸 때와 똑같이 구독 사용량으로 계산된다.

## 1. Claude Code 구동 방식 (Orca 방식 참고)

Orca(stablyai/orca)의 모바일 Chat UI는 "데스크톱 세션 위의 뷰"다. 별도 에이전트를 돌리지 않고 다음 세 가지를 조합한다.

| 채널 | 방향 | 용도 |
|---|---|---|
| PTY | 데몬 → claude | 실제 대화형 `claude` 프로세스 실행. 프롬프트 입력, ESC(중단), 키 입력 |
| Hooks | claude → 데몬 | `SessionStart`, `UserPromptSubmit`, `Stop`, `PermissionRequest`, `Pre/PostToolUse`, `SubagentStart/Stop`, `PostCompact` 등 생명주기 이벤트 |
| Transcript JSONL | claude → 데몬 | `SessionStart` 훅이 넘겨주는 `transcript_path`를 tail해서 user/assistant/tool_use/tool_result 블록을 구조화된 채팅 메시지로 변환 |
| statusLine | claude → 데몬 | 모델, 컨텍스트, rate limit 정보 |

Orca 대비 개선점:

- **전역 설정을 오염시키지 않는다.** Orca는 `~/.claude/settings.json`에 훅을 주입한다. 우리는 세션마다 `claude --settings <rcld가 생성한 json>`으로 훅을 넘겨서, 사용자가 직접 실행하는 claude에는 영향을 주지 않는다.
- **권한 요청을 블로킹 훅으로 처리한다.** `PermissionRequest` 훅이 데몬의 unix socket에 요청하고 클라이언트 응답(allow/deny)을 기다렸다가 결정 JSON을 반환한다. TUI 화면을 키 입력으로 조작하지 않으므로 안정적이다. 타임아웃이 나면 훅이 응답 없이 종료되고 TUI의 기본 프롬프트로 넘어간다.
- 훅 전송은 TCP 포트 + 토큰 방식 대신 `0600` 권한의 unix socket을 쓴다.

입력 주입:
- 프롬프트: bracketed paste(`ESC[200~ … ESC[201~`)로 보낸 뒤 `\r`
- 중단: `ESC`
- 슬래시 커맨드(`/compact`, `/model` 등)도 같은 경로로 보낸다

알려진 한계:
- transcript는 메시지 단위로 기록되므로 토큰 단위 스트리밍은 불가능하다. 응답은 블록 단위로 나타난다. 진행 상태는 훅 이벤트와 PTY 활동으로 "생각 중…"을 표시한다.
- AskUserQuestion 같은 TUI 전용 인터랙션은 PreToolUse 훅으로 감지하고 답변을 PTY 키 입력으로 보낸다. 실제 동작은 검증이 필요하다.
- 비상용으로 클라이언트에 원시 터미널 뷰(xterm)를 제공한다. PTY 출력을 그대로 스트리밍한다.

## 2. 프로젝트 / 세션 모델

```
Project  { id, name, path, createdAt }             // 서버의 git repo 또는 디렉터리 등록
Session  { id, projectId|null, cwd, claudeSessionId, state, title, createdAt }
```

- 여러 프로젝트를 등록하고 각 프로젝트에서 세션을 여러 개 동시에 실행할 수 있다.
- **임시(scratch) 세션**: `projectId = null`. `~/.local/share/rcld/scratch/<id>/` 아래 빈 디렉터리에서 실행한다. 보존 기간(기본 7일)이 지나면 삭제한다. 나중에 "프로젝트로 승격"해서 디렉터리를 원하는 경로로 옮길 수 있다.
- 세션 재개: transcript가 남아 있으므로 데몬이 재시작되면 `claude --resume <claudeSessionId>`로 다시 띄운다.
- (추후) 프로젝트 안에서 git worktree를 세션별로 자동 생성하는 옵션

상태 저장: SQLite (`modernc.org/sqlite`, cgo 없음)

## 3. 네트워크: 포트 포워딩 없이 접속

서버가 **아웃바운드로만** 연결하는 cloudflared 터널을 기본으로 쓴다. 데몬이 `cloudflared`를 하위 프로세스로 관리한다.

| 모드 | 설정 | URL | 비고 |
|---|---|---|---|
| `quick` (기본) | 계정 불필요 | `*.trycloudflare.com`, 재시작할 때마다 바뀜 | 바로 시작할 수 있다. URL이 바뀌면 재페어링 또는 아래 rendezvous가 필요하다 |
| `named` | Cloudflare 계정 + 도메인, `cloudflared tunnel login` | 고정 (`rcl.example.com`) | 상시 운영 권장. Cloudflare Access 추가 가능 |
| `direct` | 없음 | LAN/Tailscale IP:port | Tailscale 사용자용 |

quick 모드에서 URL이 바뀌는 문제는 다음 순서로 대응한다.
1. MVP: 서버 콘솔과 CLI(`rcld pair`)가 새 QR/URL을 출력한다.
2. 추후: 무료 Cloudflare Worker + KV에 `serverId → 현재 URL`(서명된 레코드)을 게시하는 아주 작은 rendezvous를 둔다. 클라이언트는 serverId만 알면 된다.

### 보안

터널을 쓰면 인터넷에 공개되므로 TLS만으로는 충분하지 않다. Cloudflare가 TLS를 종단하기 때문이다.

- **페어링**: 서버가 Ed25519 키쌍을 만들고, QR에 `{url, serverPubKey, 1회용 페어링 코드(5분 만료)}`를 담는다. 클라이언트는 자기 키쌍을 만들어 공개키를 등록한다.
- **E2E 암호화**: WebSocket 위에 Noise `IK` 핸드셰이크(`flynn/noise`, Dart는 `cryptography` 패키지)를 얹는다. Cloudflare는 암호문만 볼 수 있다. 등록되지 않은 디바이스 키는 핸드셰이크 단계에서 차단된다.
- 디바이스 목록 조회와 폐기: `rcld devices list|revoke`
- 데몬은 `127.0.0.1`에만 바인드한다(direct 모드는 예외).

## 4. 프로토콜

WebSocket 하나에 JSON 프레임(Noise로 암호화)을 주고받는다. 요청/응답은 `id`로 매칭하고, 서버 이벤트는 `seq`로 순서를 매긴다.

```
C→S  project.list / project.add / project.remove
C→S  session.list / session.create {projectId|null} / session.resume / session.kill
C→S  session.subscribe {sessionId, sinceSeq}     // 재접속 시 누락 이벤트 재전송
C→S  session.input {text} / session.interrupt / session.key {seq}
C→S  permission.respond {requestId, behavior: allow|deny, message?}
C→S  terminal.attach / terminal.resize {cols, rows}
S→C  event {sessionId, seq, kind: message|tool_use|tool_result|status|permission_request|stop|error, ...}
S→C  terminal.data (base64)
```

## 5. iOS 특이사항

- 백그라운드로 가면 WebSocket이 끊긴다. 포그라운드로 돌아오면 `sinceSeq`로 다시 동기화한다.
- 작업 완료나 권한 요청 알림은 APNs가 필요하다. 데몬이 사용자 본인의 APNs `.p8` 키로 직접 발송한다(Apple Developer 계정 필요). 키가 없으면 알림을 끈다.

## 6. 저장소 구조 (예정)

```
server/                Go 데몬 rcld
  cmd/rcld/
  internal/pty/        creack/pty 기반 claude 프로세스 관리
  internal/hooks/      훅 설정 생성 + unix socket 수신 (훅 스크립트도 rcld 자신: `rcld hook <event>`)
  internal/transcript/ JSONL tail & 파서
  internal/store/      SQLite
  internal/tunnel/     cloudflared 관리
  internal/secure/     페어링, Noise
  internal/api/        WebSocket 프로토콜
client/                Flutter 앱
docs/
```

## 7. 마일스톤

1. **M1 — 서버 코어**: PTY로 claude 실행, `--settings` 훅 연결, transcript 파싱, 로컬 WebSocket(평문, localhost). CLI 테스트 클라이언트로 검증
2. **M2 — Flutter 채팅 UI**: 프로젝트/세션 목록, 채팅, 권한 승인, scratch 세션 (macOS에서 먼저)
3. **M3 — 원격**: cloudflared quick/named, QR 페어링, Noise E2E
4. **M4 — 다듬기**: Windows/iOS 빌드, 터미널 뷰, APNs, rendezvous, worktree
