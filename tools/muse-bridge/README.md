# AP-Phone 중계기 (Muse 등 외부 에이전트용)

집 안의 항상 켜진 컴퓨터(Mac·NAS 등)에서 돌리는 작은 프로그램입니다. AP-Phone **본체**와 리모트 프로토콜(`Sources/Protocol/RemoteProtocol.swift`)로 통신하고,
바깥(예: Muse)에는 단순한 HTTP 명령 몇 개만 보여 줍니다. 파이썬 3.9 이상, 표준 라이브러리만 씁니다.

> 상태: 단위 테스트(`python3 -m unittest`)는 가짜 본체로 통과했습니다. **실제 본체(아이폰)와는 아직 확인하지 않았습니다.**

## 보안 원칙
- 본체 PIN 과 중계기 토큰은 **환경변수로만** 줍니다. 코드·문서·저장소·명령줄 인자에 쓰지 않습니다.
- 기본은 `127.0.0.1` 에서만 듣습니다. 인터넷에 직접 열지 마세요(필요하면 신뢰할 수 있는 터널/VPN 뒤에서).
- 허용한 명령만 전달합니다: 재생·일시정지·다음·이전·정지·셔플·반복·볼륨·검색·플레이리스트 만들기. **삭제·이름 바꾸기·비우기는 막혀 있습니다.**

## 실행
```bash
export APPHONE_PIN='본체 설정 ▸ 역할 에 표시된 PIN'
export APPHONE_BRIDGE_TOKEN='길고 무작위한 값'
python3 apphone_bridge.py --host <본체 IP> --port <본체 포트>
# Bonjour 검색: pip install zeroconf 후 --host/--port 생략
```
본체 앱은 켜져 있고(화면 잠김·절전 주의) 같은 와이파이에 있어야 합니다. 포트는 본체가 켤 때마다 달라질 수 있어 Bonjour 검색을 권합니다.

## HTTP (모든 요청에 `Authorization: Bearer <토큰>`)
| 요청 | 설명 |
|---|---|
| `GET /state` | 지금 곡·대기열·재생 상태 |
| `GET /sources` | 서버(소스) 목록 |
| `GET /search?q=이름` | 폴더·파일 이름 검색 |
| `POST /command` `{"name":"next"}` / `{"name":"setVolume","volume":0.5}` | 조작 |
| `POST /playlist` `{"name":"…","tracks":[{"sourceID","path","title"}]}` | 곡을 직접 지정해 플레이리스트 만들기 |
| `POST /playlist/from-list` `{"name":"…","list":"아티스트 - 제목\n…"}` | 목록을 NAS 와 맞춰 봄(만들지 않음). 결과: 찾은 곡 수·못 찾은 곡·후보가 여럿인 곡 |
| 〃 + `"confirm": true` | 확인한 뒤 찾은 곡만으로 실제로 만듦 |

## 곡 맞추기 규칙 (`matcher.py`)
- 한 줄에 한 곡: `아티스트 - 제목` 또는 `제목`. 번호·불릿·따옴표는 무시.
- 파일명에 제목 단어가 모두 있고, 아티스트 단어가 경로에 절반 이상 있으면 후보. 괄호 안(리마스터 표기)은 비교에서 뺍니다.
- 같은 곡이 **다른 서버**(집·학교)에 같은 상대 경로로 있으면 한 곡. 같은 서버 안의 다른 폴더(FLAC/DSD)는 **후보가 여럿**으로 돌려줍니다(사람이 고름).
- 파일 안 태그는 보지 않고 이름·경로만 봅니다. 이름이 많이 다른 곡은 못 찾을 수 있습니다.
- 서버의 폴더 목록이 본체에 저장돼 있지 않으면(폴더를 한 번도 안 열었으면) 그 폴더의 곡은 후보에 없습니다.

## Tailscale 로 Muse 와 잇기 (권장)
Muse 쪽 조건(Muse 가 알려 준 것): 보안 저장소의 토큰은 **호스트의 MagicDNS 이름(예: `nas.tail1234.ts.net`)으로 공개 인증서 HTTPS 접속을 할 때만** 요청에 붙습니다.
평문 HTTP 나 tailnet IP 주소로 부르면 토큰이 붙지 않아 401 이 납니다. 그래서 중계기를 `tailscale serve` 로 HTTPS 로 내보내야 합니다.

