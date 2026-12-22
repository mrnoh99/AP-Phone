# AP-Phone 인수인계 문서

> 홈 화면에 보이는 앱 이름은 **AllPlayer** 다. 저장소·Xcode 프로젝트·번들 ID·코드 안의 이름은 AP-Phone/apphone 그대로 둔다(바꾸면 저장된 설정이 사라진다).

작성 시점: 빌드 81 (`main`). 이 문서는 다음 작업자(사람 또는 Claude 세션)가 맥락 없이 바로 이어 갈 수 있게 정리한 것이다.
기기 검증 여부는 항상 "CI 통과"와 "기기에서 확인됨"을 구분해 적는다. 아래 "검증 상태"를 보라.

## 1. 앱이 하는 일

AP-Phone = **AllPlayerRemote 와 같은 화면(`RemoteKit/`) + 이 기기 안에서 음악을 재생하는 AllPlayer 엔진(`Sources/`)**.
아이폰·아이패드·Mac(Mac Catalyst)에서 돈다. 하나의 앱이 세 가지 **역할**을 가진다(설정 ▸ 역할, 첫 실행 때 선택).

| 역할 | 엔진 | 화면이 붙는 곳 | 다른 기기의 접속 |
|---|---|---|---|
| 단독 | 이 기기에서 돈다 | 이 기기 안(127.0.0.1) | 받지 않는다(`LoopbackGuard` 가 거절) |
| 본체 | 이 기기에서 돈다(음악 소스·재생) | 이 기기 안(127.0.0.1) | 받는다. Bonjour 로 알리고 PIN 으로 인증 |
| 리모트 | 없다 | 근처 본체를 찾아 접속 | 해당 없음. 본체 PIN 만 입력 |

- 음악 소스(외장하드 폴더·SMB 서버)와 비밀번호는 **엔진이 도는 기기(단독·본체)** 에만 있다. 리모트는 본체가 보내 주는 목록만 본다.
- SMB 서버 정보는 iCloud 로 같은 Apple 계정의 기기끼리 동기화된다(`CloudSync`). 비밀번호는 iCloud 키체인. 외장하드 폴더는 기기마다 따로다.
- PIN(4자리)은 **본체↔리모트 인증용**이다. SMB 접속과 무관하다.
- 사용자가 정하는 **기기 이름**(설정 ▸ 역할)이 본체 이름(리모트에 표시)·리모트 이름(본체에 표시)으로 쓰인다. 안 정하면 기기 이름(iOS 는 "iPhone"/"iPad" 같은 일반 이름만 준다).

## 2. 저장소 구조

```
RemoteKit/   AllPlayerRemote 에서 가져온 화면·통신(정적 라이브러리). 공개 진입점 RemoteKitRoot
Sources/     AllPlayer 에서 가져온 엔진(재생·SMB·플레이리스트·원격 서버·Apple Music 호스트)
APPhone/     앱 본체: 시작/역할 선택/설정 화면(APPhoneApp, RoleViews, SettingsView)
Support/     Info.plist, entitlements
Config/      서명 설정
Tests/       단위 테스트(APPhoneTests)
scripts/     bump-build.sh, sync-check.sh
docs/        검증-체크리스트.md, sync-base.txt, 이 문서
project.yml  XcodeGen 정의(AP-Phone.xcodeproj 는 CI 봇이 다시 만들어 커밋한다)
```

- **Info.plist 는 `project.yml` 에서 생성된다.** 값은 `project.yml` 에서 고친다(CI 가 생성본을 커밋한다). 직접 고친 값은 다음 생성 때 사라진다.
- `Sources/` 는 AllPlayer, `RemoteKit/` 은 AllPlayerRemote 에서 가져온 코드다. **원본을 고치면 여기에도 반영한다**(기준 커밋은 `docs/sync-base.txt`, 확인은 `scripts/sync-check.sh`).
- 프로토콜 파일은 두 벌이다: `Sources/Protocol/RemoteProtocol.swift`(엔진) ↔ `RemoteKit/FWProtocol.swift`(리모컨). 필드를 추가할 때는 **양쪽에, 옵셔널(`= nil`)로** 넣는다.
- 엔진 쪽(`Sources/`)과 화면 쪽(`RemoteKit/`)은 서로의 타입을 모른다. 데이터는 UserDefaults 키(예: `apphone.localMode`, `apphone.local.filePort`, `apphone.deviceName`)와 프로토콜 메시지로만 오간다.
- 같은 이름의 타입이 두 모듈에 있을 수 있다(예: `AppInfo`). APPhone 쪽에서는 `RemoteKit.AppInfo` 처럼 모듈을 붙여 쓴다.
- 새 파일은 `git add -A` 로 반드시 추가한다(`git commit -am` 은 새 파일을 빼먹는다. 실제로 빌드가 깨진 적이 있다).

## 3. 두 개의 통신 길

한 앱 안에 통신이 둘이다. 서로 독립이라 한쪽만 연결될 수 있다.

1. **파일(AllPlayer) 프로토콜**: `RemoteControlServer`(엔진) ↔ `FWPlayerClient`(화면). Bonjour 서비스 `fwRemoteServiceType`, 길이 접두 JSON. 폴더 목록, 플레이리스트, 파일 대기열, 파일 재생.
   - 본체는 PIN 으로 인증(`authenticate(pin:)`). 리모트는 본체 이름별로 PIN 을 키체인(`FWPINStore`)에 기억한다.
   - 지난번 연결 주소(IPv4)를 먼저 시도하고 안 되면 Bonjour 주소로 간다. PIN 이 거절되면 기억한 주소를 버리고 Bonjour 로 다시 찾는다.
2. **Apple Music 전송**: `LANTransport`(TCP) + `MultipeerService`(Multipeer 폴백). 암호키는 페어링 코드(= 본체 PIN)에서 만든다. 곡 정보·재생 위치·Apple Music 제어.
   - 본체 쪽 `LANTransport` 는 최대 4개의 동시 연결을 받는다(`conns`, `readyConns`). 연결별 이름(`connNames`)은 이 앱 안의 화면(loopback)을 뺀 리모트 이름 목록이 된다.

