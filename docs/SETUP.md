# 설치와 설정

## 1. 서버 (Linux)

### 준비물
- 쓰려는 코딩 에이전트(Claude Code, Codex 등)가 하나 이상 설치되어 있고 로그인되어 있어야 합니다. 서버에서 한 번 실행해 로그인해 두세요. Claude Code가 없어도 서버는 시작되고, 설치된 에이전트로 세션을 만듭니다.
- Go 1.24 이상 (소스에서 빌드할 때만 필요)
- git (선택, 앱에서 저장소를 clone할 때 필요)

### 설치

```sh
./scripts/install.sh
```

스크립트는 다음을 순서대로 합니다.
1. `sailboat`를 빌드해 `~/.local/bin/sailboat`에 설치합니다.
2. `cloudflared`가 없으면 `~/.local/share/rcld/bin/`에 내려받습니다. 직접 하려면 `sailboat install-cloudflared`를 실행하세요.
3. systemd 사용자 서비스를 등록하고 시작합니다. 직접 하려면 `sailboat service install`을 실행하세요.
4. `sailboat doctor`로 설치 상태를 점검합니다.

root로 설치하면 바이너리는 `/usr/local/bin/sailboat`에, 서비스는 시스템 서비스(`/etc/systemd/system/sailboat.service`)로 등록됩니다. 관리는 `systemctl status sailboat`, 로그는 `journalctl -u sailboat -f`로 합니다.

기존 `rcld.service`가 설치된 서버에서 설치 스크립트를 실행하면 `sailboat.service`로 전환합니다. 기존 설정, 저장 데이터, 페어링을 이어 사용하며 전환 중에는 서버 연결이 잠시 끊깁니다. 서비스 파일이나 드롭인에 직접 설정한 환경 변수는 새 서비스에도 적용해 주세요. 수동으로 전환할 때는 기존 서비스를 먼저 `systemctl --user disable --now rcld`로 중지한 뒤 Sailboat 서비스를 시작하세요. 시스템 서비스라면 `--user`를 빼고 실행합니다.

일반 사용자로 설치한 경우, 로그아웃한 뒤에도 서비스가 계속 돌게 하려면 다음을 실행하세요.

```sh
loginctl enable-linger $USER
```

서비스 없이 포그라운드로 실행하려면 `sailboat serve`를 쓰면 됩니다.

### 기기 페어링

```sh
sailboat pair
```

QR 코드와 `rcl://pair?...` 링크가 나옵니다. 코드는 기본적으로 **5분 동안 한 번만** 쓸 수 있습니다. 여러 기기를 한 번에 연결하려면 `sailboat pair -uses 3 -ttl 30m`처럼 횟수와 유효 시간을 늘릴 수 있습니다(최대 20대, 24시간). 앱에서 QR을 스캔하거나(iOS·macOS) 링크를 붙여 넣으세요(모든 플랫폼).

페어링된 기기 관리:

```sh
sailboat devices                 # 목록
sailboat devices revoke <ID>     # 해제 (해당 기기는 즉시 연결이 끊김)
```

### 설정 파일

`~/.config/rcld/config.json`은 첫 실행 때 기본값으로 만들어집니다. 바꾼 뒤에는 `systemctl --user restart sailboat`로 재시작하세요.

```json
{
  "listenAddr": "127.0.0.1:7878",
  "tunnel": { "mode": "quick" },
  "projectsDir": "/home/me/projects",
  "scratchRetentionDays": 7,
  "permissionTimeoutSec": 0,
  "autoTrust": true,
  "previewLimitMB": 32,
  "rendezvous": { "url": "" },
  "apns": {},
  "docker": {}
}
```

| 키 | 설명 |
|---|---|
| `listenAddr` | HTTP/WebSocket 수신 주소. 터널을 쓸 때는 loopback(`127.0.0.1`)으로 두세요. |
| `tunnel.mode` | `quick`, `named`, `direct`, `none` 중 하나. 아래 표 참고 |
| `tunnel.lan` | `true`면 `quick`·`named` 터널과 함께 같은 네트워크의 기기가 이 서버에 직접 연결할 수도 있습니다. 기본값은 꺼짐. 아래 "LAN 직접 연결" 참고 |
| `tunnel.external` | 공유기 포트 포워딩으로 밖에서 닿는 주소(`"my.example.org:7878"`). `quick`·`named`와 함께 쓰고, 기본값은 빈 값(꺼짐). 아래 "포트 포워딩" 참고 |
| `projectsDir` | 앱에서 clone하거나 scratch 세션을 "프로젝트로 전환"할 때 만들어지는 위치 |
| `scratchRetentionDays` | 이 기간 동안 쓰지 않은 scratch 세션은 폴더째 삭제됩니다. `0`이면 삭제하지 않습니다. |
| `permissionTimeoutSec` | 앱에서 권한 요청에 답하지 않을 때 기다리는 시간(초). 지나면 터미널 프롬프트로 넘겨 앱에서는 답할 수 없게 됩니다. `0`(기본값)이면 답할 때까지 기다립니다(최대 7일). |
| `autoTrust` | Claude Code의 "이 폴더를 신뢰합니까" 질문에 자동으로 '예'라고 답할지 여부. 프로젝트를 등록했다는 것 자체가 그 폴더를 신뢰한다는 뜻이므로 기본값은 켜짐입니다. |
| `previewLimitMB` | 앱이 미리보기로 여는 파일의 최대 크기(MiB). 기본값은 `32`이고, 이보다 큰 파일은 미리보기 대신 내려받기를 권합니다. `0`이면 제한 없이 미리 봅니다(파일 전체를 앱 메모리에 올리므로 너무 큰 파일은 피하세요). |
| `claudePath` | 비워 두면 `PATH`에서 `claude`를 찾습니다. |
| `docker.path` | Docker 모드에서 쓸 실행 파일. 비워 두면 `PATH`의 `docker`이고, 없으면 macOS의 Docker 앱들이 두는 위치에서 찾습니다. |
| `docker.network` | 세션 컨테이너의 네트워크. 비워 두면 Linux에서는 `host`, macOS에서는 Docker의 기본 네트워크입니다. 아래 "Docker 모드" 참고 |
| `docker.hookHost` | (macOS) 컨테이너가 이 Mac에 닿을 때 쓰는 이름. 비워 두면 `host.docker.internal`입니다. |
| `docker.runArgs` | 컨테이너를 만들 때(`docker create`) 덧붙일 인자 목록. 예: `["-v", "/home/me/.ssh:/root/.ssh:ro", "--gpus", "all"]` |