순서:
1. **먼저 같은 와이파이에서 시험합니다**(Tailscale 없이). 중계기를 켜고 `curl -H "Authorization: Bearer $APPHONE_BRIDGE_TOKEN" http://127.0.0.1:8787/state` 가 지금 곡을 돌려주는지, `POST /command {"name":"next"}` 로 다음 곡이 넘어가는지 봅니다.
2. 되면 중계기 호스트(NAS 권장)에 Tailscale 을 설치하고, tailnet 관리 화면에서 **MagicDNS 와 HTTPS 인증서**를 켭니다.
3. 중계기는 **`--listen 127.0.0.1` 그대로** 두고, 호스트에서 `tailscale serve` 로 HTTPS 로 노출합니다. 예: `tailscale serve --bg 8787`
   (Tailscale 버전에 따라 문법이 다릅니다. `tailscale serve --help` 로 확인하세요.) 그러면 `https://<호스트>.<tailnet>.ts.net/` 이 중계기(127.0.0.1:8787)로 이어집니다. 인터넷(funnel)은 켜지 않습니다.
4. Muse 를 tailnet 에 조인합니다(Muse 가 주는 승인 링크를 사용자가 승인).
5. Muse 의 보안 저장소에 토큰을 등록하고, **MagicDNS 이름의 https 주소**로만 호출하게 합니다. IP·http 는 쓰지 않습니다.
6. 계속 쓰려면 `service/` 의 예시로 부팅 때 자동 시작하게 합니다(`tailscale serve --bg` 설정은 유지됩니다).

보안:
- 토큰은 Muse 의 보안 저장소에, 본체 PIN 은 중계기 호스트에만 둡니다(Muse 에는 주지 않습니다).
- `--listen` 을 tailnet 주소나 `0.0.0.0` 으로 바꾸지 마세요. 평문 HTTP 가 열립니다. 중계기는 항상 127.0.0.1 에서만 듣고 HTTPS 는 `tailscale serve` 가 맡습니다.

필요한 조건: ① 중계기 호스트가 항상 켜져 있을 것(NAS 권장) ② 본체(아이폰)가 깨어 있고 같은 집 와이파이에 있을 것.
중계기 호스트와 본체는 같은 와이파이여야 합니다(Bonjour 검색·직접 연결). Tailscale 은 Muse ↔ 중계기 구간만 잇습니다.

## Windows PC 에서 돌릴 때
- 파이썬 3.9 이상을 설치하고 `py -3 --version` 이 나오는지 확인합니다.
- **같은 폴더의 `service/run-bridge.ps1`**: PIN·토큰은 `%USERPROFILE%\.apphone-bridge.env` 에서 읽습니다(권한을 본인만 읽게 제한하는 명령이 파일 맨 위 주석에 있습니다). 스크립트의 `본체IP`·`본체포트` 자리를 채웁니다.
- **자동 시작**: 관리자 PowerShell 에서 `service/register-task.ps1` 을 한 번 실행하면 로그온 때 자동 실행·실패 시 재시작하는 작업이 등록됩니다. 서비스로 만들고 싶으면 NSSM 같은 도구를 쓸 수 있습니다(로그인 없이 부팅만으로 시작).
- **절전 끄기**: 설정 ▸ 시스템 ▸ 전원에서 절전(잠자기)을 "안 함"으로, 네트워크 어댑터의 "전원을 끄도록 허용"도 끕니다. PC 가 잠들면 Muse 요청이 모두 실패합니다.
- 시험(PowerShell): `Invoke-RestMethod -Headers @{Authorization="Bearer $env:APPHONE_BRIDGE_TOKEN"} http://127.0.0.1:8787/state`
- Windows 방화벽은 127.0.0.1 만 쓰므로 새 규칙이 필요 없습니다. `tailscale serve` 도 Windows 에서 같은 명령으로 됩니다.
- PC 는 본체(아이폰)와 **같은 와이파이**여야 합니다(유선 LAN 이어도 같은 공유기·같은 망이면 됩니다).

