# sailboat 클라이언트 프로토콜 (v1)

Go: `server/internal/proto`, `server/internal/secure` · Dart: `client/lib/core/`. 이 문서를 바꿀 때는 두 구현도 함께 고쳐야 합니다.

## 1. 전송 계층

1. 클라이언트가 `wss://<서버>/ws`(direct 모드에서는 `ws://`)에 WebSocket을 엽니다. 모든 프레임은 binary입니다.
2. **Noise_IK_25519_ChaChaPoly_SHA256** 핸드셰이크를 합니다. prologue는 `remote-cl/noise/1`입니다.
   - 클라이언트가 initiator이고, 서버의 정적 공개키는 페어링 링크(`k=`)로 미리 압니다.
   - 인증 전 제한: 핸드셰이크는 15초 안에 끝내야 하고 메시지 1은 8 KiB까지입니다. 출처당 동시 핸드셰이크와 인증 실패 횟수도 제한되며, 넘으면 HTTP 429로 거절하거나 `Welcome.error`로 거부합니다(페어링된 기기의 키는 제한과 상관없이 들어옵니다).
   - 메시지 1 (C→S, 프레임 1개): `e, es, s, ss` + payload `Hello`
     ```json
     {"name": "iPhone", "pair": "ABCDEFGHJK", "protocol": 1, "app": "remote-cl/ios", "deflate": true, "terminalStream": true}
     ```
     `pair`는 처음 페어링할 때만 넣습니다. `deflate`는 압축된 메시지를, `terminalStream`은 터미널 메시지를 읽을 수 있다는 뜻입니다(아래 3, 4).
   - 메시지 2 (S→C, 프레임 1개): `e, ee, se` + payload `Welcome`
     ```json
     {"ok": true, "deviceId": "…", "serverId": "…", "name": "hostname", "deflate": true, "terminalStream": true}
     ```
     `deflate`와 `terminalStream`은 클라이언트가 보냈고 서버도 지원할 때만 `true`입니다.
     거부할 때는 `{"ok": false, "error": "…"}`를 보내고 연결을 닫습니다.
   - 서버는 등록된 기기 키이거나, 유효한 페어링 코드가 함께 온 경우에만 받아들입니다.
3. 이후의 애플리케이션 메시지는 UTF-8 JSON입니다(예외는 아래 4의 터미널 메시지). 메시지 하나를 여러 청크로 나눠 보냅니다.
   - 각 청크의 평문은 `[flag(1바이트)] + 데이터(최대 60000바이트)`이고, 이를 암호화해 WebSocket 프레임 하나에 담습니다.
   - `flag`는 `0`이면 마지막 청크, `1`이면 뒤에 청크가 더 있다는 뜻입니다.
   - `flag`가 `2`이면 마지막 청크이고, 청크들을 이어 붙인 것이 raw deflate(RFC 1951)로 압축된 메시지라는 뜻입니다. 핸드셰이크에서 양쪽이 `deflate`에 합의했을 때만 보낼 수 있습니다. 메시지마다 따로 압축하며(앞 메시지의 사전을 이어 쓰지 않음), 128바이트 이상이고 압축해서 줄어드는 메시지에만 씁니다. 파일 조각처럼 base64가 대부분인 메시지도 원본 크기 근처까지 줄어듭니다.
   - 메시지 하나의 최대 크기는 64 MiB입니다(압축을 푼 크기 기준).
   - 각 연결은 한 번에 메시지 하나를 보냅니다. 앱은 파일을 처음에 최대 32 KiB씩 주고받고, 이후에는 관측한 전송 속도에 맞춰 8 KiB~4 MiB 사이로 조절합니다.
4. **터미널 메시지**: 핸드셰이크에서 양쪽이 `terminalStream`에 합의하면 다음 두 가지는 JSON이 아닌 바이너리 메시지로 보냅니다. JSON은 `{`로 시작하므로 첫 바이트로 구분합니다. 청크, 압축, 암호화는 다른 메시지와 같습니다.
   - `0x01` 터미널 출력 (S→C): `[0x01] [flags] [id 길이(1바이트)] [id(UTF-8)] [출력 바이트]`. `flags`의 비트 0은 `reset`입니다. `terminal.data` 푸시를 대신합니다. base64를 거치지 않아 압축한 크기가 절반에서 2/3 정도입니다.
   - `0x02` 터미널 확인 (C→S): `[0x02] [바이트 수(uint32, big endian)]`. 지난번 확인 뒤로 받아서 처리한 출력의 바이트 수이고, 연결의 모든 터미널을 합한 값입니다. 응답은 없습니다. 앱은 32 KiB를 받을 때마다 보내고, 그보다 적게 남은 경우 40 ms 뒤에 보냅니다.
   - 서버는 확인받지 않은 출력이 256 KiB에 이르면 확인이 올 때까지 터미널 출력을 더 보내지 않습니다. 그래서 회선의 버퍼에 오래된 출력이 쌓이지 않고, 키 입력의 결과와 다른 메시지가 그 뒤에서 기다리지 않습니다.
   - 합의하지 않은 상대와는 `terminal.data` 푸시(JSON)를 쓰고 확인 메시지는 없습니다. 대신 서버가 출력 32 KiB마다 WebSocket ping을 보내고, pong이 오면 그 앞에 보낸 출력을 받은 것으로 셉니다.

### 보조 WebSocket과 재연결

서버와 앱을 따로 업데이트할 수 있습니다. 양쪽이 이 기능을 지원하면 제어 연결과 보조 연결을 사용합니다. Cloudflare Tunnel과 직접 연결 모두 기존 `/ws` 주소를 사용하므로 포트나 터널 라우팅을 추가할 필요가 없습니다.