### 터널 모드

| 모드 | 필요한 것 | 주소 | 이럴 때 쓰세요 |
|---|---|---|---|
| `quick` (기본) | 없음 | `https://<임의>.trycloudflare.com`. 재시작할 때마다 바뀜 | 바로 써 보고 싶을 때 |
| `named` | Cloudflare 계정과 도메인 | 고정 (예: `rcl.example.com`) | 계속 운영할 때 (권장) |
| `direct` | Tailscale이나 LAN | `http://100.x.y.z:7878` | 이미 VPN을 쓰고 있을 때 |
| `none` | 없음 | `127.0.0.1`만 | 개발할 때 |

**quick 터널의 주소가 바뀌면** 앱은 연결이 끊긴 상태가 됩니다. 이때는 둘 중 하나로 해결합니다.
- 서버에서 `sailboat pair`를 다시 실행하고 앱에서 링크를 다시 입력합니다. 이미 페어링된 기기라면 주소만 갱신됩니다.
- rendezvous를 설정해 두면(아래 4번) 앱이 새 주소를 자동으로 찾아갑니다.

**quick 대신 named를 써야 하는 경우.** quick 터널은 Cloudflare가 테스트용으로 제공하는 것이라 보장이 없습니다.
- 회사·학교·공용 Wi-Fi나 보안 DNS 중에는 `trycloudflare.com`을 통째로 막는 곳이 있습니다. 내 도메인은 이런 곳에서도 접속됩니다.
- quick 터널은 Cloudflare와 연결을 하나만 맺습니다(`ha-connections: 1`). 그 연결이 끊기면 다시 붙을 때까지 접속이 안 됩니다. named 터널은 연결을 넷 맺어 하나가 끊겨도 버팁니다.
- 주소가 바뀌지 않으므로 rendezvous 없이도 앱이 계속 같은 주소로 접속합니다.

단, 서버에서 Cloudflare로 나가는 연결 자체가 불안정하면 named 터널도 영향을 받습니다. 그때는 아래 `-protocol http2`를 같이 쓰세요.

**named 터널 설정 방법**
1. Cloudflare 대시보드에서 Zero Trust → Networks → Tunnels → **Create a tunnel**을 선택하고 종류는 Cloudflared로 합니다.
2. Public hostname을 `rcl.example.com`으로, Service를 `http://127.0.0.1:7878`(설정 파일의 `listenAddr`)로 지정합니다.
3. 설치 명령(`cloudflared service install eyJ...`)을 복사합니다. 명령 전체를 그대로 써도 되고 토큰만 써도 됩니다. 명령을 실제로 실행하지는 마세요. cloudflared는 Sailboat가 직접 실행합니다.
4. 서버에서 다음을 실행합니다. 설정 파일에 저장하고, 실행 중인 Sailboat에 세션을 유지한 채 적용한 뒤, 그 도메인이 이 서버로 연결되는지 확인합니다.
   ```sh
   sailboat tunnel named -hostname rcl.example.com -token 'cloudflared service install eyJ...'
   ```
   `-token`을 빼면 토큰을 입력하라고 묻습니다(셸 기록에 남지 않습니다). 이미 저장된 토큰이 있으면 그것을 씁니다.
5. 이미 페어링된 기기는 rendezvous가 설정되어 있으면 새 주소를 자동으로 찾아갑니다. 아니면 `sailboat pair`로 다시 페어링하세요.

`sailboat tunnel`만 실행하면 지금 설정과 공개 주소를 보여 주고, named 터널이면 접속되는지 확인합니다. `sailboat doctor`도 같은 확인을 합니다. quick으로 돌아가려면 `sailboat tunnel quick`을 실행합니다.

직접 설정 파일을 고쳐도 됩니다. 고친 뒤 `sailboat reload`를 실행하세요.
```json
"tunnel": { "mode": "named", "token": "eyJ...", "hostname": "rcl.example.com", "protocol": "http2" }
```

**UDP가 불안정한 네트워크.** cloudflared는 기본적으로 QUIC(UDP 7844)으로 Cloudflare에 연결합니다. 로그에 `timeout: no recent network activity`나 `datagram manager error`가 자주 보이면 HTTP/2(TCP)로 바꿔 보세요. `-protocol`은 quick 터널에도 쓸 수 있습니다. `auto`는 cloudflared에 맡기는 기본값입니다.
```sh
sailboat tunnel named -protocol http2
```