화면 상단 **안테나** 메뉴: "연결된 기기"(자신 이외), "이 기기"(입력한 이름), 설정, 연결 진단, 다시 연결. 단독·본체에서 안테나가 보여 주는 연결 상대는 자기 자신(루프백)이다. 본체의 리모트 이름은 `RemoteKitHooks.connectedRemotes` 로 온다.

## 4. 개발·배포 규칙 (CLAUDE.md 와 같은 내용)

- 앱에 영향을 주는 변경은 커밋 전에 `scripts/bump-build.sh` 로 빌드 번호를 올린다(문서·워크플로만 바꾸면 제외).
- **PR 을 만들지 않고 `main` 에 직접** 푸시한다. 푸시 후 GitHub Actions `CI` 가 성공하는지 확인한다.
  - 푸시 전 `git pull -q --no-rebase origin main` — CI 봇이 `AP-Phone.xcodeproj` 를 갱신하는 커밋을 따로 올린다.
  - 연속으로 푸시하면 앞 커밋의 CI 가 자동 취소된다(`cancelled`). 실패가 아니다. 최신 커밋의 결과만 본다.
- 커밋 메시지 끝에 `Co-Authored-By: Claude ... <noreply@anthropic.com>` 와 `Claude-Session: ...` 를 붙인다. 모델 ID 는 저장소 산출물에 쓰지 않는다.
- 사용자 안내와 문서는 한국어. 완료 보고는 **"CI 통과"와 "기기에서 확인됨"을 구분**한다.
- CI(macos-15): Build iOS Simulator Debug/Release, Build Mac Catalyst, Unit tests, `retry` 워크플로(필요할 때만), "Commit generated Xcode project".
- 빌드 도구: XcodeGen(`project.yml`). 타깃 RemoteKit(정적 라이브러리), APPhone(앱), APPhoneTests. Mac Catalyst 가 켜져 있다(RemoteKit·APPhone).

## 5. 플랫폼별 메모

**iPad/iPhone**: 외장하드(USB)·DAC 사용 시 출력 경로는 설정 ▸ 역할의 "현재 출력"에 나온다. 블루투스는 iOS 가 AAC 로 제한하므로 음질을 중시하면 유선(USB-C)이 유리하다.

**Mac (Mac Catalyst)**
- 앱 안에서 MediaRemote 는 차단된다("Operation not permitted"). 그래서 `osascript`/AppleScript(`MacNowPlayingFetcher`, `MacNowPlayingRunner.m`, OSAKit)로 Music 앱의 곡 정보·**재생 위치/길이**를 읽는다. 자동화(Music) 권한이 필요하다.
- Mac 에서는 `systemMusicPlayer` 상태가 믿을 수 없어 읽지 않는다. 파일 재생이 시작되면 Music 을 일시정지한다.
- 설치 후 권한 안내는 아직 README 에 없다(할 일).

## 6. 최근에 한 일 (요약)

- 최근 삭제(플레이리스트 휴지통), 닿지 않는 서버 폴더의 대체 탐색(`browsingAlternative`), 한쪽 서버에만 있는 곡 표시(`partialPaths`), iPad 2단 목록 + 대기열 패널.
- 역할 기능(단독/본체/리모트), 단독↔본체 실시간 전환, 단독의 외부 접속 거부.
- Mac Catalyst 활성화, Mac 곡 정보·진행 막대, 이중 재생음 해결.
- 파일·Apple Music **곡 메뉴 통일**: 지금 재생 / 여기부터 재생 / 다음에 재생 / 대기열에 추가 / 여기부터 다음에 재생 / 여기부터 대기열에 추가 / 플레이리스트에 추가. 폴더·플레이리스트·재생 대기열·최근 재생·시트 모두에 있다.
- 기기 이름 입력(키체인에도 보존), 안테나 메뉴에 연결된 기기·자신의 이름, 연결된 뒤 외장하드 화면에는 연결된 본체의 소스만 표시, 본체 Bonjour 재등록 시 "이름 (2)" 중복 방지.
- 닿지 않는 SMB 서버 반영(빌드 81): 캐시 목록 대신 안내, 플레이리스트 곡 재생 시도 안 함, 소스 목록에 "닿지 않음" 표시. (서버가 하나뿐이어도 20초마다 도달 확인. 로컬 폴더가 있으면 표시하지 않는다.)
- 연결·PIN: 상단 배너가 안테나 버튼을 가리지 않도록 공간 차지, `AVAudioSession` 활성화를 백그라운드 큐로.

- 앨범아트 전반: SMB 목록 섬네일(재생 중에는 읽기 보류), 온라인에서 찾은 표지를 NAS 에 `cover.jpg` 로 기록(앱이 쓴 파일은 JPEG 주석 `AP-Phone:auto-cover` 로 표시해 그것만 교체), "표지 일괄 찾기"(공유 전체 스캔 후 적용), 곡·폴더 단위 다시 찾기/선택/제거/폴더 전체 적용, 그림 폴더(Scans·Artwork)·booklet·디스크 폴더(CD1) 상위 앨범 폴더 탐색, 결과 안내 토스트(`notice` 메시지).
- iPad/Mac 재생 화면: 왼쪽 앨범아트·컨트롤, 오른쪽 가사·대기열 패널.
- 검색 탭의 폴더 이동은 값 방식 링크(`FilesRoute`)로 통일(목적지 방식과 섞으면 화면이 겹쳐 쌓인다).
- **음악 서버(빌드 100 이후)**: Jellyfin(주소+사용자+비밀번호, Keychain)과 DLNA/UPnP(장치 설명 주소 또는 SSDP 찾기)를 `FileSource` 로 추가(`JellyfinSource`, `DLNASource`, `MediaServerStore`, `AddMediaServerView`). 서버 주소·계정은 앱에서만 입력하며 문서·코드에 적지 않는다. 한계: Jellyfin 은 DSD/ISO 불가, 서버에는 `cover.jpg` 를 쓰지 않음, iOS 의 SSDP 는 멀티캐스트 권한이 없으면 실패할 수 있음(주소 직접 입력이 대안).