- 앱은 기본 연결의 `Hello`에 `separateStreams: true`를 보냅니다. 지원하는 서버는 `Welcome`에 `streamSession`을 돌려줍니다. 앱은 같은 주소의 `/ws`에 필요할 때 다시 연결해서 같은 기기 키로 인증하고, `Hello`에 `parent: streamSession`과 `lane: "terminal"` 또는 `lane: "transfer"`를 넣습니다. 서버는 성공 시 `Welcome.lane`으로 확인합니다. 기본 연결당 종류별로 한 개씩 허용하며, 기본 연결이 끝나면 함께 닫습니다. 지원 여부나 연결 실패에 따라 앱은 기본 연결로 처리할 수 있습니다.
- `terminal` 연결은 `terminal.attach`·`terminal.detach`와 터미널 출력 및 ACK를 옮깁니다. 키 입력·크기 조절·인터럽트는 기본 연결에 둡니다. `transfer` 연결은 `fs.read`·`fs.write`·`upload.get`·`upload.put`·`project.history`·`session.events`·`session.agent`를 처리합니다. 각 연결의 TCP 재전송은 다른 연결의 수신 순서를 막지 않습니다. 세 연결은 회선 대역폭을 공유합니다.
- 이 기능을 협상한 연결의 터미널 출력은 메시지당 최대 16 KiB, 미확인 데이터는 최대 64 KiB입니다. 리플레이가 길면 나눠 보내고, 이어지는 조각은 flags 비트 2로 표시합니다. 비트 1이 있으면 ID 뒤, 출력 데이터 앞에 36바이트 UUID와 8바이트 big-endian 출력 오프셋이 옵니다. 이 값은 해당 메시지를 적용한 뒤 다음에 받아야 할 위치입니다. 리플레이 도중에는 마지막 조각에만 붙습니다.
- 재연결한 앱은 마지막으로 적용한 `generation`·`offset`을 `terminal.attach`에 넣습니다. 같은 프로세스의 버퍼에 해당 위치가 있으면 거기서 이어서 보내고, 그 외에는 `reset`으로 화면을 다시 그립니다. 대화 구독은 `sinceSeq`를, 파일 전송은 확인한 바이트 오프셋을 사용합니다.
- `terminal.input`·`session.input`·`session.key`·`session.interrupt`·`permission.respond`는 UUID `operationId`를 요청에 넣을 수 있습니다. 서버는 최근 결과를 기기별 ID로 최대 5분 동안 메모리에 보관합니다. 응답을 잃은 앱은 `operation.status {id}`로 확인합니다. 응답의 `state`는 `done`·`pending`·`unknown` 중 하나이고, `done`이면 `response`에 원래 결과 또는 오류가 옵니다. 앱은 확인할 수 없는 명령을 자동으로 다시 보내지 않습니다.

## 2. 메시지

```jsonc
// 요청 (C→S)
{"id": 7, "method": "session.input", "params": {"id": "…", "text": "hello"}}
// 응답 (S→C). result와 error 중 하나만 옵니다.
{"id": 7, "result": {}}
{"id": 7, "error": {"code": "not_found", "message": "session not found"}}
// 푸시 (S→C). "event" 필드가 있으면 푸시입니다.
{"event": "session.state", "data": {…}}
```

오류 코드는 `bad_request`, `not_found`, `conflict`(이미 실행 중이거나 멈춘 상태), `internal`, `forbidden`(손님이 공유받은 범위 밖의 것을 요청함. 아래 7) 중 하나입니다.

요청은 서버에서 동시에 처리됩니다. 예외로 `terminal.input`, `terminal.resize`, `session.key`, `session.interrupt`는 보낸 순서대로 처리됩니다.

## 3. 메서드

