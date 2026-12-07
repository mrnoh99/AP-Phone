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