- **리모트의 직접 읽기와 목록 공유**: 리모트 역할에도 엔진 없는 가벼운 소스 보관함(`APPhone/DirectBrowseAdapter.swift` 의 `RemoteLite`)을 둔다. iCloud 는 서버 정보만 맞춘다(`CloudSync` 의 `playlists` 가 nil 이면 플레이리스트를 건드리지 않음 — 엔진 없는 기기가 빈 플레이리스트를 올려 지우는 사고 방지). `FWPlayerClient.browse` 는 같은 서버가 이 기기에 있으면 저장된 목록을 먼저 보여 준 뒤 서버에서 새로 읽고, 못 읽으면 본체에 묻는다(`RemoteKitHooks.directBrowser`). 곡 표지도 직접 읽고 못 읽은 것만 본체에 요청한다.
- **목록 받아 두기(프로토콜 15)**: 리모트가 연결되면 저장된 폴더가 30개 미만이거나 24시간이 지났을 때 `requestListingBundle` 로 본체의 스캔된 목록을 받아 합친다(`listingBundle` 조각, 이미 읽어 둔 폴더는 덮어쓰지 않음). 프로토콜 파일은 두 곳(`Sources/Protocol/RemoteProtocol.swift` ↔ `RemoteKit/FWProtocol.swift`)을 같이 고쳤고, 원본이라 적힌 FWPlayer 저장소는 **아직 맞추지 않았다**.
- **SMB "다시 스캔" 버튼**(설정 ▸ 등록된 소스): iOS/iPadOS 는 사전 스캔이 자동으로 돌지 않아 수동으로 돌린다(Mac Catalyst 는 서버 추가·편집 때 자동).
- **재생 넘기기(재시작 필요)**: 리모트 설정 ▸ "이 기기로 재생 넘겨받기"(본체 대기열·위치를 `AudioPlayer.storeHandoff` 로 저장하고 단독으로 전환), 단독/본체 설정 ▸ "다른 본체로 재생 넘기기"(`PendingHandout` 로 저장하고 리모트로 전환, 재시작 뒤 연결되면 `setQueue`). 사용 빈도가 낮을 것으로 보아 다듬지 않았다.

- **느린 와이파이 대비(프로토콜 16~20)**: 한 번 받은 곡은 디스크 캐시(`Sources/Storage/TrackCache.swift`, Caches/TrackCache)에 보관하고 다음부터는 거기서 재생한다(스트리밍하는 FLAC·DSD 도 캐시에 있으면 파일에서 읽음 — `openCachedOrStream`). 설정 ▸ "느린 와이파이 대비"에서 보관 용량을 GB 로 직접 입력한다(설정값이 남은 저장 공간보다 크면 남은 공간의 80% 까지만 쓴다). 큰 파일 받기는 4MB 조각·조각별 제한 시간·끊기면 이어받기(`SMBConnection.download(path:to:resume:gate:progress:)`).
- **미리 받아 두기**: 폴더·하위 폴더·플레이리스트 메뉴에서 본체에 받아 **고정**한다(`predownloadFolder`/`predownloadTracks`, 서버 `RemoteControlServer.runPredownload`). 받기 전 확인창에 예상 용량(`estimatePredownload` → `predownloadEstimate`, 크기는 저장된 폴더 목록에서)이 나오고, 남은 공간의 80% 를 넘으면 받을 수 없다. 진행은 `predownloadProgress`(곡 수·받은 바이트·속도·멈춤 이유)로 모든 리모트에 보내고 파일 홈·"받아 둔 곡" 위에 진행 줄과 취소 버튼이 뜬다.
- **미리 받기 조건·이어받기**: 셀룰러/핫스팟이면 멈춤(기본 켬), 충전 중에만(기본 끔), 재생 중에는 멈춤/천천히(기본, 4MB 조각마다 4초 쉼)/그대로(`PredownloadPolicy`, 설정 화면 스위치). 받다 만 곡은 `<해시>.part` 로 남겨 이어받고(서버 파일의 앞 64KB 가 다르면 처음부터), 남은 곡 목록은 Application Support 의 `predownload-queue.json` 에 저장해 앱을 껐다 켜도 `resumePredownload`("이어받기")로 계속한다. 남은 공간이 1GB 미만이면 멈춘다.
- **늘 받아 두기**: 플레이리스트 메뉴에서 켜면(`setKeepPlaylist`, `keepCached`) 본체가 곡이 바뀔 때(5초 뒤)와 앱을 켠 뒤(15초 뒤) 새 곡을 받아 고정한다. 자동으로 고정한 곡은 `.auto` 표시를 달아, 목록에서 빠지면 고정을 풀어 용량 한도 안에서 지워지게 한다(직접 고정한 곡은 유지).
- **받아 둔 곡 화면·오프라인**: 파일 홈 ▸ "받아 둔 곡"에서 목록·곡별 삭제·여러 곡 선택 삭제. 서버가 닿지 않아도 본체에 받아 둔 곡은 플레이리스트에서 재생되도록 표시한다(`FilesPlaylistScreen.cachedKeys`).

- **받아 두기 상태 화면(프로토콜 21)**: 파일 홈 ▸ "받아 두기 상태". 연결·프로토콜·빌드 번호(앱/본체), 본체 앱이 낮아서 쓸 수 없는 기능 목록(`FWPlayerClient.missingFeatures`, 파일 홈 상단 안내에도 같은 목록), 받아 둔 곡 용량·한도·남은 공간·받다 만 파일, 서버 정보 없는 곡 수, 남은 미리 받기(이어받기/버리기), 실패한 곡과 이유(`predownloadFailureReason`)와 "실패한 곡 다시 받기"(`retryFailedPredownload`)를 보여 준다. 본체 정보는 `cachedTracks` 메시지의 선택 필드(`freeBytes`·`partialBytes`·`pendingCount`·`failures`·`hostBuild`)로 온다.

