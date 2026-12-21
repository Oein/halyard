# remote-cl 아키텍처

원격 Linux 서버에서 실행 중인 Claude Code를 macOS / Windows / iOS 클라이언트에서 채팅형 UI로 사용합니다.

- 서버: Go 단일 바이너리 데몬 `sailboat` (`server/`)
- 클라이언트: Flutter (`client/`)
- 과금: Agent SDK / `claude -p`를 쓰지 않습니다. 대화형 `claude` TUI를 PTY에서 실행하므로, 터미널에서 직접 쓸 때와 똑같이 구독 사용량으로 계산됩니다. 예외는 사용량 조회뿐입니다. 열린 세션이 없을 때 계정마다 `claude -p /usage`를 실행하는데, 모델 호출이 없는 로컬 명령이라 비용이 들지 않습니다(없는 모델 이름을 줘서, 이 명령을 모르는 구버전이 프롬프트를 보내지 못하게 합니다).

## 1. Claude Code 구동 방식

Orca(stablyai/orca)에서 가져온 방식입니다. 별도의 에이전트를 두지 않고, 실제 TUI 위에 뷰를 얹습니다.

| 채널 | 방향 | 구현 |
|---|---|---|
| PTY | sailboat → claude | `internal/claude/process.go`: `creack/pty`, 512 KB 스크롤백(버퍼는 약 1 MB), bracketed paste, 키 입력 |
| Hooks | claude → sailboat | `internal/hooks`: 세션별 `settings.json`을 `claude --settings`로 전달. 훅 명령은 `sailboat hook <Event>`이고, unix socket(0600)으로 데몬에 보냄 |
| Transcript | claude → sailboat | `internal/claude/transcript.go`: `~/.claude/projects/<cwd 키>/<id>.jsonl`을 250 ms 간격으로 읽어 이벤트로 바꿈 |
| statusLine | claude → sailboat | `sailboat statusline`: 모델, 컨텍스트 사용량, rate limit을 `SessionInfo.status`로 전달 |

### 세션 실행

1. 데몬이 uuid를 만들고 `claude --session-id <uuid> --settings <세션 설정 파일> [--permission-mode …] [--model …]`을 PTY에서 실행합니다. 재개할 때는 `--resume <uuid>`를 씁니다(세션 ID는 그대로 유지됩니다).
2. 환경변수 `RCLD_SOCK`, `RCLD_SESSION`, `RCLD_TOKEN`을 넘깁니다. 훅은 이 토큰으로 자신이 어느 세션 소속인지 증명합니다.
3. 상위 Claude Code 세션에서 상속된 변수(`CLAUDE_CODE_SESSION_ID` 등)는 제거합니다. 이 변수가 남아 있으면 claude가 transcript를 쓰지 않습니다.
4. 사용자의 전역 `~/.claude/settings.json`은 건드리지 않습니다.

### 권한 요청과 질문

`PermissionRequest` 훅이 블로킹으로 동작합니다.
- 훅 프로세스는 데몬의 응답을 기다립니다. 데몬은 클라이언트에 `permission.request`를 푸시하고, 답이 오면 다음 JSON을 돌려줍니다.
  ```json
  {"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow|deny", …}}}
  ```
- **AskUserQuestion**도 같은 경로로 처리합니다. `decision.updatedInput.answers = {"질문": "선택지"}`로 답합니다(스파이크에서 확인했습니다).
- `permission_suggestions`를 `updatedPermissions`로 돌려주면 "항상 허용"이 됩니다.
- 클라이언트가 `terminal`로 답하거나 시간이 초과되면 `{}`를 반환합니다. 그러면 TUI의 기본 프롬프트가 뜹니다.
- 사용자가 터미널에서 직접 답하거나 Esc를 누르면 claude가 훅을 끊습니다. 데몬은 소켓이 닫힌 것을 보고 요청을 정리합니다.

### 화면 감지