**포트 포워딩 (`tunnel.external`).** 공유기가 바깥 포트를 이 서버로 넘기게 해 두면 집 밖에서도 Cloudflare를 거치지 않고 직접 연결합니다. LAN 직접 연결과 같은 방식이라 앱은 LAN 주소, 외부 주소, 터널을 한꺼번에 시도하고 먼저 핸드셰이크를 마친 쪽을 씁니다. `quick`·`named`에서만 쓸 수 있고 `tunnel.lan`과 따로 켜고 끌 수 있습니다.

```sh
sailboat tunnel external my.example.org:7878   # 앱에 알려 줄 바깥 주소 (호스트 이름이나 IP, 포트)
sailboat tunnel external off
```

- 재시작 없이 적용되고 터널과 연결도 유지됩니다. 켜면 서버가 `listenAddr`의 포트를 모든 IPv4 주소에서 받습니다. 바깥 포트와 서버 포트는 달라도 됩니다(공유기에서 `8443 → 이 서버의 7878`로 넘겨도 `my.example.org:8443`을 씁니다).
- 이 주소도 소유자의 기기에만 알려 주고 새 페어링 링크에 들어갑니다. 공유 링크와 손님, rendezvous에는 담기지 않습니다. 설정 파일은 `"tunnel": { "mode": "named", "external": "my.example.org:7878" }`이고 고친 뒤에는 `sailboat reload`를 실행합니다.
- 서버가 하는 일은 주소를 알려 주는 것뿐입니다. 공유기 설정은 직접 해야 합니다.

공유기에서 할 일(일반):
1. 서버 컴퓨터에 고정 주소를 줍니다(DHCP 고정 할당).
2. 포트 포워딩: 프로토콜 TCP, 바깥(WAN) 포트 `7878` → 서버의 LAN 주소, 포트 `7878`.
3. 공인 IP가 바뀌는 집이라면 DDNS 이름(`my.example.org`)을 만들어 공유기나 서버가 갱신하게 합니다.
4. 휴대폰을 Wi-Fi가 아닌 모바일 데이터로 두고 `http://my.example.org:7878/healthz`가 `{"ok":true}`로 열리는지 봅니다. 안 열리면 포워딩이나 방화벽 문제입니다.

OpenWrt 예시(`192.168.1.50`이 서버, DDNS는 `ddns-scripts`로 따로 설정):

```sh
uci add firewall redirect
uci set firewall.@redirect[-1].name='sailboat'
uci set firewall.@redirect[-1].src='wan'
uci set firewall.@redirect[-1].src_dport='7878'
uci set firewall.@redirect[-1].dest='lan'
uci set firewall.@redirect[-1].dest_ip='192.168.1.50'
uci set firewall.@redirect[-1].dest_port='7878'
uci set firewall.@redirect[-1].proto='tcp'
uci set firewall.@redirect[-1].target='DNAT'
uci commit firewall && /etc/init.d/firewall reload
```

주의할 점:
- **CGNAT.** 통신사가 공인 IP를 여럿이 나눠 쓰게 하면(WAN 주소가 `100.64.0.0/10`이나 사설 주소) 포워딩은 밖에서 닿지 않습니다. `sailboat tunnel external`이 주소가 사설·CGNAT로 보이면 경고합니다. 이때는 Cloudflare 터널만 쓰세요.
- 내용은 Noise로 암호화되지만 연결 자체는 `http://`입니다. 열린 포트에서는 `/healthz`가 `{"ok":true}`만 답하고 `/`, `/share`(공유 페이지)는 404입니다. 공유 링크는 터널의 https 주소에서 여세요.
- 페어링된 키가 없는 상대는 핸드셰이크에서 거부됩니다. 서버는 인증 전 연결을 보호합니다. 핸드셰이크는 15초 안에 끝나야 하고, 인증 전 메시지는 8 KiB까지입니다. 같은 출처(IPv6는 /64)에서 동시에 8개까지 시도할 수 있고, 인증에 10분에 20번 실패하면 10분(되풀이하면 최대 1시간) 새 페어링을 받지 않습니다. 이미 페어링된 기기는 막힌 출처에서도 접속됩니다. 실패는 로그에 30초마다 한 줄로 요약됩니다.
- 페어링 코드는 영숫자 10자(약 50비트)에 5분 동안 한 번만 쓸 수 있어 위 제한으로는 추측할 수 없습니다. 그래도 긴 시간(`-ttl`)이나 여러 대(`-uses`) 코드는 필요한 동안만 쓰세요.
- 방화벽이 있다면 서버에서 `listenAddr`의 포트로 들어오는 접속을 허용해야 합니다.

**데스크톱 앱(이 Mac / 이 PC).** 서버 메뉴 → 다른 기기 연결 → **내 도메인**을 고르면 같은 설정을 할 수 있습니다. 화면에 Cloudflare에 넣을 Service 주소가 나오고, 적용한 뒤 도메인이 이 컴퓨터로 연결되는지 확인합니다.

Cloudflare Access 정책은 걸지 마세요. 앱은 브라우저 로그인 화면을 거칠 수 없습니다. 인증은 페어링 키와 Noise 핸드셰이크가 대신합니다.

**direct 모드 (Tailscale 예시)**

```json
"listenAddr": "100.64.0.3:7878",
"tunnel": { "mode": "direct", "hostname": "100.64.0.3:7878" }
```

**LAN 직접 연결 (`tunnel.lan`).** 집이나 사무실 안에서는 Cloudflare를 거치지 않고, 밖에서는 터널로 접속하는 모드입니다. `quick`과 `named`에서만 켤 수 있고, 다른 모드와 기존 설정에는 영향이 없습니다.