| 메서드 | params | result |
|---|---|---|
| `server.info` | — | `ServerInfo`. `hostname`은 서버 이름(정했으면 그 이름, 아니면 호스트 이름). `previewLimitMB`는 앱이 미리보기로 여는 파일의 최대 크기(MiB, config의 `previewLimitMB`, 0이면 제한 없음). 없으면(이전 서버) 32 |
| `server.rename` | `{name}` | `{}`. 빈 이름이면 호스트 이름으로 돌아감. 모든 클라이언트에 `server.info` push |
| `server.pair` | `{ttlSec?, uses?}` | `{uri, code, url, expires}`. 다른 기기를 페어링할 링크 (QR에 `uri`). 기본 5분·1대, 최대 24시간·20대. 공개 주소가 아직 없으면 오류. LAN 직접 연결이나 외부 직접 연결이 켜져 있으면 `uri`에 `l=host:port,…`(쉼표로 구분한 서버의 직접 주소)가 더해지고 `u=`는 여전히 터널 주소입니다. 옛 앱은 `l`을 무시합니다 |
| `server.setClaudeUsageAuto` | `{enabled}` | `ServerInfo`. 서버가 Claude 계정의 사용량을 스스로 묻는 것(`ServerInfo.claudeUsageAuto`, 기본 켜짐)을 켜거나 끔. 끄면 `usage.get`의 `refresh`로만 묻고, 실행 중인 세션의 statusline 값은 계속 받음. 모든 클라이언트에 `server.info` push. 손님과 예전 서버의 `ServerInfo`에는 이 값이 없음 |
| `server.setDockerMode` | `{enabled}` | `ServerInfo`. Docker 모드(`ServerInfo.dockerMode`)를 켜거나 끔. 이후에 만드는 세션에만 적용되고, 모든 클라이언트에 `server.info` push. 서버에서 docker를 쓸 수 없으면(`ServerInfo.dockerProblem`) 켤 때 오류 |
| `server.setContainerRetention` | `{minutes}` | `ServerInfo`. 멈춘 Docker 모드 세션의 컨테이너를 지우기까지의 시간(`ServerInfo.containerRetentionMinutes`, 0이면 지우지 않음). 세션은 남고 다음 시작 때 컨테이너를 새로 만듦. 모든 클라이언트에 `server.info` push |
| `sailfile.templates` | — | `[{id, name, description, content}]`. Sailfile이 없는 프로젝트에 권할 템플릿 |
| `sailfile.get` | `{projectId}` | `{path, exists, content?}`. 프로젝트 폴더의 `Sailfile` |
| `sailfile.put` | `{projectId, content}` | `{path, exists, content}`. `Sailfile`을 씀. `FROM` 줄이 없으면 오류 |
| `agent.list` | — | `[{id, name, installed, chat}]`. 내장 에이전트 목록. 플러그인 에이전트는 `plugin.list`에서만 제공 |
| `plugin.list` | — | `{plugins:[{apiVersion, id, name, version, description, digest, agents, views, actions}]}`. 소유자 전용. `agents`는 `[{id, name, replaces, installed}]`, `actions`는 작업 이름 배열. 앱은 서버·기기별로 승인된 `id`와 `digest`가 일치할 때만 해당 [화면과 에이전트](../client/assets/HALYARD_PLUGIN_GUIDE.md)를 사용 |
| `plugin.call` | `{id, digest, action, input}` | 소유자 전용. 설치한 패키지와 해시를 확인한 뒤 서버에서 작업을 실행하고 JSON 객체를 반환. 화면은 결과의 `children` 배열을 표시 |
| `project.list` | — | `Project[]` |
| `project.add` | `{path, name?, create?}` | `Project` (같은 경로가 이미 있으면 기존 것을 돌려줌) |
| `project.clone` | `{repo?, url?, name?}` | `Project`. `repo`(`owner/name`)는 서버의 `gh`로, `url`은 git으로 `projectsDir/name`에 clone |
| `project.update` | `{id, name?, alwaysWorktree?}` | `Project` |
| `github.status` | — | `{loggedIn, login?, error?}` (서버의 `gh` 로그인) |
| `github.owners` | — | `GitHubOwner[]` `{login?, kind}`. `kind`: `user`(계정), `org`, `shared`(다른 사람이 공유한 저장소, `login` 없음) |
| `github.repos` | `{owner?, kind, query?, page?}` | `{repos: GitHubRepo[], more}`. 한 페이지 30개, 최근 업데이트 순(검색은 관련도 순). `GitHubRepo`: `{fullName, name, owner, private, description, language, updatedAt, projectId?}`. `projectId`는 이미 clone된 프로젝트 |
| `project.rename` | `{id, name}` | `Project` |
| `project.remove` | `{id}` | `{}`. 디스크에서는 아무것도 지우지 않음. 실행 중인 세션이 있으면 거부 |
| `project.history` | `{id}` | `HistoryEntry[]`. 그 폴더에서 sailboat 밖에서 시작한 세션도 포함. `known`은 앱에 이미 있는 세션, `archived`는 그 세션이 보관함에 있음 |
| `fs.complete` | `{sessionId, query}` | `[{path, dir?}]`. `@` 언급과 프로젝트 파일 선택기의 전체 검색에 사용. 세션 폴더 안에서 `query`와 맞는 파일·폴더 최대 50개, 잘 맞는 순서. 경로는 세션 폴더 기준이고 폴더는 `/`로 끝남. Git 저장소면 `git ls-files -z`로 무시된 파일을 제외하고 원래 파일명을 읽음. 그 외에는 폴더를 훑음. `query`가 비면 맨 위 단계 |
| `fs.list` | `{path, showHidden?, dirsOnly?}` | `{path, parent, entries:[{name, dir, git, size}]}`. `dirsOnly: true`이면 폴더와 폴더를 가리키는 심볼릭 링크만 반환 |
| `fs.read` | `{path, offset?, limit?, sessionId?}` | `{data(base64), size, modTime}`. `sessionId`는 파일을 읽는 세션(에이전트가 쓴 링크, 읽은 이미지). 손님은 그 세션에 전체 권한이 있을 때만 읽을 수 있음. 한 번에 최대 4 MB(`limit`으로 더 작게). 큰 파일은 `offset`을 늘려 가며 나눠 받음. `size`는 파일 전체 크기, `modTime`은 마지막으로 바뀐 시각(Unix ms). 연결이 끊겼다 이어받을 때 `size`와 `modTime`이 그대로면 같은 `offset`부터 계속 받고, 달라졌으면 처음부터 다시 받음 |
| `fs.write` | `{path, data, offset, done, overwrite?}` | `{path, size}`. 업로드. 4 MB 이하 조각을 `offset` 0부터 순서대로 보내고 마지막 조각에 `done`. 조각은 옆의 숨김 파일에 모였다가 `done`에서 `path`로 바뀜. 이미 있는 파일은 `overwrite` 없이는 `conflict`. 응답을 못 받은 조각은 같은 `offset`으로 다시 보내면 됨(마지막 조각 포함, 10분 안). 다음 조각이 1시간 동안 오지 않으면 숨김 파일은 지워짐 |
| `session.list` | `{projectId?, scratch?, archived?}` | `SessionInfo[]` |
| `session.get` | `{id}` | `SessionInfo` |
| `session.create` | `{projectId?, title?, permissionMode?, model?, prompt?, worktree?, worktreeName?, lazy?, account?}` | `SessionInfo`. `projectId`가 없으면 scratch 세션. `agent`를 비우면 Claude Code이고, 서버에 Claude Code가 없으면 설치된 첫 에이전트. `account`는 Claude 계정(아래 8)이고 비우면 기본 계정(손님은 지정할 수 없음). `worktree`를 비우면 프로젝트의 `alwaysWorktree`를 따름. `lazy`면 claude를 띄우지 않고 `new` 상태로 만들며, 첫 `session.input`이 그 메시지로 시작함 (worktree 이름도 그 메시지에서). Docker 모드에서 프로젝트에 Sailfile이 없으면 세션을 만들지 않고 오류 코드 `sailfile_missing`: 클라이언트가 `sailfile.templates`로 고르게 하거나 직접 쓰게 해서 `sailfile.put`한 뒤 다시 요청한다. Docker 모드로 만든 세션은 `SessionInfo.docker`가 true |
| `session.claudeModels` | `{id}` | `ModelChoice[]` `{id, name, description?, efforts?, resolvedModel?, overflow?}`. Claude Code가 고를 수 있는 모델. 목록은 Claude 계정과 claude 바이너리별로 서버가 보관하고(데이터 디렉터리의 `claude-models.json`) 곧바로 돌려주며, 6시간이 지나면 뒤에서 새로 받고 실패하면 옛 목록을 그대로 둔다. 보관한 것이 없으면 받아 올 때까지(최대 60초) 기다린다. `id`는 `opus` 같은 별칭일 수 있고 `resolvedModel`이 그 전체 모델 ID(없을 수 있음), `overflow`는 오래된 모델(앱이 접어 둠). 두 필드는 옛 서버에는 없으므로 클라이언트는 없어도 동작해야 한다. Docker 세션도 같은 계정의 호스트 목록을 받는다. Codex 모델은 `SessionInfo.models` |
| `session.commands` | `{id}` | `[{name, description, hint?, source?, terminal?}]`. "/" 자동완성용. Claude Code 기본 명령 + 프로젝트·사용자의 `.claude/commands/*.md`와 `skills/*/SKILL.md`(`source` `project`·`user`), claude.ai에서 동기화된 skill(`anthropic-skills:<이름>`, `synced`), 설치된 플러그인의 명령과 skill(`<플러그인>:<이름>`, `plugin`). `terminal`은 결과가 TUI에만 나오는 명령 |
| `session.setWorktree` | `{id, on}` | `SessionInfo`. 시작 전(`new`) 세션의 worktree 사용 여부 (`wantWorktree`) |
| `session.setMode` | `{id, mode}` | `{}`. `default`, `acceptEdits`, `plan`, `auto`, `bypassPermissions` 중 하나. 화면 하단 표시가 그 모드가 될 때까지 Shift+Tab을 보냄. `new` 세션이면 그 모드로 시작하도록 저장만 함 |
| `session.import` | `{projectId, claudeSessionId}` | `SessionInfo`. history에 있는 세션을 가져옴. 이미 있는 세션이면 그 세션이고, 보관함에 있었으면 꺼냄 |
| `session.convert` | `{id, agent}` | `SessionInfo`. 세션의 대화를 다른 에이전트(`claude`·`codex`·`pi`)의 새 세션으로 옮김. 원본 세션과 transcript는 읽기만 함. 새 세션은 같은 프로젝트·폴더·worktree·Docker 모드를 쓰고 실행 중이 아닌 상태(`exited`)로 만들어지며, `session.resume`이 변환한 파일을 이어서 띄운다. 원본은 `claude`·`codex`·`pi`·`antigravity`. 지금 갈래만 옮기고(압축된 대화는 마지막 요약부터), 사용자·에이전트의 글, 생각(서명은 버림. pi는 thinking 블록, 나머지는 `<thinking>…</thinking>` 글), 도구 호출과 결과를 담는다. 대상에 같은 도구가 없는 호출은 글이 되고, 첨부 이미지는 빠진다. 서버 주인만 (손님은 `forbidden`). 오류: 같은 에이전트, 지원하지 않는 에이전트, 설치되지 않은 에이전트, 옮길 대화가 없으면 `bad_request` |
| `session.resume` | `{id}` | `SessionInfo` (`claude --resume`으로 실행) |
| `session.kill` | `{id}` | `{}` |
| `session.sendNow` | `{id}` | `{}`. 작업 중에 대기열에 들어간 메시지를 바로 보냄(Claude Code의 Ctrl+X Ctrl+S): 진행 중인 턴은 거기서 끊긴다. `working`일 때만 |
| `session.dropQueued` | `{id, text}` | `{}`. 작업 중에 대기열에 들어간 메시지 `text` 하나를 뺌: Claude Code는 대기열을 통째로만 입력창에 되돌리므로(↑, transcript의 `popAll`) 서버가 ↑로 꺼내 입력창을 비우고(Ctrl+U·Backspace, 턴은 끊지 않음) 나머지를 순서대로 다시 입력한다. Claude Code 세션이 `working`일 때만. 터미널 입력창에 쓰던 글이 있어 꺼내지 못하면 아무것도 지우지 않고 오류 |
| `session.rewind` | `{id, uuid, restore?}` | `{text}`. 프롬프트(`uuid`) 전으로 되돌림(Claude Code의 Esc Esc 화면을 Sailboat가 조작). `restore`: `Restore code and conversation`(기본, 코드 변경이 없으면 대화만), `Restore conversation`, `Restore code`. 실행 중이고 `idle`일 때만. `text`는 그 프롬프트로, Claude Code가 입력창에 되돌려 놓은 것은 Sailboat가 지운다. transcript는 갈래로 남으므로 이벤트는 현재 갈래만 보내고(`uuid`/`parent`로 계산), 갈래에서 빠진 이벤트가 생기면 `transcriptId`가 `<id>#<빠진 수>`로 바뀌어 클라이언트가 다시 받는다 |
| `session.delete` | `{id}` | `{}`. scratch 세션이면 폴더도 삭제 |
| `session.rename` | `{id, title}` | `SessionInfo` |
| `session.archive` | `{id, archived}` | `SessionInfo` |
| `session.promote` | `{id, name, path?}` | `SessionInfo`. 멈춰 있는 scratch 세션을 프로젝트로 전환 |
| `session.subscribe` | `{id, sinceSeq}` | `{session, events, goals?, btws}`. `sinceSeq`가 0이면 최근 300개만. 그때 잘린 앞부분에 목표 이벤트(`goal`)가 있으면 `goals`로 따로 보냅니다(타임라인에는 넣지 않고 현재 목표를 계산하는 데만 씀. Codex는 목표가 바뀔 때만 이벤트를 남기므로 오래전에 정한 목표가 첫 페이지에 없을 수 있음). `btws`는 그 세션의 `/btw` 질문 전부 |
| `session.unsubscribe` | `{id}` | `{}` |
| `session.events` | `{id, beforeSeq?, limit?}` | `Event[]` (과거 방향으로 페이지 조회) |
| `session.agent` | `{id, agentId, limit?, beforeSeq?, mark?}` | `{agent, events, mark?, hasOlder?, reset?}`. Claude가 Agent 도구로 띄운(또는 Codex의) subagent 하나와 그 타임라인. `limit`이 없으면 전체를 `{agent, events}`로만 보냄(페이지 조회 전의 앱). `limit`만 있으면 최근 `limit`개, `beforeSeq`를 더하면 그 앞의 `limit`개이고, 더 앞에 이벤트가 있으면 `hasOlder`가 true. `mark`는 타임라인 처음부터 그 응답의 마지막 이벤트까지를 가리키는 값으로, 가지고 있는 가장 최근 이벤트의 `mark`를 `beforeSeq` 없이 보내면 그 뒤의 새 이벤트를 개수 제한 없이 모두 받는다(`hasOlder`는 알리지 않음). `beforeSeq`와 함께 보내도 된다. `mark`까지의 내용이 그사이 바뀌었으면(다시 쓰인 transcript, Codex의 되감기) `reset: true`와 함께 최근 `limit`개가 오므로 가진 것을 모두 바꾼다. `agent`의 합계(`tools`, `startedAt`, `activity`)는 어느 페이지든 전체 기준. 페이지 조회를 모르는 서버는 `mark` 없이 전체를 보냄. 실행 중인 세션의 `SessionInfo.agents`에 `AgentInfo` 목록(`id, type, description, model, toolUseId, background, running, startedAt, updatedAt, activity, tools`)이 실림. `model`은 마지막 응답을 쓴 모델의 id이고, 첫 응답 전에는 띄울 때 지정한 값(`opus` 같은 별칭일 수 있음) |
| `session.input` | `{id, text, attachments?}` | `{}`. 프롬프트나 슬래시 커맨드. `!`로 시작하는 셸 명령은 Claude Code가 끝난 뒤에야 기록하므로, 실행 중에는 `SessionInfo.shell`(`{command, startedAt, output?, truncated?}`, output은 지금까지 출력의 마지막 8KB)에 실림. Claude의 답변도 끝나야 기록되므로, 쓰는 동안에는 터미널 화면에서 읽은 글(마크다운 표시 없이)이 `SessionInfo.streaming`에 실리고, 화면 위로 시작 부분이 밀려났으면 `streamingCut`이 true. transcript에 답변이 들어오면 비워짐. Claude가 쉬는 동안 Claude Code가 입력창에 흐리게 제안하는 다음 프롬프트는 `SessionInfo.suggestion`에 실림(Tab으로 받는 그것) |
| `session.interrupt` | `{id}` | `{}` (Esc 전송). 응답 전에 멈추면 대화 기록에 흔적이 없어서, Sailboat가 화면의 `Interrupted ·` 줄로 알아채고 세션을 `idle`로 바꾼다. 그 마지막 이벤트 seq를 `SessionInfo.interrupts`에 남기고, Claude Code가 입력창에 되돌려 놓은 프롬프트는 지운다 |
| `session.key` | `{id, key}` | `{}`. key는 `enter esc up down left right tab shift-tab backspace ctrl-c ctrl-d ctrl-l` 중 하나 |
| `permission.respond` | 아래 참고 | `{}` |
| `terminal.attach` | `{id, cols?, rows?, generation?, offset?, redraw?, recent?}` | `{}`. `redraw`는 서버가 모르는 사이에 앱 터미널 크기가 바뀌었다는 뜻으로, 전체 화면 프로그램이 화면을 다시 그리게 한다. 이후 `terminal.data` 푸시가 옴. 이어받지 않으면 첫 푸시는 `reset: true`. 앱의 빠른 복원 옵션인 `recent: true`는 초기 복원과 192 KiB 초과 지연 시 최근 최대 60 KiB와 터미널 모드를 보낸다. `id`가 `job:<id>`이면 Claude Code 백그라운드 세션을 `claude attach`로 연 터미널 (`terminal.*`, `session.key` 모두) |
| `terminal.detach` | `{id}` | `{}` |
| `terminal.resize` | `{id, cols, rows, redraw?}` | `{}`. `redraw`는 `terminal.attach`와 같음 |
| `terminal.input` | `{id, data(base64)}` | `{}` |
| `upload.put` | `{sessionId, name, data(base64), id?, startId?, offset?, more?}` | `{id, path}`. 한 번에 20 MB 이하. 큰 파일은 조각으로 순서대로 보낸다: 첫 조각은 `id` 없이, 나머지는 받은 `id`와 시작 `offset`으로. 첫 응답을 잃었을 때 같은 업로드로 재시도하려면 첫 조각에 32자리 16진수 `startId`를 넣습니다. 마지막 조각만 `more`를 뺀다. 마지막 조각이 들어와야 파일이 생긴다. 응답을 못 받은 조각은 `fs.write`처럼 다시 보낼 수 있다 |
| `upload.get` | `{sessionId, id}` | `{data(base64)}`. 첨부 미리보기용. id는 `Attached file:` 경로의 파일 이름 |
| `usage.get` | `{refresh?}` | `AgentUsage[]`. 아는 값을 바로 주고, 10분이 지난 것은 다시 물어 `usage.changed`·`accounts.changed`로 알림. `refresh`면 모두 지금 다시 물음 |
| `usage.history` | `{agent, account?}` | `{windows: [{minutes, label?, points: [{t, p}]}]}`. 시간에 따른 사용량(`t`는 unix 초, `p`는 퍼센트)으로 30일까지. `account`는 Claude 계정의 id(없거나 `main`이면 서버 기본 계정). 하루가 지난 구간은 점을 줄여서 주되 초기화된 지점은 남김. 앱이 연결되지 않아도 서버가 30분마다 사용량을 물어 쌓음. 주인만 쓸 수 있고 `ServerInfo.usageHistory`가 true인 서버에만 있음 |
| `job.list` | | `BackgroundJob[]`: Claude Code 백그라운드 세션(`claude agents`), 최근 것부터. `{id, sessionId?, name?, intent?, state, detail?, tempo?, needsYou?, needs?, result?, cwd?, cwdProblem?, createdAt, updatedAt}`. `cwdProblem`: 폴더가 없으면 `missing`, 접근이 막히면 `denied`. 이때 `terminal.attach`는 이유를 담은 오류 |
| `job.remove` | `{id}` | `{}`. `claude rm`으로 백그라운드 세션을 지우고 `jobs.changed` push |
| `task.output` | `{sessionId, taskId}` | `{task, text, size, truncated?}`. 백그라운드 작업(`SessionInfo.tasks`) 출력 파일의 마지막 64KB |
| `port.list` | | `[{port, pid?, process?, command?, cwd?}]`. 루프백으로 닿는 LISTEN 중인 TCP 포트 |
| `port.open` | `{port}` | `{stream}`. 서버의 `127.0.0.1:port`(없으면 `[::1]`)에 TCP로 연결. 서버가 보내는 바이트는 `port.data` 푸시로 온다 |
| `port.write` | `{stream, data(base64)}` | `{}`. 순서대로 처리된다 |
| `port.close` | `{stream}` | `{}` |
| `share.create` | `{kind, targetId, role?}` | `ShareInfo`. 세션(`kind: "session"`)이나 프로젝트(`"project"`) 하나를 공유. `role`은 `view`(기본, 읽기만), `chat`(메시지와 질문 답변, 승인 불가), `full`(승인·`!` 명령·터미널까지). 같은 대상·역할의 공유가 이미 있으면 그것을 돌려줌. 손님은 호출할 수 없음 |
| `share.list` | — | `ShareInfo[]`: `{id, kind, targetId, title, role, createdAt, webUrl?, appUri?, devices, online}`. `webUrl`은 브라우저용, `appUri`는 앱용(`rcl://pair?…`) 링크이고 공개 주소가 없으면 빠짐. `devices`는 그 공유로 들어온 앱 수, `online`은 지금 접속한 손님 수 |
| `share.revoke` | `{id}` | `{}`. 링크가 무효가 되고 그 공유로 들어온 연결이 끊김. 다른 공유가 없는 손님 기기는 삭제됨 |
| `account.list` | `{refresh?}` | `AccountList`: `{accounts: AccountInfo[], default, login?}`. 아래 8. `refresh`면 로그인 상태를 지금 다시 확인 |
| `account.login` | `{account?, label?}` | `AccountLogin`: `{id, url, account?, expires}`. 새 계정(`label`은 이름) 또는 `account`의 로그인을 다시 시작. 진행 중이던 로그인은 취소됨 |
| `account.loginCode` | `{id, code}` | `AccountInfo`. 로그인 페이지에 나온 코드(`…#…`)로 끝냄. 코드가 틀리면 그 로그인도 끝나므로 `account.login`부터 다시. 코드 모양이 아니면 오류만 나고 로그인은 이어짐. 이미 있는 계정이면 `conflict` |
| `account.loginCancel` | `{id}` | `{}` |
| `account.rename` | `{id, label}` | `AccountInfo`. 빈 이름이면 이메일로 보임 |
| `account.setBadge` | `{id, badge, color?}` | `AccountInfo`. 계정의 Claude 아이콘 오른쪽 위에 붙는 표시. 빈 문자열이면 없음, 두 글자까지(숫자·글자·이모지), 또는 `icon:<이름>`(소문자·숫자·`_`, 24자까지). `main`에도 쓸 수 있고 `accounts.changed`가 감. 올바르지 않으면 `bad_request`. `ServerInfo.accountBadges`가 true인 서버에만 있음. `color`는 표시의 배경색(`#rrggbb`)이고 빈 문자열이면 기본색, 없으면 그대로 둠(`ServerInfo.accountBadgeColors`) |
| `account.setDefault` | `{id}` | `AccountList`. 이후에 만드는 세션의 계정. 있는 세션은 그대로 |
| `account.setDisabled` | `{id, disabled}` | `AccountList`. 계정을 앱에서 쓰지 않게(또는 다시 쓰게) 함. 로그인은 그대로이고 서버 터미널의 claude도 그대로 씀. `main`도 끌 수 있음. 켜 둔 계정이 하나는 남아야 하고(마지막 하나면 `conflict`), 기본 계정을 끄면 로그아웃되지 않은 다른 계정이 기본이 됨(없으면 `conflict`). 꺼진 계정은 새 세션·기본 계정·`session.setAccount`로 고를 수 없고(`conflict`), 그 계정으로 돌던 세션은 그대로 돌다가 다음에 시작할 때 기본 계정으로 옮겨 실행됨. `ServerInfo.accountsDisable`이 있는 서버에만 있음 |
| `account.remove` | `{id}` | `{revoked}`. 켜 둔 마지막 계정이면 `conflict`. 로그아웃하고 서버에서 지움. `revoked`가 false면 Anthropic이 로그인 종료를 확인해 주지 않은 것(서버에서는 지워짐). 그 계정으로 실행 중인 세션이나 백그라운드 세션이 있으면 `conflict`, `main`은 오류 |
| `session.setAccount` | `{id, account, restart?}` | `SessionInfo`. 세션을 다른 계정으로 옮김. 멈춘 세션은 다음 시작부터 적용. 실행 중이면 `restart`가 있어야 하고(없으면 `conflict`) 세션을 다시 시작해 대화를 이어감. 일하는 중이거나 대기 중인 요청·백그라운드 작업·공유한 포트가 있으면 `conflict` |
| `device.list` / `device.revoke {id}` / `device.rename {name}` | | `DeviceInfo.guest`는 공유로 들어온 기기 |
| `push.register` | `{token, sandbox}` | `{}` |