훅으로 알 수 없는 것은 **폴더 신뢰(trust) 대화상자** 하나뿐입니다.
- `Screen`이 PTY 출력에서 이스케이프 시퀀스와 공백을 지우고 "Yes,Itrustthisfolder"라는 문구를 찾습니다.
- 대화상자의 기본 선택은 "No, exit"입니다. 그래서 바로 Enter를 보내지 않고, 화면에서 `❯Yes`가 선택된 것을 확인한 뒤에만 Enter를 보냅니다.
- `autoTrust`가 꺼져 있으면 클라이언트에 `kind: "trust"` 요청으로 묻습니다.

### 권한 모드와 bypass

- 화면 하단 표시(`⏸ manual mode on`, `⏵⏵ accept edits on`, `⏸ plan mode on`, `⏵⏵ bypass permissions on`, `⏵⏵ auto mode on`)를 `Screen`이 계속 읽어 현재 모드를 압니다.
- `session.setMode`는 표시가 원하는 모드가 될 때까지 Shift+Tab을 보냅니다. 순환 순서는 default → acceptEdits → plan → bypass → auto입니다.
- bypass를 순환에 넣으려고 모든 세션을 `--allow-dangerously-skip-permissions`로 시작합니다. root일 때는 `IS_SANDBOX=1`을 붙이고, 세션 설정에 `skipDangerousModePermissionPrompt`를 넣습니다.

### worktree 세션

- `claude --worktree <이름>`으로 시작하면 Claude Code가 `<프로젝트>/.claude/worktrees/<이름>`과 `worktree-<이름>` 브랜치를 만듭니다.
- `-w`는 신뢰하지 않은 폴더를 거부합니다. 그래서 Sailboat가 `~/.claude.json`의 신뢰 기록을 확인하고, 없으면 claude를 한 번 띄워 trust 대화상자를 수락합니다(`claude.EnsureTrusted`).
- SessionStart 훅의 `cwd`로 세션 경로를 worktree로 바꿉니다. 재개는 그 안에서 `--resume`으로 합니다.
- 세션을 삭제하면 `git worktree remove --force --force`로 폴더를 지우고 브랜치는 남깁니다.

### Docker 모드

앱에서 켜는 서버 설정입니다(`state.json`의 `dockerMode`, `server.setDockerMode`). 켜진 동안 만든 세션은 `Session.Docker`로 기록되어, 이후에도 컨테이너에서 실행됩니다. 사용법은 [SETUP](SETUP.md)의 "Docker 모드"에 있습니다.