- 켜면 서버가 `listenAddr`의 포트를 모든 IPv4 주소에서 받습니다. 터널(cloudflared)은 그대로 `127.0.0.1`로 서버에 닿으므로 `listenAddr`는 loopback으로 두면 됩니다.
- 서버는 자기 LAN 주소(사설 IPv4 `10/8`·`172.16/12`·`192.168/16`, Tailscale의 `100.64/10`)를 알아내 10초마다 확인하고, 바뀌면 소유자의 기기에 알립니다. docker·가상 머신·브리지 인터페이스와 IPv6는 제외합니다. 공인 IPv6 주소는 방화벽이 없으면 서버를 인터넷에 드러내기 때문입니다.
- 앱은 그 주소를 서버 프로필에 기억하고, 연결할 때 LAN 주소를 먼저(약 0.3초 먼저) 시도하면서 터널도 이어서 시도합니다. Noise 핸드셰이크를 먼저 마친 쪽을 쓰고 다른 쪽은 닫습니다. 집 밖에서는 LAN 시도가 조용히 실패하고 터널로 접속되므로 눈에 띄게 늦어지지 않습니다. 같은 주소에 다른 기기가 있어도 서버 키가 맞지 않아 핸드셰이크에 실패할 뿐이고, 그때는 터널로 접속됩니다.
- 앱에서 어느 쪽으로 연결됐는지는 연결 표시(점)에 마우스를 올리거나, 서버 설정의 "연결 경로"에서 볼 수 있습니다. 터널로 연결된 채 LAN이 가능해져도 연결을 옮기지는 않습니다(터미널과 포트 포워딩이 끊기므로). 다음에 다시 연결할 때 LAN을 씁니다.
- LAN 주소는 소유자의 기기에만 알려 줍니다. 공유 링크와 손님 연결, rendezvous에는 담기지 않습니다. 새 페어링 링크에는 추가 파라미터로 들어가며 옛 앱은 무시합니다.
- 앱의 `http://` 접속은 direct 모드와 같은 방식이며(Android `usesCleartextTraffic`, iOS·macOS `NSAllowsArbitraryLoads`), 내용은 Noise로 암호화됩니다. 같은 네트워크의 다른 기기에도 `/healthz`와 `/ws`가 보이지만, 페어링된 키가 없으면 핸드셰이크에서 거부됩니다.

서버에서 켜고 끄기(실행 중인 Sailboat에 재시작 없이 적용되고 연결은 유지됩니다. quick 터널도 다시 시작하지 않으므로 주소가 바뀌지 않습니다).

```sh
sailboat tunnel lan on      # 같은 네트워크에서는 직접 연결도 받음
sailboat tunnel lan off
sailboat tunnel             # lan 켜짐 여부와 알려 주는 주소를 보여 줌
```

설정 파일을 직접 고친다면 `"tunnel": { "mode": "quick", "lan": true }`로 쓰고 `sailboat reload`를 실행합니다. 이미 페어링된 기기는 다음에 연결할 때 주소를 `server.info`로 받으므로 다시 페어링할 필요가 없습니다. 방화벽이 있다면 `listenAddr`의 포트(기본 7878)로 들어오는 LAN 접속을 허용해야 합니다.

**데스크톱 앱(이 Mac / 이 PC).** 서버 메뉴 → 다른 기기 연결에서 **인터넷** 또는 **내 도메인**을 고르면 아래에 "같은 네트워크에서는 직접 연결" 스위치가 나옵니다. 켜면 같은 설정이 `config.json`에 적용됩니다. 그 아래의 "외부 직접 연결 주소" 칸에 `my.example.org:7878`처럼 적으면 `tunnel.external`이 설정됩니다. 그 아래에 QR을 만들면 LAN 주소와 외부 주소도 링크에 들어갑니다.

### GitHub 연동

앱의 "프로젝트 추가 → GitHub" 탭은 **서버의 `gh` 로그인**을 그대로 씁니다. 서버에서 한 번 로그인해 두세요.

```sh
gh auth login
```

앱은 GitHub 토큰을 받거나 저장하지 않습니다. 목록 조회(`gh repo list`)와 clone(`gh repo clone`)을 모두 서버가 합니다.

### 서버 폴더와 프로젝트 파일 선택

**프로젝트 추가 → 서버 폴더**에서 폴더 이름을 누르면 하위 폴더가 열립니다. 오른쪽 **추가**를 누르면 해당 폴더를 바로 등록합니다. 자주 여는 경로는 별표로 저장하세요. 휴대폰에서는 **바로가기**에서 즐겨찾기와 등록한 프로젝트를 볼 수 있습니다.

- `Ctrl+F`로 현재 폴더를 검색하고 `Ctrl+L`로 경로를 직접 입력합니다. Mac에서는 `Ctrl` 대신 `⌘`을 사용하세요. 경로를 눌러도 입력창이 열립니다.
- `Alt+←`와 `Alt+→`로 방문 기록을 이동하고 `Alt+↑`로 상위 폴더를 엽니다. `Esc`로 검색을 지우거나 경로 입력을 취소합니다.
- **Git**을 누르면 저장소인 폴더만 남습니다. 조직이나 프로젝트별로 다른 탭이 필요하면 [플러그인 제작 가이드](PLUGINS.md)의 첫 예제를 참고하세요.