### permission.respond

```jsonc
{
  "sessionId": "…", "requestId": "…",
  "behavior": "allow" | "deny" | "terminal",   // terminal: 답하지 않고 TUI 프롬프트로 넘김
  "message": "거부 사유",                        // deny일 때 Claude에게 전달됨
  "answers": {"질문 텍스트": "선택한 label"},     // AskUserQuestion. 다중 선택이면 ", "로 이어 붙임
  "applySuggestion": 0,                          // 요청의 suggestions 중 하나 (예: 이후 편집 자동 허용)
  "updatedInput": {…},                           // 도구 입력을 바꿔서 허용
  "option": 3                                    // kind "menu": 고를 선택지 번호 (behavior "allow"). "deny"는 Esc
}
```

`kind: "menu"` 요청은 훅이 아니라 터미널 화면에서 읽은 선택 창이다 (`/model`, 선택지를 묻는 slash command, 훅이 받지 못한 권한 프롬프트 등). `input`은 `{title, body?, options:[{number, label, description?, input?}], selected?, more?, footer?, kind?}`. 답하면 Sailboat가 화면을 보며 커서를 옮기고 Enter를 누르며, 창이 화면에서 사라지면 `permission.resolved`(behavior `terminal`)가 온다.

ExitPlanMode는 훅의 allow를 Claude Code가 따르지 않고 늘 터미널에서 묻기 때문에, rcld는 이 훅을 붙잡지 않고 계획 승인 창을 `kind: "plan"` 메뉴로 보낸다. 계획 본문은 타임라인의 ExitPlanMode `tool_use` 입력(`plan`)에 있다. `input: true`인 선택지("Tell Claude what to change")는 `message`를 함께 보내면 그 자리에 글을 입력하고 Enter를 누른다.