- 데몬은 docker를 직접 몰지 않습니다. 세션의 PTY에서 claude 대신 `sailboat sail <spec>`(`internal/sail`)을 실행합니다. 이 래퍼가 그 터미널에서 ① 프로젝트의 `Sailfile`로 `docker build`, ② `docker create`/`start`, ③ `docker exec -it … claude …`를 차례로 합니다. 빌드 출력이 세션 터미널에 그대로 보이고, 오래 걸려도 데몬은 막히지 않습니다. PTY, 화면 감지, 키 입력은 일반 모드와 같은 경로를 씁니다.
- 래퍼는 단계마다 데몬에 알립니다(`ipc.OpSail`: `build` → `start` → `run`). `run` 전에는 `SessionInfo.preparing`이 채워지고, 첫 프롬프트와 "15초 뒤 준비된 것으로 간주" 타이머는 `run`을 기다립니다.
- 컨테이너의 PID 1은 마운트된 `sailboat sail-idle`입니다(이미지의 ENTRYPOINT는 무시). 아무것도 하지 않고 고아 프로세스만 거둡니다. claude는 `docker exec`로 들어가므로 컨테이너가 세션보다 오래 남아 재개 때 다시 쓰입니다.
- 컨테이너에는 무엇으로 만들었는지의 해시(`sailboat.spec` 라벨: Sailfile 내용, 마운트, 네트워크, `runArgs`)를 붙입니다. 시작할 때 해시가 같으면 빌드 없이 `docker start`만 하고, 다르면 지우고 다시 만듭니다.
- 경로는 모두 서버와 같게 마운트합니다. 그래서 훅 명령(`<sailboat 경로> hook …`), transcript 경로(`~/.claude/projects/<cwd 키>/…`), 첨부 파일 경로, worktree 경로가 일반 모드와 똑같고, 데몬 쪽 코드는 컨테이너를 의식하지 않습니다.
- 컨테이너에 주는 소켓은 `hook/rcld.sock` 하나입니다. 훅·상태줄·MCP·단계 보고만 받고, 제어 소켓(`rcld.sock`)의 페어링·기기 관리는 받지 않습니다.
- Codex 세션도 같은 래퍼로 실행합니다(`sailCodex`). npm의 `codex`는 Node 스크립트라서, 그것이 실행하는 네이티브 바이너리(패키지의 `vendor/<triple>/bin/codex`, 정적 링크)를 찾아 그 폴더를 마운트하고 `CODEX_HOME`으로 `~/.codex`를 같은 경로에 둡니다. rollout 파일이 서버의 평소 위치에 쓰이므로 transcript 추적, 훅, `agents.Trust`가 일반 모드와 같습니다. Codex의 bwrap 샌드박스 때문에 컨테이너를 `seccomp=unconfined`로 만듭니다. 화면으로 상태를 읽는 로직은 `run` 단계 전의 출력(빌드)을 무시합니다.
- Linux가 아닌 호스트(macOS)에서는 컨테이너가 호스트의 소켓도 실행 파일도 쓸 수 없습니다(`Manager.SetForeign`). 그래서 ① 훅 통로가 TCP입니다: 데몬이 `127.0.0.1`의 임의 포트에서 훅 소켓과 같은 핸들러를 열고(`ipc.ServeTCP`), 링크의 소켓 자리에 `tcp:host.docker.internal:<포트>`를 넣습니다(`ipc.Call`이 접두사를 보고 TCP로 접속). ② 컨테이너의 sailboat는 Linux 빌드입니다: 앱에 번들된 `sailboat-linux-<arch>`를 데이터 폴더로 복사해, 호스트의 sailboat 경로에 마운트합니다(훅 명령의 경로가 그대로 맞습니다). ③ Claude Code와 Codex는 호스트와 같은 버전의 Linux 빌드를 래퍼가 내려받습니다(`sail.Fetch`, 단계 `fetch`). ④ 네트워크 기본값이 bridge입니다.
- 컨테이너가 호스트의 네트워크를 쓰지 않을 때 포트 포워딩은 `docker exec -i <컨테이너> sailboat dial <포트>`의 입출력을 연결로 씁니다(`sail.DialIn`, `Manager.DialContainer`). 호스트의 포트에 아무것도 없을 때만 시도하고, 그 포트를 공유한 세션의 컨테이너부터 봅니다.
- 세션이 끝나면 래퍼가 `docker stop`을 하고, 래퍼가 강제 종료된 경우를 대비해 데몬도 한 번 더 합니다. 데몬이 시작할 때는 이전 실행이 남긴(`sailboat.data` 라벨이 자기 데이터 폴더인) 컨테이너를 멈춥니다.

### Claude 계정

로그인을 여러 개 두고 세션마다 고릅니다(`internal/session/accounts.go`, `internal/claude/{account,auth}.go`, 프로토콜은 [PROTOCOL](PROTOCOL.md) 8절).

