# AP-Phone

AllPlayerRemote 와 같은 모양의 아이폰 앱이지만, 음악을 **아이폰 안에서 직접 재생**하는 플레이어입니다.
파일(SMB/로컬) 재생과 Apple Music, 통합 대기열을 한 앱에서 씁니다.

- `Sources/` — AllPlayer 재생 엔진·뷰
- `RemoteKit/` — AllPlayerRemote 화면·통신 (공개 진입점 `RemoteKitRoot`)
- `APPhone/` — 앱 진입점 (엔진 연결)
- 프로젝트는 XcodeGen(`project.yml`)으로 생성합니다: `xcodegen generate`
