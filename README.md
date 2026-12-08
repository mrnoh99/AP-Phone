# AP-Phone

AllPlayerRemote 와 같은 모양의 아이폰 앱이지만, 음악을 **아이폰 안에서 직접 재생**하는 플레이어입니다.
파일(SMB/로컬) 재생과 Apple Music, 통합 대기열을 한 앱에서 씁니다.

- `Sources/` — AllPlayer 재생 엔진·뷰
- `RemoteKit/` — AllPlayerRemote 화면·통신 (공개 진입점 `RemoteKitRoot`)
- `APPhone/` — 앱 진입점 (엔진 연결)
- 프로젝트는 XcodeGen(`project.yml`)으로 생성합니다: `xcodegen generate`

## 바로 빌드
`git clone` 후 `AP-Phone.xcodeproj` 를 Xcode 로 열면 됩니다 (CI 가 생성본을 `main` 에 커밋해 둡니다).
서명: 팀(Jaisung Noh 개인 팀)이 `project.yml` 에 설정돼 있어 자동 서명으로 바로 빌드됩니다. 다른 팀을 쓰려면 `Config/Local.xcconfig` 에 `DEVELOPMENT_TEAM` 을 넣으세요.
Swift 패키지(SMBClient, SACD30nKit)는 Xcode 가 자동으로 받습니다.

## 주요 기능
- **재생**: 파일(외장하드·SMB, FLAC/WAV/AIFF/DSD 등)과 Apple Music, 두 엔진의 통합 대기열. 끊김 없는 이어 붙이기는 FLAC·WAV·AIFF(한 곡 반복 포함)에서만 적용됩니다.
- **음악 소스**: 설정 화면에서 외장하드 폴더와 SMB 서버를 추가·이름 변경·삭제합니다. 연결 안 된 드라이브는 목록에 남고, 다시 연결되면 자동으로 돌아옵니다.
- **집/사무실 서버 자동 대체**: 곡이 있던 SMB 서버나 외장하드에 닿지 않으면, 연결된 다른 서버·폴더의 **같은 상대 경로** 파일로 재생합니다. 지금 곡이 어디서 재생되는지는 스피커 메뉴의 "재생 위치"에 나옵니다. 두 곳의 폴더 구조가 같다고 가정하므로, 한쪽에만 있는 곡은 대체되지 않습니다.
- **파일 플레이리스트**: 외장하드 탭에서 만들기·이름 바꾸기·삭제, 안에서 순서 변경·곡 제거·선택하여 지우기. 곡 행의 ⋯ 메뉴·길게 누르기에 "파일 위치 보기"가 있습니다.
- **iCloud 동기화**: SMB 서버 정보와 파일 플레이리스트를 같은 Apple 계정의 다른 기기와 맞춥니다(최근 바꾼 쪽이 이기고, 삭제도 전파). SMB 비밀번호는 iCloud 키체인으로 옮겨지므로 두 기기 모두 설정 ▸ Apple 계정 ▸ iCloud ▸ **암호 및 키체인**이 켜져 있어야 합니다. 외장하드 폴더는 기기마다 따로입니다. 사용하려면 Xcode 의 Signing & Capabilities 에 iCloud(키-값 저장소)가 잡혀 있어야 하고, 유료 Apple Developer 계정이 필요합니다.
- **iPhone / iPad**: iPad 에서는 재생 화면이 전체 화면으로 펼쳐지고 가로에서 앨범아트+컨트롤 2단이 됩니다.
- Apple Music 플레이리스트는 iOS 가 곡 제거·이름 변경·삭제를 허용하지 않아, 앱 안의 "내 순서"만 바꿀 수 있습니다.

## 테스트와 CI
- `Tests/` — 순수 로직 단위 테스트(프레임 부호화, 대기열·순서 규칙, 드라이브·서버 대체, iCloud 합치기 규칙, 파일 위치 경로 계산). CI 의 `Unit tests` 잡이 시뮬레이터에서 실행합니다.
- GitHub 의 macOS 러너가 부족해 CI 잡이 "cancelled" 로 끝나는 경우, `CI retry` 워크플로가 최대 2번 자동으로 다시 돌립니다(진짜 실패나 더 새로운 실행이 있으면 건너뜀).
- CI 통과는 **빌드와 단위 테스트만** 뜻합니다. 실제 기기에서의 동작은 `docs/검증-체크리스트.md` 로 확인합니다.
- `scripts/sync-check.sh` — 원본 저장소(AllPlayer, AllPlayerRemote)와 동기화가 어긋났는지 점검합니다.