- 서버에 원래 있던 로그인이 첫 계정(`main`)입니다. 폴더도 환경 변수도 바꾸지 않으므로 계정을 추가하지 않은 서버는 전과 똑같이 동작합니다.
- 추가한 계정은 `~/.local/share/rcld/accounts/<id>/`(0700)를 `CLAUDE_CONFIG_DIR`로 씁니다. 로그인(`.credentials.json`)과 `.claude.json`만 계정마다 따로이고, 설정·skill·플러그인·`projects`(transcript) 등은 원래 설정 폴더로 가는 심볼릭 링크입니다. 그래서 어느 계정으로 resume해도 같은 대화가 이어집니다. 다만 Claude Code(2.1.353에서 확인)는 다른 계정으로 시작한 대화를 resume하면 새 계정으로 복사할지 먼저 묻습니다. 이 대화상자는 `ParseAccountMenu`가 읽어 앱에 선택 요청으로 띄우고, 기록을 새 계정과 공유하는 일이므로 대신 답하지 않습니다. 무엇을 공유하는지는 `sharedDirs`·`sharedFiles`에 있고, 목록에 없는 것은 공유하지 않습니다.
- `.claude.json`에는 로그인 정보가 섞여 있어 링크하지 않습니다. 세션을 시작할 때 MCP 서버, 폴더 신뢰 같은 항목만 골라 옮깁니다(`SyncAccountConfig`).
- 채택하지 않은 방법: `.credentials.json`을 바꿔치기하면 실행 중인 세션까지 다른 계정으로 넘어갑니다. 설정 폴더를 함께 쓰고 로그인 저장소만 나누면(`CLAUDE_SECURESTORAGE_CONFIG_DIR`) 토큰과 `.claude.json`의 계정 정보가 어긋납니다.
- 로그인은 `claude auth login`을 실행해 URL을 앱에 보내고 코드를 표준 입력으로 넣습니다. 토큰은 Claude Code가 저장하고 갱신하며, Sailboat는 읽어서 보내거나 기록하지 않습니다.
- 계정은 claude 프로세스가 시작할 때 정해집니다. 기본 계정을 바꿔도 실행 중인 세션은 그대로이고, 세션을 옮길 때는 쉬고 있는 세션만 다시 시작합니다. 한도에 닿았을 때 자동으로 바꾸는 기능은 없습니다.
- 계정은 앱에서 끌 수 있습니다(`Account.Disabled`, `account.setDisabled`). `main`도 됩니다. 로그인은 건드리지 않으므로 서버 터미널의 claude는 그대로 씁니다. 켜 둔 계정은 하나 이상 남고, 기본 계정은 꺼진 계정이 될 수 없습니다. 꺼진 계정에서 돌던 세션은 끝날 때까지 두고, 다음에 시작할 때(`enabledAccount`) 기본 계정으로 옮깁니다.
- Claude Code는 링크를 거치는 경로를 자기 폴더 밖으로 보고 권한을 묻습니다. 그래서 추가한 계정의 세션에는 메모리 위치(`autoMemoryDirectory`)를 실제 경로로 주고, 긴 도구 결과를 읽을 수 있게 허용 규칙을 더합니다. 계획 파일(`plans`)은 링크하지 않고 계정마다 둡니다.
- 한계: MCP 서버의 OAuth 로그인은 계정마다 따로 해야 하고, 원래 계정에서 지운 MCP 서버는 추가한 계정에 남습니다. Windows 서버에서는 심볼릭 링크 권한 때문에 쓸 수 없습니다. macOS에서는 로그인이 키체인에 설정 폴더별로 저장됩니다.

### 입력

- 프롬프트는 `ESC[200~ … ESC[201~`(bracketed paste)로 보내고, 150 ms 뒤에 `\r`을 따로 보냅니다.
- 한 줄짜리 슬래시 커맨드는 붙여넣기 대신 직접 타이핑합니다. 그래야 커맨드 메뉴가 인식합니다.
- 중단은 Esc입니다.

### 터미널 출력