- **받아 둔 곡 화면 개선(빌드 144 이후)**: 앨범(폴더)별 묶기·검색·정렬(`apphone.cachedGrouped`/`apphone.cachedSort`), 앨범 줄의 재생/셔플/다음에/대기열/지우기 메뉴, 폴더 줄의 "⬇︎ 받아 둔 곡 N곡", 서버가 안 닿을 때 상단 안내와 "받아 둔 곡만 보기"(`apphone.filesCachedOnly`), 받아 두지 않은 곡은 흐리게 + 탭하면 안내, "서버 정보 없는 곡 모두 지우기", 목록의 단일 곡 "이 곡 미리 받아 두기".
- **받기 엔진 보강**: 실패 시 자동 재시도(5·10·15분, 최대 5번, 로그인/권한/공유 이름/공간 문제는 제외 — `scheduleAutoRetry`), 재생 중·보고 있는 곡 우선 받기, `TrackCache` 메모리 색인(120초 유효, 변경 시 무효화).
- **프로토콜 22**: ① `cachedTracks.folderTotals`(키 = `sourceID\n폴더`, 값 = 저장된 폴더 목록 기준 전체 곡 수, 10분 메모) → 앨범 줄 "N곡 중 M곡"·폴더 줄 "N곡 중 M곡 받아 둠/모두 받아 둠"·앨범 메뉴 "나머지 받기"(폴더 미리 받기 재사용, 이미 받은 곡은 건너뜀). 폴더 목록을 저장해 두지 않은 서버는 총곡수가 없어 기존 표시로 돌아간다. ② `requestDiagnostics` → `diagnostics(String)`: 상태 화면의 "진단 로그 공유"가 본체 `DiagnosticsLog` + 이 기기 `AppLog` 를 합쳐 공유한다. 서버 주소(`smb://…`)·IP·비밀번호/토큰 모양·메일은 가린다(`RemoteControlServer.redactedDiagnostics`). 가림은 정규식 기반이라 완벽하지 않으므로 화면에 보내기 전 확인 안내가 있다.

- **거울 서버 간 캐시 공유**: 집·학교 서버는 내용이 같고(서버에는 추가만 있고 지우거나 바꾸지 않음) 동시에 연결되지 않으며 최상위 폴더 이름만 다르다는 전제. `TrackCache.lookup/isPinned` 가 정확한 키로 못 찾으면 다른 서버에 받아 둔 곡 중 **최상위 폴더를 뺀 경로·파일 이름이 같고(경로가 '폴더+파일' 이상) 크기를 알면 크기도 같은** 곡을 같은 곡으로 쓴다(`mirrorKey`). 한쪽에서 받은 곡이 다른 쪽 서버로 접속했을 때도 재생되고 다시 받지 않는다. 한계: 받아 둔 곡 목록·폴더 줄 수는 받은 서버 이름 기준이라 반대쪽 폴더에서는 "받아 둔 곡 N곡" 이 0으로 보인다.

- **폴더 늘 받아 두기·새 곡 감지(프로토콜 23)**: 폴더 메뉴 ▸ "늘 받아 두기 켜기" → 본체가 지정 폴더(`apphone.keepFolders`, UserDefaults)를 서버에서 다시 읽어(`SMBFileSource.rescanSubtree`, 앱 시작 15초 뒤와 이후 30분마다, 상태 화면 "지금 새 곡 확인" 때는 즉시) 새로 생긴 곡만 `syncKept()` 가 자동 고정으로 받는다. 서버에는 추가만 있다는 전제라 삭제·변경 감지는 하지 않는다. 폴더 목록을 아직 못 읽은 지정 폴더가 있으면 자동 고정을 풀지 않는다(곡을 잘못 놓는 것 방지). 지정 폴더의 확인 시각·새 곡 수·실패 이유는 `cachedTracks.keptFolders` 로 오고 상태 화면에 나온다. 앱이 꺼져 있는 동안은 확인하지 않는다(백그라운드 실행 없음). 새 곡을 찾으면 파일 홈 위쪽 `NewSongsBanner`(이틀 안), "받아 두기 상태" 줄, 해당 폴더 줄("✨ 새 곡 N곡"/"늘 받아 두는 중")에 표시한다(`lastNewAt`·`lastNewFound`).
- **거울 표시**: 클라이언트도 `CachedMirror` 로 최상위 폴더를 뺀 경로가 같으면 다른 서버에 받은 곡도 '받아 둔 곡'(폴더 줄 수·서버 끊김 때 흐림 해제)으로 센다.

- **느린 와이파이 자동 대응(`NetworkQuality`)**: SMB 읽기·받기 속도를 재서(`readRange`, 받기 조각) 평균이 약 2MB/s 아래면 FLAC/WAV/AIFF/DSD 를 스트리밍하지 않고 **먼저 받은 뒤 재생**(화면에 "와이파이가 느려 먼저 받는 중…")하고, 스트리밍 곡도 **다음 곡 미리 받기** 대상에 넣는다(원래는 스트리밍 곡은 미리 받기에서 빠져 있어 약한 와이파이에서 곡이 바뀔 때마다 끊기거나 기다렸다). 설정 ▸ "느린 와이파이일 때": 자동(기본)/항상 받은 뒤 재생/항상 바로 스트리밍(`apphone.slowWifiMode`). 측정은 10분 안의 값만 쓰고, 받는 중에도 계속 재서 빨라지면 스트리밍으로 돌아간다. 한계: 임계값·배율은 추정치라 기기에서 조정이 필요할 수 있다.
- **느린 와이파이 보강(2차)**: ① 판단 기준을 고정 2MB/s 에서 **곡이 필요로 하는 속도의 3배**(`NetworkQuality.headroom`, `streamNeed`: 샘플레이트·비트 수·DSD 배율로 어림)로 바꿨다 — CD 음질 FLAC 은 느려도 스트리밍, DSD128 은 4MB/s 아래면 먼저 받는다. ② 읽기 속도가 8MB/s 아래(`isMarginal`)면 **앞읽기 버퍼를 늘린다**(PCM 10→최대 40초·40MB, DSD 1→최대 6초·24MB, `DSDLivePlayback.adaptiveBufferSeconds`). ③ 스트리밍 중 **소리가 끊기면**(`renderer.onUnderrun`→`onDry`) 곡 전체를 백그라운드로 받아 두었다가 받는 즉시 같은 곡의 읽기를 로컬 파일로 바꾼다(`HybridByteSource`; 디코더는 오프셋으로만 읽으므로 재생은 이어진다). 한 곡에 한 번만 시도하고, 받는 동안은 스트리밍 읽기와 대역폭을 나눠 쓴다.