`ServerInfo.direct`는 서버가 직접 받는 주소(`"192.168.0.5:7878"` 형식)의 배열로, `tunnel.lan`이나 `tunnel.external`이 켜진 서버에서 소유자의 연결에만 옵니다. LAN 주소가 앞에, 공유기 포트 포워딩 주소(`"my.example.org:7878"`, 호스트 이름일 수도 있음)가 뒤에 옵니다. 앱은 이긴 주소를 보고 "같은 네트워크"인지 "외부"인지 구분합니다. 꺼져 있으면 `[]`이고, 손님의 연결에는 `null`입니다(손님에게는 절대 알려 주지 않습니다). 앱은 `[]`를 "없음"으로 기억하고 `null`이나 없는 필드(옛 서버)는 기억한 값을 바꾸지 않습니다. 앱은 이 주소를 `ws://<주소>/ws`로 터널 주소와 함께 시도하고(`u=` 주소는 그대로 터널), 핸드셰이크를 먼저 마친 연결을 씁니다.

## 4. 푸시

| event | data | 받는 대상 |
|---|---|---|
| `session.state` | `SessionInfo` | 모든 클라이언트 |
| `session.event` | `{sessionId, events: Event[]}` | 해당 세션을 구독한 클라이언트 |
| `session.removed` | `{id}` | 모든 클라이언트 |
| `projects.changed` | `Project[]` | 모든 클라이언트 |
| `jobs.changed` | `BackgroundJob[]` | 모든 클라이언트. 백그라운드 세션 목록이 바뀔 때 |
| `permission.request` | `PermissionRequest` | 모든 클라이언트 |
| `permission.resolved` | `{sessionId, requestId, behavior}` | 모든 클라이언트 |
| `terminal.data` | `{sessionId, data(base64), reset?}` | attach한 클라이언트. `terminalStream`에 합의했으면 바이너리 메시지로 온다(1절의 4). 잇따른 출력은 5 ms 간격으로 모아 최대 64 KiB씩 보낸다. `reset: true`는 화면을 지우고 새로 그리라는 뜻으로, attach한 직후와 클라이언트가 출력을 기본 모드에서 약 1 MB 넘게 따라오지 못했을 때 온다. 뒤의 경우 중간 출력은 건너뛰고 최근 512 KB를 다시 보낸다 |
| `server.info` | `ServerInfo` | 모든 클라이언트 (public URL이 바뀔 때). `direct`(LAN 주소)가 바뀔 때는 소유자의 클라이언트에만 |
| `port.data` | `{stream, data(base64)}` | 스트림을 연 클라이언트. 다른 푸시와 응답이 모두 나간 뒤에 보내므로 큰 응답이 세션 갱신을 막지 않는다 |
| `port.closed` | `{stream, error?}` | 스트림을 연 클라이언트. 서버 쪽에서 연결이 끝났을 때 |
| `shares.changed` | `ShareInfo[]` | 손님이 아닌 클라이언트. 공유가 생기거나 끝날 때, 손님이 들어오거나 나갈 때 |
| `accounts.changed` | `AccountList` | 손님이 아닌 클라이언트. 계정, 로그인 상태, 기본 계정, 진행 중인 로그인이 바뀔 때 |
| `session.btw` | `{sessionId, btw:{id, question, answer, state, time}}` | 구독자. `state`는 `asking`·`done`·`failed`. Claude Code는 `/btw`를 transcript에 쓰지 않으므로 Sailboat가 오버레이의 "c to copy"(OSC 52)로 답을 받아 기록한다 |