- PTY를 읽는 루프는 출력을 프로세스의 버퍼(약 1 MB)에 넣고 바로 다음을 읽습니다. 화면 감지(`watchScreen`)는 별도 goroutine에서 순서대로 처리합니다.
- attach한 클라이언트는 버퍼를 각자의 속도로 읽습니다(`claude.Follower`, `internal/api/terminal.go`). 연결이 다음 메시지를 보낼 수 있을 때 그동안 쌓인 출력을 한꺼번에 가져가므로, 느린 클라이언트가 claude나 다른 클라이언트를 막지 않고 클라이언트별 대기열도 없습니다.
- 버퍼에 남은 것보다 더 뒤처진 클라이언트는 끊지 않고 최근 512 KB로 건너뜁니다(`reset: true`).
- 터미널 출력은 응답·푸시와 번갈아 보냅니다. 앱이 처리했다고 확인하지 않은 출력은 256 KB까지만 내보냅니다([PROTOCOL](PROTOCOL.md) 1절의 4).
- 다른 기기에서 직접 들어온 TCP 연결은 커널에 쌓아 두는 미전송 데이터를 16 KiB로 제한합니다(`TCP_NOTSENT_LOWAT`, `cmd/sailboat/unsent*.go`). 느리거나 패킷 손실이 많은 회선에서 커널 버퍼에 수백 KB가 쌓이면, 키 입력의 에코와 응답, ping이 그 뒤에서 몇 초씩 기다리기 때문입니다. 대신 출력은 버퍼에 남아 있다가 회선에 여유가 생기면 그동안 쌓인 것과 함께 나갑니다.
- 연결이 끊겼다고 보는 기준은 넉넉하게 잡습니다. 서버는 25초마다 ping을 보내고, pong이나 메시지 하나를 보내는 데 60초가 넘게 걸릴 때만 끊습니다. 앱(dart:io)은 30초 간격으로 ping을 보내고 그 안에 pong이 와야 합니다. 앱이 앞으로 올 때 하는 확인(`server.info`)은 8초를 기다리고, 그동안 서버에서 무엇이든 받았으면 살아 있는 것으로 봅니다. 손실이 많은 회선에서는 TCP 재전송 간격이 길어져서, 짧은 제한을 두면 살아 있는 연결을 끊고 같은 회선으로 재연결과 재동기화를 하게 됩니다.
- `server.info`의 `dockerProblem`은 마지막으로 확인한 값입니다. 30초가 지났으면 뒤에서 다시 확인합니다. 부하가 큰 서버에서는 `docker version`이 몇 초씩 걸리기 때문입니다.
- 서버 로그의 연결/끊김 줄에 경로(`tunnel` 또는 `from <주소>`)와 끊긴 이유(`keepalive`, `send`, `receive`, `not keeping up`, `closed`)가 남습니다.

### 알려진 한계

- transcript는 메시지 블록 단위로 기록되므로 토큰 단위 스트리밍은 없습니다. 진행 상태는 세션 상태(working)로 보여줍니다.
- 훅과 transcript 형식은 Claude Code 내부 형식입니다. 파서는 모르는 항목을 무시하도록 관대하게 만들었습니다. 무언가 깨지면 앱의 터미널 화면으로 직접 조작할 수 있습니다.
- xterm.dart는 `ESC[>4;2m` 같은 private CSI 시퀀스를 SGR로 잘못 해석합니다. 그래서 클라이언트에서 미리 걸러냅니다.

## 2. 프로젝트와 세션

- 상태는 `~/.local/share/rcld/state.json` 하나에 저장합니다(원자적 쓰기). 레코드가 수십 개 수준이라 DB는 쓰지 않습니다.
- 프로젝트는 서버의 디렉터리입니다. 등록할 때 디스크는 바꾸지 않고, 지울 때도 마찬가지입니다.
- **scratch 세션**은 `~/.local/share/rcld/scratch/<id>/`에서 실행합니다.
  - 마지막 활동 후 `scratchRetentionDays`가 지나면 폴더와 transcript를 삭제합니다.
  - `session.promote`를 하면 폴더를 `projectsDir/<name>`으로 옮기고 transcript도 새 경로 키로 옮깁니다. 그래서 resume을 계속 쓸 수 있습니다.
- `project.history`는 sailboat 밖(서버에서 직접 실행한 claude 등)에서 만든 세션도 보여줍니다. `session.import`로 가져와 이어서 쓸 수 있습니다.
- 데몬이 종료되면 모든 claude를 멈춥니다. 재시작한 뒤에는 앱에서 "Resume"으로 이어갑니다.