## 집(Windows PC)과 사무실(Mac)처럼 장소마다 다른 호스트를 쓸 때
- **장소마다 중계기를 하나씩** 돌립니다. 각각 자기 장소의 와이파이에서 본체를 찾아 붙습니다.
  - 집(Windows): `service/run-bridge.ps1` 의 실행 줄에서 `--host/--port` 를 빼고 `--site home` 을 붙입니다.
  - 사무실(Mac): `python3 apphone_bridge.py --site office` (Mac 에서도 `pip3 install zeroconf` 후 Bonjour 검색). 자동 시작은 `service/com.example.apphone-bridge.plist`.
- `--host/--port` 를 주지 않으면 **연결할 때마다 Bonjour 로 본체를 다시 찾습니다.** 그래서 본체(아이폰)를 들고 장소를 옮겨도 그 장소의 중계기가 알아서 붙습니다.
- 중계기는 본체를 못 찾아도 꺼지지 않습니다. 요청이 오면 다시 찾아봅니다.
- 두 중계기는 각자 tailnet 이름(예: `home-pc.<tailnet>.ts.net`, `office-mac.<tailnet>.ts.net`)을 갖습니다. **Muse 는 두 주소를 다 알고, 먼저 `GET /health` 를 불러** `"hostConnected": true` 인 쪽에 명령을 보내면 됩니다.
  예: `{"bridge":"up","site":"office","hostConnected":true,"reason":null}`
- **토큰은 두 중계기에 같은 값**을 씁니다. Muse 의 보안 저장소에 한 번만 등록하면 됩니다(두 호스트를 같은 사람이 관리하므로 신뢰 범위가 같습니다. 새 토큰으로 바꿀 때는 두 호스트와 Muse 를 함께 바꿉니다).
- **PIN 은 각 호스트에만** 둡니다(각자의 `.apphone-bridge.env` 등). Muse 에는 주지 않습니다. 본체가 같은 아이폰이면 두 곳의 PIN 은 같은 값입니다.
- 아이폰이 있는 장소의 중계기만 본체에 붙습니다. 다른 쪽에서 `/state` 나 명령이 실패(502)하는 것은 **정상**입니다. 어느 쪽으로 보낼지는 `/health` 로 정하는 것이 가장 깔끔합니다.
- 집 PC 가 꺼져 있거나 본체가 사무실에 있으면 집 중계기는 `hostConnected:false` 로 답합니다(오류가 아니라 정상 응답).

## 같은 집에 본체가 둘 이상일 때 (예: 침실 아이폰 + 거실 아이패드)
같은 와이파이에 본체가 둘이면 Bonjour 검색이 둘을 다 찾습니다. 중계기 하나가 **별칭**으로 둘을 모두 맡습니다.
1. `config.example.json` 을 복사해 `%USERPROFILE%\\.apphone-bridge.json`(Mac 은 `~/.apphone-bridge.json`)으로 저장하고 채웁니다.
   - `alias`: Muse 가 부를 짧은 이름(영문 권장: `bedroom`, `living`)
   - `match`: 본체 기기 이름의 일부(대소문자 무시). AP-Phone 이 알리는 이름은 그 기기의 이름입니다(리모트의 "본체 N대 발견" 목록에 보이는 이름).
   - `pin`: 그 본체의 PIN. **이 파일은 저장소에 올리지 않고 본인만 읽게 합니다**(`icacls`/`chmod 600`).
2. 이 설정 파일이 있으면 `APPHONE_PIN` 은 필요 없고, `APPHONE_BRIDGE_TOKEN` 만 지정합니다. `--host` 를 주면 설정 파일은 무시하고 한 대만 씁니다.
3. 요청에 어느 본체인지 `host` 를 붙입니다: `GET /state?host=living`, `POST /command {"name":"next","host":"bedroom"}`. 본체가 둘 이상인데 `host` 가 없으면 502(어느 본체인지 지정하라는 안내)로 답합니다.
4. `GET /health` 는 모든 본체의 연결 상태를 `hosts` 에 돌려줍니다: `{"hosts":{"bedroom":{"hostConnected":true},"living":{"hostConnected":false,"reason":"…"}}, "hostConnected": true}`.
- 두 본체는 각자 대기열·플레이리스트를 갖습니다. 플레이리스트를 만들 때도 `host` 로 어느 쪽에 만들지 정합니다.
- 본체가 다른 장소(사무실 Mac 쪽 중계기)에 있으면 그쪽은 `hostConnected:false` 가 정상입니다.