## 5. 타임라인 이벤트

transcript 한 줄에서 이벤트가 0개 이상 나옵니다. `seq`는 1부터 빈틈 없이 증가합니다. 같은 transcript를 다시 읽어도 같은 항목은 같은 `seq`를 받습니다. 그래서 클라이언트는 `sinceSeq`로 빠진 부분만 다시 받을 수 있습니다. `SessionInfo.transcriptId`가 바뀌면 캐시를 버리고 처음부터 받아야 합니다.

| kind | 필드 |
|---|---|
| `user` | `text`, `images` |
| `assistant_text` | `text`(markdown), `msgId` |
| `thinking` | `text` (redacted된 빈 thinking은 생략) |
| `tool_use` | `toolUseId`, `toolName`, `input`(16 KB를 넘는 문자열은 잘림), `truncated` |
| `tool_result` | `toolUseId`, `text`(32 KB까지), `isError`, `truncated` |
| `title` | `text` |
| `interrupted` | `text` |
| `command` / `command_output` | 슬래시 커맨드와 그 출력 |
| `compact` | — |
| `summary` | `text`. 요약 뒤 이어지는 대화에 Claude Code가 넣은 이전 대화 요약 |
| `task` | `text`, `isError`, `toolUseId`, `input: {taskId, status?, event?, outputFile?}`. 백그라운드 명령·Monitor·에이전트가 끝났거나(`status`) Monitor가 이벤트를 보냈다는(`event`) Claude Code의 알림(`<task-notification>`). 실패하면 `isError` |
| `goal` | `text`: `/goal` 조건, `input`: `{status, reason?, iterations?, durationMs?}`. `status`는 `set`(설정), `checked`(턴이 끝날 때 확인했지만 아직 — `reason`), `met`(달성), `failed`(불가능하다고 판단), `cleared`(사용자가 해제) |
| `shell` / `shell_output` | `text`. 사용자가 `!`로 실행한 명령과 그 출력(stdout, stderr 합침) |
| `queued` / `unqueued` | `text`. Claude가 일하는 동안 입력해 대기열에 든 메시지, 그리고 대기열에서 빠짐(보냈거나 버림). 입력창으로 되돌려진 `unqueued`(↑·Esc)에는 `input: {"popAll": true}` |