## 3. 네트워크와 보안

- 데몬은 loopback에서만 수신합니다(direct 모드 제외). cloudflared가 아웃바운드 연결로 외부에 노출합니다.
  - `quick`: `*.trycloudflare.com`, 계정 불필요
  - `named`: 토큰과 고정 호스트 이름
- **LAN 직접 연결** (`tunnel.lan`, `quick`·`named`와 함께만, 기본 꺼짐):
  - 서버는 `listenAddr`의 포트를 `0.0.0.0`에서 받고(`Config.BindAddr`), cloudflared는 계속 `127.0.0.1`로 닿습니다(`Config.ServiceAddr`). 훅은 유닉스 소켓과 `127.0.0.1` TCP로만 받으므로(`ipc.ServeTCP`는 loopback이 아닌 주소를 거부) LAN에서는 닿지 않습니다.
  - `internal/lan`이 사설 IPv4와 Tailscale(`100.64/10`) 주소를 10초마다 읽어 바뀌면 `Hub.SetDirect`로 알립니다. docker·veth·브리지 같은 가상 인터페이스와 IPv6는 뺍니다.
  - 주소는 소유자 연결의 `server.info.direct`와 새 페어링 링크의 `l=`에만 들어갑니다. 손님 연결, 공유 링크, rendezvous에는 넣지 않습니다.
  - LAN 옵션만 바뀌는 reload는 listener만 다시 바인딩하고 터널은 다시 시작하지 않습니다(quick 주소가 바뀌지 않도록). 이미 열린 WebSocket은 유지됩니다.
  - 클라이언트는 `core/dial.dart`의 `dialBoth`로 happy-eyeballs처럼 연결합니다. LAN 주소를 먼저 시도하고 0.3초 안에 끝나지 않으면(또는 모두 실패하면 즉시) 터널도 시도합니다. 핸드셰이크를 먼저 마친 쪽이 이기고 늦게 끝난 쪽은 닫습니다. LAN 실패는 오류로 보이지 않습니다. 서버 키를 모르는 상대는 Noise IK 메시지 1(페어링 코드가 든 `Hello` 포함)을 복호화할 수 없으므로, 같은 IP의 다른 기기에는 아무 비밀도 새지 않고 핸드셰이크 실패로 끝나 터널로 넘어갑니다.
- **외부 직접 연결** (`tunnel.external: "host:port"`, `quick`·`named`와 함께만, 기본 꺼짐): 공유기 포트 포워딩으로 닿는 주소입니다.
  - 알리는 방식은 LAN 주소와 같습니다. `ServerInfo.direct`에서 LAN 주소 뒤에, 페어링 링크의 `l=`에 들어가며 손님·공유 링크·rendezvous에는 넣지 않습니다. 그래서 프로토콜이 바뀌지 않고 옛 앱도 그대로 씁니다. LAN 옵션 없이 이것만 켜도 되며, 둘 중 하나라도 켜면 `0.0.0.0:<listenAddr의 포트>`를 받습니다(`Config.BindAddr`). 바깥 포트는 달라도 됩니다.
  - `network`가 LAN 주소(`lanAddrs`)와 외부 주소를 합쳐 `SetDirect`로 알립니다. 외부 주소만 바뀌는 reload는 터널도 연결도 건드리지 않습니다.
  - 앱은 이긴 주소(`Dialed.url`)로 이름을 붙입니다(`isSameNetwork`: 사설·CGNAT·링크 로컬이면 "같은 네트워크로 직접", 아니면 "직접 연결").