- **선택해서 미리 받기(프로토콜 24)**: 폴더 화면 ⋯ ▸ "선택해서 미리 받기" → 줄마다 체크 원이 생기고 탭으로 고른다(폴더·곡 섞어서 가능, "전체/해제", "받기 N", "취소"). "받기"는 예상 용량 확인창(`PredownloadRequest.selection`) 뒤 `predownloadSelection(sourceID, folders, tracks)` 로 본체가 폴더는 하위 포함 펼쳐 한 줄로 받는다(진행 줄·취소·자동 재시도는 기존과 같음). 본체가 24 미만이면 곡만 고르면 기존 `predownloadTracks`, 폴더 하나만 고르면 `predownloadFolder` 로 대신하고, 섞은 선택은 갱신 안내를 띄운다. 폴더가 들어간 예상 용량은 저장된 폴더 목록이 있어야 계산된다(`estimatePredownload` 의 `folders`).

- **본체 연결 점검(USB DAC·외장 디스크)**: 상태 화면 위쪽 "본체 연결 점검" 구역. 본체의 출력 장치 종류(USB/블루투스/내장/AirPlay/HDMI, `AVAudioSession` 경로)와 샘플레이트, 외장 드라이브(로컬 폴더 소스)의 연결 여부·용량·외장 여부(`LocalFileSource.volumeInfo`)를 `cachedTracks.hostCheck`(선택 필드, 프로토콜 번호 변동 없음)로 받아 보여 준다. USB DAC 와 디스크가 모두 있으면 확인 표시, 블루투스면 압축 음질 안내. iPhone 본체(단자 하나)에서 DAC 와 디스크를 함께 쓰려면 전원 있는 USB 허브가 필요할 수 있다는 안내를 붙였다. 용도: CAS-1 같은 USB DAC·앰프에 본체를 USB 로 연결하고 디스크를 본체에 꽂아 재생하는 구성의 현장 점검.

- **받는 도중 새 미리 받기 요청**: 예전에는 받는 중에 폴더·곡·선택을 다시 요청하면 "이미 미리 받는 중입니다" 로 거절되어 처음 받던 것만 끝났다. 이제 `startOrAppendPredownload` 가 받는 목록 뒤에 이어 붙인다(`predownloadExtras` → 실행 루프가 매 곡 앞에서 `absorbExtras` 로 흡수, 진행 줄 합계 갱신, 남은 목록 저장, 직접 요청한 곡은 자동 고정이 아닌 일반 고정). 남은 공간 80% 점검은 이어 붙일 때도 한다. 이어받기·실패 다시 받기·늘 받아 두기(자동)는 받는 중이면 이전처럼 거절/대기.

- **받아 둔 곡 화면 메뉴 분리**: 지우기 항목(서버 정보 없는 곡/보관 중인 곡/미리 받아 둔 곡까지 모두 지우기)을 ⋯ 메뉴에서 빼서 휴지통 아이콘 메뉴로 따로 뒀다. 한 메뉴에 항목이 많아 맨 아래 "미리 받아 둔 곡까지 모두 지우기"가 화면 밖으로 밀려 가려지던 문제.

- **역할 칩**: `RoleChip`(RemoteKit/AppRole.swift)이 단독(파랑)/본체(주황)/리모트(보라)를 보인다. 파일 첫 화면 맨 위, 홈·새로운 음악 제목 옆, 보관함 위 왼쪽.
- **PIN 다시 묻기 안내/예방**: PIN 이 필요할 때 연결 카드에 본체 이름과 이유(저장 없음/거절)를 보인다. 와이파이가 흔들려 쓰던 본체가 잠깐 안 보일 때, PIN 이 저장되지 않은 다른 본체로 자동 전환하지 않는다(`playersFound`).
- **옆 재생 대기열 패널 닫기**: 시트가 아니라 `dismiss` 가 듣지 않아 `onClose` 로 `showQueuePanel` 을 끈다.
- **설정의 '미리 받아 둔 곡까지 모두 지우기'**: 확인창을 거친다.
- **와이파이 대비 보강**: 리모트 끊김 안내 문구, PIN 입력창에 본체 이름, 본체 선택 목록에 "(마지막에 연결)", 미리 받기 줄에 이 곡 남은 시간, 본체 설정의 "정해진 시간대에만 미리 받기"(`PredownloadPolicy.windowReason`, 자정을 넘기는 시간대 지원, 일시정지 사유로 표시).
- **대기열 곡 준비 비율(프로토콜 25)**: 본체가 2초마다 앞으로 올 곡(최대 15곡)의 상태를 계산해 바뀔 때만 `queueReady` 로 보낸다(받아 둠/내 기기 파일=100, 받다 만 `.part` 크기÷`knownSize`=1~99, 없음=-1; SMB 가 아닌 서버는 생략). 리모트는 `FWPlayerClient.queueReady`(곡 id→%)를 `FilesQueueView.readyText` 로 부제에 붙인다. `TrackCache.hasCopy/partialSize` 는 사용 시각을 건드리지 않는다.
- **FLAC 스트리밍 중 다음 두 곡 미리 받기**: `prefetchUpcoming` 이 스트리밍 가능한 FLAC 도 바로 다음 2곡(`position < 2`)은 받아 둔다(속도가 `isMarginal` 이면 제외, DSD 제외). 한 번에 한 곡만 받는 규칙은 그대로.
- **대기열 화면 순서**: 앞으로 재생할 곡(지금 곡 포함) → 재생 예약 → 재생한 곡 순으로 바꿨다. 예전에는 재생한 곡이 위에 있고 열 때 스크롤로 맞춰서, 곡이 많거나 늦게 로드되면 목록이 아래에 걸렸다.
- **Muse 중계기(`tools/muse-bridge/`)**: 파이썬(표준 라이브러리) 중계기. 본체에 PIN 으로 붙어 허용한 명령만 HTTP 로 열고(삭제 계열 차단), 곡 목록 텍스트를 NAS 파일과 맞춰 찾은 곡만 플레이리스트로 만든다. 가짜 본체로 단위 테스트만 했고 **실제 본체 미확인**. 앱 코드는 바꾸지 않았다.
- **Apple Music 곡 정보가 안 바뀌는 증상(아이패드, 재시작하면 정상)**: 원인 미확정. 후보는 ① 시스템 플레이어의 현재 곡 값이 갱신되지 않거나 이전 곡을 돌려줌(`MusicController.bestMessage` 가 시스템 플레이어 값을 1순위로 씀) ② 파일 엔진 `isLoading/isPlaying` 이 걸려 `onNowPlayingChanged` 가 곡 정보를 버림(`AppleMusicHost`). 다음에 재현되면 진단 로그의 "곡 정보 무시"/"곡 정보 소스 불일치" 줄로 가른다.