모든 이벤트에 `time`이 있고, 서브에이전트 이벤트에는 `sidechain`도 붙습니다.

## 6. 세션 상태

(`new` →) `starting` → `idle` ⇄ `working` → (`waiting`) → … → `exited`

`SessionInfo.permissionMode`는 실행 중에는 TUI 하단 표시에서 읽은 실제 모드이고, 멈춘 세션은 마지막으로 본 모드입니다. 재개하면 그 모드로 시작합니다. worktree 세션은 `worktree`(이름)와 `branch`(`worktree-<이름>`)를 가지며, `cwd`는 worktree 경로입니다.

- Docker 모드 세션(`docker`)은 claude가 뜨기 전에 터미널에서 이미지를 빌드하고 컨테이너를 시작합니다. 그동안 상태는 `starting`이고 `SessionInfo.preparing`이 `fetch`(Linux용 실행 파일 내려받기, macOS 서버에서만), `build`(이미지 빌드) 또는 `start`(컨테이너 시작)입니다. 이때 `session.input`은 오류이고, `session.create`의 `prompt`는 준비가 끝난 뒤 전달됩니다.
- 세션 상태는 훅으로 정합니다. `SessionStart`가 오면 `idle`, `UserPromptSubmit`이 오면 `working`, `PermissionRequest`가 오면 `waiting`, `Stop`이 오면 `idle`이 됩니다.
- transcript에 interrupted 항목이 기록되면 `idle`이 됩니다.
- 대기 중인 요청이 하나라도 남아 있으면 상태는 계속 `waiting`입니다.

## 7. 공유와 손님

세션 하나나 프로젝트 하나를 다른 사람에게 공유합니다(`share.create`). 공유에는 토큰이 있고, 토큰을 가진 연결이 **손님**입니다.

- **앱**: `appUri`는 페어링 링크와 같은 형식이고 `c=`에 토큰이 들어 있습니다. 앱은 평소처럼 `Hello.pair`에 넣어 보내고, 서버는 그 기기를 손님 기기로 등록합니다. 이후 연결은 일반 기기와 같습니다(Noise). 손님 기기가 다른 공유 링크를 열면 그 공유가 더해지고, 일반 페어링 코드로 페어링하면 손님이 아닌 기기가 됩니다. 이미 페어링된 기기가 공유 링크를 열어도 권한은 줄지 않습니다.
- **웹**: `webUrl`은 `<공개 주소>/share#c=<토큰>&k=<서버 키>&id=<서버 ID>&n=<이름>[&r=<rendezvous>]`입니다. `appUri`의 파라미터에서 `u`만 뺀 것으로, 서버 주소는 페이지의 주소입니다. `#` 뒤는 HTTP 요청에 실리지 않습니다. `/share`가 내려 주는 페이지는 둘 중 하나입니다.
  - **웹 앱**(서버를 `make web`과 함께 빌드했을 때): Flutter 앱을 웹으로 빌드한 것입니다. 브라우저에서 기기 키를 만들어(localStorage) 앱 손님과 똑같이 `/ws`에 Noise로 접속하므로, 서버에는 손님 기기로 등록됩니다. 기기 키는 공유 링크마다 따로 만듭니다(키 이름은 서버 id와 토큰의 SHA-256). 그래서 링크는 그 링크가 공유한 것만 보여 주고, 같은 링크를 다시 열면 같은 손님으로 접속합니다. 브라우저에는 zlib이 없어 `Hello.deflate`를 보내지 않습니다.
  - **대체 페이지**(웹 앱 없이 빌드한 서버): HTML 한 장입니다. `/share/ws`에 WebSocket을 열고 첫 메시지로 `{"token": "…"}`을 보냅니다. 서버가 `{"ok": true, "name": "<서버 이름>"}`(실패하면 `{"ok": false, "error": "…"}` 후 종료)으로 답한 뒤에는 2~6절과 같은 프로토콜을 텍스트 프레임 하나에 JSON 메시지 하나씩 주고받습니다(Noise·청크·압축 없음). 이 연결은 HTTPS로만 보호되고, 서버에는 기기로 남지 않습니다.

  어느 쪽이든 페이지 자체를 서버 주소에서 받으므로, 터널을 거치는 웹 손님은 터널 사업자를 믿어야 합니다.