채팅의 **파일 첨부 → 프로젝트 파일 선택**에서 여러 폴더의 파일을 고르고, 하단의 선택 개수를 눌러 목록을 검토하세요. **첨부**를 누르면 세션 작업 폴더 기준의 `@경로`가 입력창에 들어갑니다. 파일이 다시 업로드되거나 메시지가 바로 전송되지는 않습니다.

**현재 폴더**는 화면에 있는 목록을 바로 필터링합니다. **프로젝트 전체**는 세션 작업 폴더와 그 아래에서 일치하는 항목을 최대 50개까지 보여 줍니다. Git이 무시하는 파일이나 방금 만든 파일이 검색에 없으면 폴더를 직접 열고 새로 고침하세요.

### workspace (worktree)

새 세션을 "격리된 workspace"로 시작하면 Sailboat가 `claude -w <이름>`으로 실행합니다.
- worktree는 `<프로젝트>/.claude/worktrees/<이름>`에 생기고, 브랜치 이름은 `worktree-<이름>`입니다. 분기 기준은 지금 체크아웃된 브랜치입니다.
- `claude -w`는 신뢰한 적 없는 폴더에서는 실행되지 않습니다. 그래서 Sailboat가 처음에 그 폴더의 신뢰를 먼저 처리합니다(`autoTrust`가 켜져 있을 때).
- 세션을 삭제하면 worktree 폴더는 지우고 브랜치는 남깁니다.
- `.claude/worktrees/`가 git 상태에 보이지 않게 하려면 프로젝트의 `.gitignore`에 추가하세요.

### Docker 모드

앱의 설정 → 서버에서 **Docker 모드**를 켜면, 그 뒤에 만드는 세션은 세션마다 따로 띄운 컨테이너에서 실행됩니다. 서버에는 프로젝트 파일만 두고, 컴파일러·런타임 같은 개발 환경은 컨테이너에 둡니다. 끄면 다시 서버에서 직접 실행합니다(일반 모드). 이미 만든 세션은 만들 때의 방식을 그대로 따릅니다.

- **Sailfile**: 프로젝트 폴더의 `Sailfile`이 개발 환경을 정합니다. 문법은 Dockerfile과 같습니다. `Dockerfile`은 배포용일 수 있어서 읽지 않습니다. 빌드 컨텍스트는 프로젝트 폴더이고, `Sailfile.dockerignore`가 있으면 그것을 따릅니다.
- Sailfile이 없는 프로젝트에서 세션을 만들면 앱이 템플릿(기본, Node.js, Python, Go, Rust, Java 등)을 고르거나 직접 작성하게 합니다. 고른 내용은 프로젝트 폴더에 `Sailfile`로 저장됩니다. 저장소에 커밋해 두면 다른 서버에서도 같은 환경을 씁니다.
- scratch 세션은 Sailfile이 없으면 "기본" 템플릿으로 실행합니다.
- **컨테이너는 세션과 수명이 같습니다.** 이름은 `sailboat-<세션 ID>`입니다. 세션이 멈추면(종료, 쉬는 세션 끄기, 서버 재시작) 컨테이너도 멈추고, 재개하면 같은 컨테이너를 다시 시작합니다. 그래서 세션 중에 `apt install` 등으로 설치한 것이 남아 있습니다. 세션을 삭제하면 컨테이너도 지웁니다.
- **멈춘 컨테이너 자동 삭제**: 앱의 설정 → 서버에서 시간을 정하면(1시간~30일, 기본은 삭제하지 않음), 세션이 멈춘 뒤 그 시간이 지난 컨테이너를 지워 디스크를 비웁니다. 세션과 프로젝트 파일은 그대로이고, 다시 시작하면 Sailfile로 컨테이너를 새로 만듭니다. 컨테이너 안에만 설치해 둔 것은 사라집니다.
- Sailfile을 고치면 다음에 세션을 시작할 때 이미지를 다시 빌드하고 컨테이너를 새로 만듭니다. 이때 컨테이너 안에만 있던 것은 사라집니다. 필요한 것은 Sailfile에 적어 두세요.
- 이미지 빌드는 세션의 터미널에서 진행됩니다. 처음에는 몇 분 걸릴 수 있고, 앱의 터미널 화면에서 진행 상황을 볼 수 있습니다. 빌드가 끝나야 첫 메시지가 전달됩니다.
- 프로젝트의 셸(터미널)도 Sailfile이 있으면 그 이미지의 일회용 컨테이너에서 열립니다.

컨테이너에 마운트하는 것:

| 대상 | 방식 |
|---|---|
| 프로젝트 폴더 (scratch 세션은 그 세션 폴더) | 서버와 같은 경로, 읽기·쓰기 |
| `~/.claude` | 같은 경로, 읽기·쓰기. Claude Code 로그인, 설정, skill, 대화 기록(transcript)을 서버와 함께 씁니다. 컨테이너의 Claude Code는 `CLAUDE_CONFIG_DIR`로 이 폴더를 쓰며, 그 설정 파일 `~/.claude/.claude.json`은 처음에 서버의 `~/.claude.json`을 복사해 만듭니다. |
| 서버의 `claude` 실행 파일, `sailboat` 실행 파일 | 읽기 전용. 이미지에 Claude Code를 설치할 필요가 없습니다. |
| (Codex 세션) `~/.codex`, 서버의 Codex 실행 파일 폴더 | `~/.codex`는 같은 경로로 읽기·쓰기(`CODEX_HOME`): 로그인, 설정, 대화 기록을 서버와 함께 씁니다. 실행 파일은 npm 패키지 안의 네이티브 바이너리를 읽기 전용으로 마운트합니다. Claude 세션에는 `~/.codex`를, Codex 세션에는 `~/.claude`를 넣지 않습니다. |
| 세션 설정·첨부 파일 폴더, 훅 소켓 폴더 | 훅·상태줄·첨부 파일용 |
| `~/.gitconfig` (있으면) | 읽기 전용. 커밋 작성자 정보 등을 컨테이너의 시스템 git 설정으로 이어받습니다. |