### 파일 우선 재생 (Apple Music 플레이리스트 ↔ NAS 파일)
- 플레이리스트/앨범 화면 우상단 `대기열에 넣기` 메뉴 → "파일 우선으로 재생…". 본체에 저장된 폴더 목록(`fw.listings`)의 파일 이름·경로로 곡을 찾는다(`RemoteKit/FileFirstMatcher.swift`, 규칙은 `tools/muse-bridge/matcher.py` 와 같음: 제목 토큰 전부 + 경로에 아티스트, 괄호 무시, 집·학교 거울 서버의 같은 상대 경로는 한 곡, 같은 서버 FLAC/DSD 는 후보 여럿).
- 결과 시트(`FileFirstView.swift`): 곡마다 파일 사용 스위치, 후보 여럿은 직접 고르기, 없으면 Apple Music. "재생" 은 `chainPlayNow` 로 파일/Apple Music 이 섞인 목록을 보낸다. 엔진이 바뀌는 곳에서는 잠깐 끊긴다(갭리스 아님).
- **찾기는 본체에서 한다(프로토콜 26 `matchFiles`/`fileMatches`)**: 본체가 저장해 둔 폴더 목록(SMB 스캔 결과, `Sources/Net/FileFirstMatcher.swift`)으로 맞춘다. 리모트/단독 모두 같은 경로. 처음 버전은 기기 쪽 `fw.listings` 를 썼는데 거의 비어 있어 못 찾았다 — 고침. 서버에 닿지 않는(`unreachableSMB`) 곡은 받아 둔 복사본이 있을 때만 후보가 된다.
- **음질 우선 자동 모드**(설정 > 재생·음질 > '음질 우선', 키 `apphone.qualityFirst`): 플레이리스트/앨범의 재생·셔플·곡 탭에서 자동으로 위 찾기를 하고, 찾은 곡은 파일로·나머지는 Apple Music 으로 섞어 재생한다(`AppModel.playQualityFirst`). 후보 여럿은 Apple Music 그대로. 본체 응답 없음(6초)·폴더 목록 없음·파일 0곡이면 원래 방식으로 재생. 아직 이 화면 밖(홈의 카탈로그 플레이리스트 등)에는 적용 안 됨.
- **끊김 대비**: 음질 우선/파일 우선 재생은 파일 곡마다 대신할 Apple Music 곡(`RemoteChainItem.fallback`)을 함께 보낸다. 본체는 파일을 열지 못하면(`AudioPlayer.onTrackUnplayable` → `RemoteControlServer.handleUnplayableFile`) 그 곡을 Apple Music 으로 재생하고 남은 파일 곡은 예약 목록으로 옮긴다.
- **적용 범위**: `playEntriesNow`/`playEntries` 가 음질 우선을 거치므로 카탈로그 플레이리스트·검색·곡 탭에도 적용(앨범 전체를 id 로 재생하는 경로 `playLibrary(collectionID:)` 는 아직 아님).
- **곡별 선택 기억·우선순위**(`FileFirstChoices`): 시트에서 바꾼 곡은 기억(제목+아티스트 열쇠), 후보 여럿은 설정(PCM 우선/DSD 우선/고르지 않음)으로 정한다.
- **폴더 목록 자동 갱신**(`SourceRegistry.autoScanIfNeeded`, 설정 '폴더 목록', 키 `apphone.autoScan` 기본 켬): 앞에 있고 충전 중·Wi-Fi·재생 중 아님일 때 목록이 없으면 전체, 하루 지나면 `rescanSubtree("")` 로 갱신. 상태(폴더 수·마지막 갱신)는 설정에 표시.
- 폴더 목록 저장은 설정의 '다시 스캔'(iOS 는 자동 스캔 안 함, Catalyst 는 SMB 자동). 기기 미확인.

### 음량 자동 조절 (ReplayGain)
- 설정 > 재생·음질 > '음량 자동 조절'(끔 기본 / 앨범 기준 / 곡 기준, `LoudnessNormalizer`). FLAC 의 `REPLAYGAIN_*_GAIN`(또는 R128, -18 기준으로 환산) 태그를 재생 시작 때 읽어(`AudioPlayer.loadLoudness`) 소프트웨어 볼륨에 곱한다.
- AVAudioPlayer 볼륨은 1.0 을 못 넘으므로 '여유'(기본 6 dB)만큼 기준을 낮춰 큰 곡은 더 줄이고 작은 곡도 올린다(`min(1, 10^((보정-여유)/20))`). 전체가 작아지므로 앰프 음량을 한 번 올려 둔다.
- **태그가 없는 파일 직접 측정**(`LoudnessAnalyzer`/`LoudnessMeter`, BS.1770 K-가중 + 이중 문턱, `LoudnessStore` 에 `Loudness-v1.json` 저장, 서버 맨 위 폴더를 뺀 경로가 열쇠라 집·학교 공통): 받아 둔(TrackCache) 또는 로컬 폴더 곡을 재생할 때 백그라운드로 재서 바로 적용하고 다음부터는 시작부터 적용. 직접 잰 값은 곡 기준(앨범 기준 아님). 스트리밍으로만 듣는(받지 않은) 곡은 재지 않는다. 설정 '태그가 없으면 직접 재기'(기본 켬).
- 비트 퍼펙트·DSD(DoP)는 신호를 바꾸지 않고, 곡 정보의 출력 안내에 '기준보다 N dB 작음/큼 — 앰프를 올리세요/내리세요' 만 표시. 태그가 없으면 '태그가 없음' 표시. 태그가 없는 파일을 직접 분석(LUFS)하는 기능은 아직 없다. 기기 미확인.