손님의 `server.info`에는 `guest: {grants: [{kind, targetId, role}]}`가 있습니다. 손님에게는 다음만 허용되고, 나머지는 `forbidden`입니다.

| 역할 | 더해지는 메서드 |
|---|---|
| `view` (보기 전용) | `server.info`, `agent.list`, `project.list`·`session.list`(공유받은 것만), `session.get`·`subscribe`·`unsubscribe`·`events`·`agent`·`commands`·`skills`, `upload.get`, `task.output`. `job.list`·`shell.list`·`usage.get`·`device.list`는 빈 목록 |
| `chat` (승인 불가) | `session.input`(`!`로 시작하는 셸 명령은 거부), `session.interrupt`·`sendNow`·`dropQueued`·`resume`, `upload.put`, `fs.complete`. `permission.respond`는 `kind: "question"` 요청에 `answers`로 답하는 것만(도구·trust·메뉴 요청, `terminal`·`applySuggestion`·`updatedInput`·`option`은 거부). 프로젝트를 공유받았으면 그 프로젝트에 `session.create`(권한 모드는 `default`·`plan`만, `prompt`가 `!`로 시작하면 거부) |
| `full` (전체 권한) | 위의 제한 없음(`!` 명령, 모든 `permission.respond`, 어떤 권한 모드로든 `session.create`). 그 세션의 `terminal.attach`·`detach`·`resize`·`input`(`job:`·`shell:` 터미널은 제외), `session.key`, `session.setMode`·`setModel`·`setEffort`·`setFast`·`setAgent`·`setWorktree`, `session.rewind`·`kill`·`rename`, 그 세션의 `sessionId`로 `fs.read`(경로 제한 없음. 전체 권한은 터미널로 어떤 명령이든 실행할 수 있으므로) |

역할과 무관하게 손님 기기(앱·웹 앱)는 `device.rename`, `push.register`를 쓸 수 있습니다(대체 페이지의 연결에는 없음). 어떤 손님에게도 `fs.list`·`fs.write`, `sessionId` 없는 `fs.read`, `shell.*`, `port.*`, `session.delete`·`archive`·`promote`, `project.*`(목록 제외), `server.*`(info 제외), `share.*`, `account.*`, `session.setAccount`, `device.revoke`는 없습니다.

공유받지 않은 세션은 없는 세션과 똑같이 `not_found`입니다. 세션 공유의 `project.list`에는 그 세션의 프로젝트가 나오지만 보이는 세션은 공유받은 것뿐입니다. 푸시도 공유받은 세션의 것만 갑니다(`session.state`, `session.event`, `permission.*`, `alert`, APNs). `usage.changed`, `shells.changed`, `jobs.changed`, `devices.changed`, `shares.changed`, `accounts.changed`는 손님에게 가지 않습니다.

## 8. Claude 계정

서버에 Claude 로그인을 여러 개 두고 세션마다 고릅니다. `ServerInfo.accounts`가 true인 서버에만 있고, 손님의 `server.info`에는 없습니다. `ServerInfo.accountsDisable`이 있으면 `account.setDisabled`를 쓸 수 있습니다. `ServerInfo.accountsProblem`이 있으면 그 서버에서는 계정을 추가할 수 없습니다(Windows).

- `AccountInfo`: `{id, label?, badge?, badgeColor?, email?, org?, plan?, state, authMethod?, expiresAt?, usage?, usageAt?, usageError?, disabled?}`. `disabled`는 앱에서 꺼 둔 계정입니다. `id`가 `main`인 계정은 서버에 원래 있던 로그인(`~/.claude`)이고 항상 첫 번째입니다. `plan`은 Claude Code가 알려 준 값(`pro`, `max` 등), `authMethod`는 claude.ai 로그인이 아닌 것(API 키 등)을 쓰고 있을 때만 있습니다.
- `state`: `ok`(로그인됨), `signedOut`(로그인이 없거나 끝남), `unknown`(확인하지 못함). `ok`는 서버에 저장된 로그인을 보고 한 판단입니다. Anthropic 쪽에서 로그인이 끝난 것은 그 계정의 요청이 실패한 뒤에야 알 수 있습니다.
- `usage`는 그 계정의 마지막 한도(`AgentUsage.windows`와 같은 형식)입니다. 열린 세션이 없어도 서버가 계정마다 `claude -p /usage`(모델 호출 없음)로 직접 가져오고(10분마다, `usage.get`의 `refresh`로 바로. `server.setClaudeUsageAuto`로 끄면 `refresh`로만), 실행 중인 세션의 statusline 값도 받습니다. 모델별 주간 한도는 `minutes` 10080에 `label`(모델 이름)이 붙은 창입니다. `usageError`는 마지막으로 가져오지 못한 이유로, 다음에 성공하면 사라지며 그동안 `usage`는 지우지 않습니다. 로그아웃된 계정과 API 키 계정은 묻지 않습니다. `usage.get`과 `usage.changed`의 `claude` 항목은 기본 계정의 것입니다.
- `SessionInfo.account`는 세션의 계정이고, `main`이거나 Claude Code 세션이 아니면 빠집니다. 계정을 모르는 클라이언트는 무시하면 됩니다.
- 로그인: `account.login`이 준 `url`을 아무 브라우저에서나 열어 로그인하고, 페이지에 나온 코드를 `account.loginCode`로 보냅니다. 10분 안에 끝내야 하고 서버 전체에서 한 번에 하나입니다. `AccountList.login`에 진행 중인 로그인이 있으므로 앱을 닫았다 열어도 이어 갈 수 있습니다.
- 토큰은 어떤 메시지에도 들어가지 않습니다.