알아 둘 점:

- 서버의 `claude`는 glibc용 실행 파일이라 **Debian·Ubuntu 계열 이미지**를 써야 합니다(Alpine은 안 됩니다). 서버의 `claude`가 실행 파일이 아닌 스크립트라면(오래된 npm 설치) 마운트하지 않으니, 이미지에 직접 설치해 `PATH`에 두세요.
- 네트워크는 Linux에서 기본이 `host`입니다. 세션에서 띄운 개발 서버가 서버의 포트에서 그대로 열리므로 앱의 포트 열기·공유가 일반 모드와 똑같이 동작합니다. 세션끼리 포트가 겹칠 수 있는 것도 일반 모드와 같습니다.
- 컨테이너 안의 사용자는 이미지의 기본 사용자(보통 root)입니다. Sailboat를 root가 아닌 사용자로 돌리면 컨테이너에서 만든 파일이 root 소유가 될 수 있습니다. rootless Docker에서는 컨테이너의 root가 서버의 그 사용자에 대응하므로 이 문제가 없습니다.
- SSH 키나 `gh` 로그인은 컨테이너에 들어가지 않습니다. 필요하면 `docker.runArgs`로 마운트하세요.
- **보안 샌드박스가 아닙니다.** 개발 환경을 나누는 기능입니다. 컨테이너는 Claude Code 로그인 정보와 host 네트워크에 접근할 수 있습니다.
- Docker 모드에서는 어떤 에이전트의 세션이든 만들 수 있습니다. **Claude Code와 Codex**는 서버의 실행 파일과 로그인을 그대로 가져갑니다. 그 밖의 에이전트는 서버의 실행 파일이 단독 실행 파일(ELF)이면 마운트해 쓰고, 스크립트(Node 등)면 이미지에 같은 이름의 명령이 있어야 하므로 Sailfile에서 설치하세요. 이들의 로그인·설정 폴더는 Sailboat가 위치를 모르기 때문에 가져가지 않습니다. `docker.runArgs`로 마운트하거나 컨테이너 안에서 로그인하세요.
- Codex 세션의 컨테이너는 `--security-opt seccomp=unconfined`로 만듭니다. Codex가 명령을 실행할 때 쓰는 자체 샌드박스(bwrap)가 네임스페이스를 만드는데, Docker의 기본 seccomp 프로파일이 이를 막기 때문입니다. 이 옵션이 없으면 Codex의 모든 명령 실행이 실패합니다.
- Codex의 네이티브 바이너리는 정적 링크라 Alpine 이미지에서도 실행됩니다. 이미지에 CA 인증서(`ca-certificates`)가 없으면 서버의 CA 묶음을 대신 씁니다.
- 서버의 `~/.claude/settings.json`이나 `~/.codex/config.toml`에 서버에만 있는 프로그램을 부르는 훅·MCP 서버가 있으면 컨테이너 안에서는 실패할 수 있습니다.
- 이미지 이름은 `sailboat-env:p-<프로젝트 ID>`입니다. 프로젝트를 앱에서 제거하면 이미지와 그 세션들의 컨테이너를 지웁니다(Sailfile과 폴더는 남깁니다).

#### macOS에서의 Docker 모드

macOS에서 Sailboat를 실행할 때("이 Mac에서 실행" 포함)도 Docker 모드를 쓸 수 있습니다. Docker Desktop, OrbStack, Colima처럼 Linux 컨테이너를 실행하는 Docker가 필요합니다. macOS의 Docker는 Linux 가상 머신에서 컨테이너를 돌리므로 Linux 서버와 다음이 다릅니다.