### 설정 화면 구조(빌드 이후)
첫 화면 = 역할·재생 넘기기·앱 정보 + 네 줄(재생·음질 / 음악 소스 / 받아 두기·느린 와이파이 / iCloud, 색 아이콘 + 현재 상태 한 줄). 각 줄은 하위 화면으로 이동. 긴 설명은 `HelpText`(한 줄 + '자세히' 펼침). 알림·확인창·시트는 `NavigationStack` 에 붙여 하위 화면에서도 뜬다. 기기 미확인.

### 홈·재생 화면 다듬기(기기 미확인)
재생 화면: 앨범아트 모서리 16 + 가는 테두리, 이전/재생/다음 버튼에 햅틱·누름 효과·최소 56pt 눌림 영역·재생↔일시정지 아이콘 전환 효과·접근성 이름, 하단 버튼(가사/앨범/타이머/출력/대기열) 모두 아이콘+글자로 통일(글자 9→10pt). 홈: 연결 안내를 알약 모양 상태 줄로, '갱신 N분 전' 상대 시간, 카드 모서리 14 + 그림자 + 누름 효과, 가로 줄이 카드 단위로 멈춤(`scrollTargetBehavior(.viewAligned)`).

### 최근 수정(빌드 184~193)
- **단독/본체의 자기 연결**: 엔진 리스너를 다시 올릴 때 옛 포트를 지우고, 화면은 새 포트를 기다렸다가 붙는다. 15초 넘게 못 붙으면 20초 감시가 리스너를 새로 올린다(막 붙는 중이면 건드리지 않음). 단독은 광고가 없어 0.2초 만에, 본체는 Bonjour 이름 중복을 피하려고 2초 뒤에 다시 올린다.
- **리모트의 본체 선택**: 쓰던 본체가 안 보이고 다른 본체 하나만 보이면 "X 발견 — 눌러서 연결" 띠만 뜬다(자동 전환 없음, 창도 저절로 열지 않음). 둘 이상이어도 선택 창은 띠를 누를 때만 열린다(빌드 196. 그 전에는 `Group` 에 붙인 `onAppear` 가 띠가 바뀔 때마다 불려 창이 되풀이해 열렸다). 쓰던 이름에 " (2)" 만 붙어 보이면 같은 본체로 보고 자동 연결한다.
- **연결 띠가 목록을 가리지 않게**: `HostBanner` 가 `hostBannerVisible` 환경값을 내려 주고, `bottomClearance()` 를 쓰는 모든 목록이 띠가 있을 때만 위쪽을 46pt 비운다.
- **리모트 앨범아트**: 본체가 새 아트를 곡 정보 바로 뒤에 먼저 보낸다. 2초 안에 온 같은 아트 요청은 무시해 두 번 보내지 않는다. 리모트는 2.5초 뒤에도 없으면 한 번 더 요청한다. 곡을 넘기고 1.5초 동안 곡 정보가 없으면 다시 요청한다.

- **앨범아트 미리 준비(빌드 194)**: Apple Music 은 곡이 바뀌고 1.5초 뒤 다음 두 곡·직전 곡의 아트를 받아 리모트로 먼저 보낸다(`ArtworkPrefetchLogic`, `scheduleArtworkPrefetch`). 앱이 만든 대기열에서만 다음 곡을 안다(Music 앱에서 직접 시작한 재생은 미리 준비하지 못함). 같은 앨범 곡은 `artworkByAlbum` 을 바로 쓴다. 파일 곡은 본체 메모리에 있는 앞뒤 곡 표지를 함께 보내고, 리모트는 도착 전까지 같은 폴더 곡의 표지나 목록의 작은 표지를 먼저 보여 준다.

- **리모트에 곡 정보가 안 가던 결함(빌드 195)**: 본체는 자기 화면(127.0.0.1)이 늘 LAN 으로 붙어 있어 `lan.send` 가 항상 성공했고, Multipeer 로만 붙은 리모트에는 아무것도 보내지 않았다(명령은 받으므로 본체 곡만 넘어감). `MultipeerRouting` 으로 LAN 에서 살아 있는(6초 안에 수신) 리모트를 뺀 Multipeer 상대에게도 보낸다. 리모트는 12초(큰 데이터 수신 중 60초) 동안 수신이 없으면 LAN 을 다시 맺고, 새로 이어질 때마다 곡 정보를 다시 요청한다.

- **리모트에 제목만 오고 앨범아트가 안 오던 문제(빌드 197)**: 곡 정보에 96px 미리보기(`artworkPreview`)를 함께 실어 제목과 동시에 그림이 뜨게 했다. 큰 그림은 480px 로 줄여 보내고(`ArtworkWire`), 올 때까지 2.5초마다 최대 8번 요청한다. 안 오면 연결 진단에 "앨범아트 … 오지 않음"이 남는다.
- 새 Swift 파일을 추가하면 `project.pbxproj` 등록까지 같은 커밋에 넣는다(CI 자동 등록 전에 받으면 "Cannot find … in scope" 가 난다).

- **LAN 연결이 20~30초마다 끊기고 다시 붙는 데 오래 걸리던 문제(빌드 198, 사용자 진단 기록 근거)**: 본체의 LAN 광고 이름을 기기마다 고정(`apphone.lan.serviceID`; 전에는 매번 새 이름이라 사라진 광고가 남았다). 리모트는 실패한 광고를 뒤로 돌리고(`LANCandidateOrder`) 3.5초 안에 접속되지 않으면 다음으로 넘어간다. Multipeer 는 본체는 알리기만, 리모트는 찾기만 하고, LAN 이 5초 이어지면 리모트가 쉬게 한다(끊긴 채 3초면 다시 켬). 같은 그림은 8초 안에 다시 보내지 않는다. 연결이 닫힌 까닭과 그림 도착 시간이 진단 기록에 남는다. 끊김의 근본 원인(무선 간섭)은 추정이며 기기 확인 전.

## 7. 검증 상태

**기기에서 확인됨(사용자 확인)**: 단독 실행 중 중단 없음(빌드 52), 본체/리모트 PIN 연결(55), 연결 안정성(54), 아이패드에서 소리 나기·iCloud 동기화, Mac(빌드 62) 곡 정보 표시·이중 재생음 없음.