- **열린 포트의 방어** (`internal/api/guard.go`): 인증 전 연결을 출처 IP별로 제한합니다.
  - 출처는 loopback 연결이면 `Cf-Connecting-IP`(cloudflared), 그 외에는 소켓 주소입니다(전달 헤더는 믿지 않음). 헤더 없는 loopback(로컬 앱)은 제한하지 않습니다. IPv6는 /64로 묶습니다.
  - 핸드셰이크는 15초, 인증 전 메시지는 8 KiB로 제한하고, 동시 핸드셰이크는 출처당 8개·전체 256개, 아직 WebSocket이 되지 않은 연결은 출처당 32개·전체 512개로 제한합니다.
  - 인증 실패(등록되지 않은 키, 틀린 페어링 코드·공유 토큰, 핸드셰이크가 아닌 메시지)가 10분에 20번이면 그 출처를 10분 막고(되풀이하면 두 배씩, 최대 1시간) 막힌 출처는 새 코드를 시도할 수 없습니다. 끊긴 소켓과 시간 초과는 세지 않고, 페어링된 기기의 키는 막힌 출처에서도 들어옵니다.
  - 기억하는 출처는 4096개까지, 오래된 것부터 버립니다. 실패는 30초에 한 줄로 요약해 기록합니다.
  - 터널 모드에서 loopback이 아닌 상대(직접 포트)에는 `/share*`와 `/`가 404이고 `/healthz`는 `{"ok":true}`만 줍니다. `direct`·`none` 모드는 그대로입니다.
- TLS는 Cloudflare에서 끝나므로 그 위에 **Noise IK**를 얹습니다.
  - 서버 정적 키는 `~/.config/rcld/server_key.json`에 있습니다.
  - 기기 키는 앱의 키체인에 있습니다.
  - 페어링 코드는 5분 동안 한 번만 쓸 수 있고, 기기 공개키를 등록하는 데에만 씁니다.
- quick 터널의 주소가 바뀌는 문제:
  - (a) 다시 페어링합니다. 이미 페어링된 기기라면 주소만 갱신됩니다.
  - (b) `rendezvous/` Worker를 둡니다. 서버가 `PUT /v1/servers/<serverId>`로 새 주소를 게시하고, 앱은 연결에 실패하면 `GET`으로 조회합니다. Noise가 서버 신원을 보장하므로 Worker를 신뢰할 필요는 없습니다. 쓰기 비밀값은 서버 개인키에서 HMAC으로 만들고, 처음 쓴 쪽이 그 ID를 차지합니다.

### 세션·프로젝트 공유

서버 전체를 넘기는 페어링과 달리, 세션 하나나 프로젝트 하나만 다른 사람에게 보여 줍니다(`internal/api/share.go`, 프로토콜은 [PROTOCOL](PROTOCOL.md) 7절).