- **실행 파일을 내려받습니다.** Mac용 실행 파일은 컨테이너에서 실행할 수 없어서, Mac에 설치된 것과 같은 버전의 Linux용 Claude Code(`downloads.claude.ai`)와 Codex(npm 레지스트리)를 처음 한 번 내려받아 데이터 폴더의 `docker/`에 둡니다(각각 수백 MB, 체크섬 확인). Mac의 Claude Code·Codex가 업데이트되면 새 버전을 다시 받고 이전 것은 서버를 다시 시작할 때 지웁니다. 진행 상황은 세션의 터미널에 나옵니다.
- **컨테이너용 Sailboat**: 컨테이너의 훅에는 Linux용 `sailboat`가 필요합니다. Halyard 앱에는 들어 있고, `scripts/install.sh`도 함께 빌드해 둡니다. 실행 파일 옆에 `sailboat-linux-arm64`(또는 `amd64`)가 없으면 같은 버전의 GitHub 릴리즈에서 받습니다.
- **Claude Code 로그인**: Mac의 Claude Code는 로그인 정보를 키체인에 두므로 컨테이너가 쓸 수 없습니다. 처음 만든 Docker 세션의 터미널 화면에서 한 번 로그인하세요. 그 로그인은 `~/.claude/.credentials.json`에 남아 이후의 컨테이너가 함께 씁니다. `claude setup-token`으로 만든 토큰을 Sailboat의 환경 변수 `CLAUDE_CODE_OAUTH_TOKEN`으로 주어도 됩니다. Codex는 `~/.codex/auth.json`을 그대로 씁니다(로그인 정보를 키체인에 두도록 설정했다면 컨테이너에서 다시 로그인해야 합니다).
- **훅은 TCP로 받습니다.** 컨테이너는 Mac의 소켓 파일을 쓸 수 없어서, Sailboat가 `127.0.0.1`의 임의 포트에서 훅을 받고 컨테이너는 `host.docker.internal`로 접속합니다. 이 포트는 세션의 토큰이 있는 요청만 처리하며, 페어링이나 기기 관리는 받지 않습니다.
- **네트워크와 포트**: 기본 네트워크가 `host`가 아니라 Docker의 기본(bridge)입니다. 컨테이너에서 띄운 개발 서버는 Mac의 포트에 열리지 않지만, 앱의 포트 열기와 공유는 컨테이너 안으로 연결해 주므로 그대로 쓸 수 있습니다. 다만 앱의 "열려 있는 포트" 목록에는 나오지 않으니 포트 번호를 직접 입력하거나 에이전트에게 공유해 달라고 하세요. Mac의 브라우저에서 직접 열려면 `docker.runArgs`에 `-p`를 주어야 합니다.
- **폴더 공유**: 프로젝트 폴더가 Docker가 공유하는 위치(Docker Desktop의 기본은 `/Users`, `/Volumes`, `/private`, `/tmp`) 안에 있어야 합니다.
- `~/.gitconfig`의 `credential.helper = osxkeychain` 같은 Mac 전용 설정은 컨테이너의 git에서 동작하지 않습니다.
- Windows에서는 Docker 모드를 쓸 수 없습니다.

Linux 서버에서도 `docker.network`를 `host`가 아닌 값으로 두면 포트는 같은 방식(컨테이너 안으로 연결)으로 열립니다.

### Claude 계정 여러 개 쓰기

서버에 이미 로그인된 Claude Code가 첫 계정으로 나옵니다. 따로 할 일은 없습니다.

- **추가**: 앱의 설정 → "Claude 계정" → "계정 추가". 로그인 페이지가 브라우저에서 열리면 추가할 계정으로 로그인하고, 페이지에 나온 코드를 앱에 붙여 넣습니다. 서버에 브라우저가 없어도 됩니다. 브라우저에 다른 계정이 로그인되어 있다면 그 계정으로 승인되지 않게 확인하세요.
- **새 세션의 계정**: 같은 화면에서 계정을 누르면 이후에 만드는 세션이 그 계정으로 실행됩니다. 있던 세션은 바뀌지 않습니다.
- **세션의 계정 바꾸기**: 세션의 더보기 메뉴 → "Claude 계정…". 실행 중이면 확인을 받고 세션을 다시 시작하며 대화는 이어집니다. 일하는 중인 세션은 옮길 수 없습니다.
- **제거**: 계정의 더보기 → "제거". 로그아웃하고 서버에서 로그인 정보를 지웁니다. 세션과 대화는 남고 다음 시작부터 기본 계정을 씁니다.

추가한 계정은 설정, skill, 대화 기록을 서버의 `~/.claude`와 함께 쓰고 로그인만 따로 가집니다(`~/.local/share/rcld/accounts/`). 로그인이 필요한 MCP 서버는 계정마다 한 번씩 로그인해야 합니다. 사용 한도에 닿아도 계정을 자동으로 바꾸지 않습니다. Windows 서버에서는 계정을 추가할 수 없습니다. Docker 모드 세션은 Linux 서버에서만 추가한 계정으로 실행할 수 있습니다.

### 권한 건너뛰기 (bypass)

모든 세션은 `--allow-dangerously-skip-permissions`로 시작합니다. 그래서 앱에서 언제든 bypass로 바꿀 수 있습니다.
- Sailboat가 root로 실행 중이면 claude에 `IS_SANDBOX=1`을 붙입니다. Claude Code가 root에서 bypass를 거부하지 않게 하기 위해서입니다.
- 처음 bypass를 켤 때 뜨는 확인 창은 세션별 설정으로 건너뜁니다. 대신 앱이 직접 경고합니다.
- bypass에서는 Claude가 묻지 않고 모든 명령을 실행합니다. 격리된 서버나 컨테이너에서만 쓰세요.

## 2. 앱 빌드

`client/` 폴더에서 빌드합니다. Flutter 3.47 이상이 필요합니다.

| 플랫폼 | 명령 | 비고 |
|---|---|---|
| macOS | `flutter build macos` | Mac에서 빌드합니다. 카메라(QR 스캔)와 네트워크 entitlement는 이미 넣어 두었습니다. |
| Windows | `flutter build windows` | Windows에서 빌드합니다. QR 스캔은 지원하지 않으니 링크를 붙여 넣으세요. |
| iOS | `flutter build ios` 또는 Xcode에서 실행 | Apple Developer 서명이 필요합니다. `ios/Runner.xcworkspace`를 열고 Signing에서 Team을 지정하세요. |
| Linux | `flutter build linux` | 개발용입니다. `libsecret-1-dev`가 필요합니다. |

앱 버전(설정 → 정보)은 빌드할 때 넣습니다. 예: `flutter build apk --release $(../scripts/app_version.sh)`. 최근 태그에서 버전을 가져오며, 빼고 빌드하면 `0.1.0 (1)`로 표시됩니다.

### 자동 업데이트