**기기에서 추가로 확인됨**: iPad/Mac 새 재생 화면 배치, 검색 → 폴더 → 하위 폴더 열기(빌드 99). Jellyfin 로그인·연결, Mac 목록 충돌 수정, 리모트 PIN 재입력·AllPlayer 연결, 리모트에서 NAS 폴더가 즉시 열림(직접 읽기·목록 받아 두기 중 어느 쪽이 효과를 냈는지는 구분하지 못함).

**기기에서 추가로 확인됨(최근)**: 설정 > 폴더 목록의 저장 상태 표시, 음질 우선 켜고 플레이리스트 재생(파일 우선 선택·토스트), 음량 자동 조절 동작, 리모트가 다른 본체를 골라 연결(빌드 189), 리모트에서 곡 넘김 반영(빌드 191 이후). 아직 미확인: 음질 우선 중 NAS 끊김 대체, 곡별 선택 기억, FLAC/DSD 우선순위, 자동 스캔, 태그 없는 곡의 직접 측정, Muse 브리지(집에서 시험 예정).

**CI 만 통과(기기 미확인)**: 아래 전부.
- 최근(빌드 144 이후) 받아 둔 곡 화면 개선·자동 재시도·진단 로그 공유·N곡 중 M곡·나머지 받기 전부(기기 미확인).
- 느린 와이파이 대비 전부(캐시, 미리 받기, 진행 줄, 이어받기, 예상 용량, 늘 받아 두기, 서버 끊김 때 받아 둔 곡 재생). 단 미리 받기 진행 줄(곡 단위)은 사용자가 "잘 작동한다"고 확인했다.
- 재생 넘기기 두 방향(리모트 ↔ 이 기기), 리모트의 NAS 목록·표지 직접 읽기와 본체 목록 받아 두기 중 폴더 열림 외의 부분(표지, 서버 없는 경우의 본체 경유 대체)
- 앨범아트 기능 전체(섬네일, 표지 일괄 찾기, `cover.jpg` 기록·삭제, 다시 찾기/선택/제거, 폴더 단위 작업, 그림·booklet·디스크 폴더 탐색, 토스트)
- Jellyfin·DLNA 서버 읽기 전체(등록, 폴더 탐색, 재생, 표지)
- USB DAC 표시/분리 안내, 다른 서버의 같은 곡 대체 탐색, "일부 서버에만 있는 곡" 표시
- iPad 2단 목록·대기열 패널, 최근 삭제
- 곡 메뉴 통일 전체(특히 Apple Music 쪽 "여기부터 다음에/대기열에")
- 단독↔본체 실시간 전환, 단독의 외부 접속 거부
- Mac 진행 막대(빌드 65), 로그 반복 감소(64)
- 기기 이름·키체인 복원, 안테나 메뉴의 이름 표시
- 닿지 않는 SMB 서버 표시(빌드 81)
- CI 는 `gh api repos/mrnoh99/ap-phone/commits/<sha>/check-runs` 로 **가장 최근 커밋** 것을 확인한다(앞선 푸시의 실패를 놓친 적이 있다).

체크리스트는 `docs/검증-체크리스트.md`. 앨범아트·음악 서버 항목을 추가했다. 기기 이름, 안테나 메뉴, 닿지 않는 서버 항목은 아직 없다.

## 8. 알려진 문제·주의

- 이전에 "Incorrect PIN"이 반복된 것은 **사용자가 잘못된 PIN 을 입력한 것**이 원인이었다. 그 과정에서 넣은 방어 로직(마지막 성공 PIN 자동 시도 1회, 잠금 응답 때 저장 PIN 유지, 지난번 주소 PIN 거절 시 Bonjour 재탐색)은 무해하지만 필수는 아니다.
- 도달 확인은 5초 제한이라 느린 서버가 최대 20초 "닿지 않음"으로 보일 수 있다.
- 본체의 연결된 리모트 이름은 Apple Music 연결 기준이라 파일 연결만 있는 리모트는 이름이 안 나올 수 있다. Multipeer 폴백 연결은 이름 목록에 포함되지 않는다.
- 이름을 바꾸면 앱을 완전히 종료했다가 다시 열어야 상대 기기에 반영된다. 본체 이름을 바꾸면 리모트의 저장 PIN(이름별 키)이 어긋나 PIN 을 한 번 다시 묻는다(마지막 성공 PIN 으로 1회 자동 시도).
- 연결된 동안에는 본체 후보 목록이 숨겨진다. 다른 본체로 옮기려면 "다시 연결"을 쓰거나 끊긴 상태에서 고른다.
- iOS 는 앱에 기기 이름을 일반 이름으로만 알려 준다 → 여러 대를 쓰면 이름을 직접 정해야 한다.

## 9. 다음 후보 작업

0. 스캔과 재생 넘기기는 자주 쓰지 않는다고 하셨으므로 더 다듬지 않는다(스캔 자동화·변경분만 갱신·리모트에서 본체 스캔은 하지 않기로 함). 이어 할 일은 기기 검증과, 아래 8번(프로토콜 원본 저장소 동기화).

1. 기기 검증(위 목록) 후 `docs/검증-체크리스트.md` 갱신.
2. 곡 메뉴 코드 통합: Apple Music 쪽(`TrackActions`/`TrackMenu`)과 파일 쪽(`FileSongRow.fullMenu`)이 둘이라 한쪽만 빠지는 일이 반복됐다.
3. 화면마다 다른 상단 막대(폴더 `‹ 제목 ⋯` / 플레이리스트 `‹ ⋯ ＋ 목록` / 대기열 `⋯ 제목 선택·닫기`) 통일 여부 결정.
4. Mac: 자동화(Music) 권한 거부 시 앱 화면에 안내 배너, 설치·권한 안내를 README 에 추가, Music 폴링 간격 조절.
5. 연결·PIN·역할 전환의 상태 전이 단위 테스트 보강.
6. PIN 거절 시 안내 문구를 구체화("본체 설정 ▸ 역할에 표시된 PIN 과 같은지 확인").
7. 프로토콜 15(`requestListingBundle`·`listingBundle`)를 FWPlayer(원본)·FWPlayerRemote 저장소의 프로토콜 파일에도 반영.