- 공유(`store.Share`)는 대상, 역할(`view` 보기 전용 · `chat` 승인 불가 · `full` 전체 권한), 토큰으로 이루어지고 `state.json`에 저장합니다. 토큰을 가진 사람이 손님입니다.
- 앱 손님은 토큰을 페어링 코드 자리에 넣어 접속하고, 손님 기기(`Device.Guest`, `Device.Shares`)로 등록됩니다.
- 웹 손님이 `/share`에서 받는 것은 **같은 Flutter 앱을 웹으로 빌드한 것**입니다(`make web` → `server/internal/api/web/app`, gzip으로 줄여 서버 바이너리에 내장, 약 9 MB). 주소의 `#` 뒤에 페어링 링크의 파라미터가 있어, 앱이 시작하면서 그 서버에 손님으로 페어링합니다(`PairLink.fromSharePage`). 이후는 앱 손님과 완전히 같은 경로(Noise, `/ws`)입니다. 브라우저에 없는 것은 비켜 갑니다: 키와 설정은 localStorage(`_BrowserStore`), 플랫폼 판별은 `platform/os.dart`(`dart:io`의 `Platform`은 브라우저에서 예외), isolate와 zlib은 쓰지 않음. 파일 첨부·다운로드·알림·터미널 등 손님에게 막혀 있거나 브라우저에서 안 되는 것은 화면에서 숨깁니다.
- Flutter 없이 빌드한 서버(`install.sh`의 소스 빌드 등)에는 웹 앱이 없습니다. 그때 `/share`는 대체 페이지(`internal/api/web/share.html`, 빌드 도구 없는 HTML 한 장, `/share/ws`로 접속)를 내려 줍니다. `RCLD_WEB_DIR`로 웹 빌드 폴더를 따로 지정할 수도 있습니다.
- 어느 경우든 연결은 같은 `client`이고 `grants`(가진 공유)만 다릅니다. `guestHandle`이 허용 목록에 없는 요청을 모두 거부하고(새 메서드는 기본으로 막힘), 허브는 손님이 볼 수 있는 세션의 푸시만 보냅니다.
- 공유를 끝내면 그 연결을 끊고, 남은 공유가 없는 손님 기기를 지웁니다. 세션이나 프로젝트가 없어지면 그 공유도 끝납니다.
- `chat` 손님은 명령을 직접 실행할 길이 없습니다: 권한 요청 승인, 터미널(`terminal.*`, `session.key`), `!` 셸 명령, 권한 모드 변경이 모두 `full`에만 있습니다. 에이전트가 하려는 일은 `full` 손님이나 소유자가 승인해야 실행됩니다. 다만 세션이 이미 승인 없이 실행하는 상태(편집 자동 허용·자동·bypass 모드, "항상 허용" 규칙, 에이전트가 원래 묻지 않는 읽기 전용 도구)라면 그 범위에서는 메시지만으로 실행됩니다.
- 한계: `full` 손님은 `!` 명령과 터미널로 서버 사용자 권한의 명령을 실행할 수 있습니다. 범위 제한은 "무엇이 보이는가"이지 샌드박스가 아닙니다(격리가 필요하면 Docker 모드). 웹 손님은 앱 코드 자체를 서버 주소에서 받으므로 터널 사업자를 믿어야 하고, quick 터널 주소가 바뀌면 웹 링크도 바뀝니다(앱은 rendezvous로 따라옵니다).

## 4. 푸시 알림

- APNs `.p8` 키가 설정되어 있을 때만 켭니다(`internal/push`, ES256 JWT, HTTP/2).
- 알림 대상은 Stop(작업 완료), PermissionRequest, 질문, trust 대화상자입니다.
- 그 순간 연결되어 있는 기기에는 보내지 않습니다. 앱이 이미 화면에 보여주기 때문입니다.

## 5. 클라이언트 구조 (`client/lib`)

```
core/        noise.dart (Noise IK initiator), connection.dart (WS + 청크 + RPC), models.dart, accounts.dart
data/        storage.dart (키체인. 안 될 때는 0600 파일로 대체)
state/       app_state.dart (기기 키, 서버 목록), server_conn.dart (재접속, rendezvous, 푸시 라우팅),
             session_controller.dart (타임라인, 재동기화, 대기 요청, 터미널)
platform/    push.dart (iOS APNs, ios/Runner/AppDelegate.swift와 MethodChannel로 연결)
ui/          home(사이드바 + 넓은 화면 분할), session_view(채팅 + 입력창), timeline(도구 카드, diff),
             permission_card, terminal_screen(xterm), add_project, history, settings, pair
```

화면 너비가 840 px 이상이면 사이드바와 채팅을 나란히 보여줍니다. 그보다 좁으면(iPhone) 화면을 쌓아서 이동합니다.

## 6. 테스트

- `server/e2e`: 테스트 바이너리가 가짜 claude 역할을 합니다. trust 대화상자, `--settings` 훅 실행, transcript 쓰기를 흉내 냅니다. 이것과 실제 Noise WebSocket을 함께 써서 다음을 검증합니다: 페어링, 대화, 권한 거부, 중단, 재동기화, kill/resume, promote, 기록, 터미널, 업로드.
- `client/test/interop_test.dart`: 실제 `sailboat` 바이너리를 띄워 Dart Noise 구현과 Go 구현이 서로 통하는지 확인합니다.
- `client/test/client_test.dart`: 모델, 타임라인 묶기, 권한 카드, 터미널 디코딩을 검증합니다.