macOS, Windows, Android 앱은 6시간마다 GitHub의 최신 릴리스를 확인합니다. 받은 파일은 GitHub이 알려 주는 SHA-256과 맞을 때만 설치합니다. 설정 → 정보에서 끄거나 직접 확인할 수 있습니다.

| 플랫폼 | 동작 |
|---|---|
| macOS | DMG를 미리 내려받고, "업데이트"를 누르면 앱을 교체한 뒤 다시 엽니다. 앱이 응용 프로그램 폴더처럼 쓸 수 있는 폴더에 있어야 합니다. |
| Windows | 설치 프로그램으로 깔았으면 설치 파일을, 압축을 풀어 쓰면 zip을 미리 내려받습니다. "업데이트"를 누르면 앱을 닫고 설치한 뒤 다시 엽니다. 모든 사용자용으로 설치했다면 관리자 권한을 묻습니다. |
| Android | 새 버전을 알려 주고, "업데이트"를 누르면 APK를 받아 시스템 설치 화면을 엽니다. 처음에는 "출처를 알 수 없는 앱 설치"를 허용해야 합니다. |

데스크톱에서 업데이트하면 앱에 든 Sailboat도 다시 시작되므로 그 컴퓨터에서 실행 중인 세션이 멈춥니다. 다른 서버의 Sailboat는 업데이트하지 않습니다.

릴리스를 만들 때 지킬 것:

- 태그는 `v0.8.54` 형식이고, 앱은 그 태그의 `scripts/app_version.sh`로 빌드합니다. 버전을 넣지 않으면 `0.1.0`이라서 항상 업데이트가 뜹니다. 디버그 빌드는 업데이트를 확인하지 않습니다.
- 파일 이름은 `.dmg`, `-Setup.exe`, `-windows-x64.zip`, `.apk`로 끝나야 합니다. 해당 파일이 없는 플랫폼에는 업데이트가 뜨지 않습니다.
- 파일을 모두 올린 뒤에 공개합니다. 초안과 사전 릴리스는 앱에 보이지 않습니다.
- APK는 항상 같은 키로 서명합니다. 키가 다르면 Android가 설치를 거부합니다.

번들 ID 기본값은 `dev.remotecl.remoteCl`입니다. 본인 것으로 바꾸려면 Xcode의 Signing & Capabilities에서 수정하세요.

## 3. iOS 푸시 알림 (선택)

앱이 백그라운드에 있을 때도 "작업 완료", "권한 필요", "질문" 알림을 받으려면 설정합니다.

1. Apple Developer → Keys에서 **APNs 키(.p8)** 를 만들고 Key ID와 Team ID를 메모합니다.
2. Xcode의 Runner → Signing & Capabilities에서 **+ Capability → Push Notifications**를 추가합니다.
3. `.p8` 파일을 서버로 복사합니다(예: `~/.config/rcld/AuthKey_ABC123.p8`). 그리고 설정 파일에 다음을 넣습니다.
   ```json
   "apns": {
     "keyPath": "/home/me/.config/rcld/AuthKey_ABC123.p8",
     "keyId": "ABC123",
     "teamId": "TEAM123456",
     "bundleId": "dev.remotecl.remoteCl"
   }
   ```
   Xcode에서 실행한 디버그 빌드는 sandbox 토큰을 씁니다. 앱이 이를 자동으로 서버에 알립니다.
4. Sailboat를 재시작한 뒤 앱을 실행하면 알림 권한을 묻습니다.

알림은 **그 순간 앱이 서버에 연결되어 있지 않은 기기**에만 보냅니다.

## 4. Rendezvous (선택)

quick 터널을 쓰면서도 주소가 바뀔 때마다 다시 페어링하기 싫다면, 작은 Cloudflare Worker를 하나 배포합니다. 무료 플랜으로 충분합니다.

```sh
cd rendezvous
npm install
npx wrangler kv namespace create RCL      # 출력된 id를 wrangler.toml에 붙여넣기
npx wrangler deploy                        # https://rcl-rendezvous.<you>.workers.dev
```

서버 설정 파일에 다음을 넣고 재시작한 뒤, 페어링을 한 번 다시 하세요. 페어링 링크에 rendezvous 주소가 들어갑니다.

```json
"rendezvous": { "url": "https://rcl-rendezvous.<you>.workers.dev" }
```

Worker는 서버 ID별로 현재 주소 하나만 저장합니다. 앱은 그 주소를 받아도 Noise 핸드셰이크로 서버 키를 확인한 뒤에야 사용합니다. 그래서 Worker를 신뢰할 필요는 없습니다.

## 5. 문제 해결

| 증상 | 확인할 것 |
|---|---|
| 앱에 "Offline"이 표시됨 | 서버에서 `sailboat status`로 public URL을 확인합니다. quick 모드에서 주소가 바뀌었다면 다시 페어링하세요. |
| "The server refused this device" | 기기가 해제(revoke)되었거나 페어링 코드가 만료되었습니다. `sailboat pair`로 다시 페어링하세요. |
| 세션이 계속 "Starting"에 머무름 | 앱의 터미널 화면을 열어 보세요. 로그인 요청 같은 대화상자가 떠 있을 수 있습니다. 서버에서 `claude`를 직접 한 번 실행해 로그인하세요. |
| 권한 요청이 앱에 안 뜸 | 세션의 권한 모드가 `bypassPermissions`이거나 `auto`일 수 있습니다. `auto`에서는 Claude가 스스로 판단합니다. |
| 전반적인 점검 | `sailboat doctor`를 실행하세요. 로그는 `journalctl --user -u sailboat -f`로 볼 수 있습니다. |
