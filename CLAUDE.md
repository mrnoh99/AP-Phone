# AP-Phone 작업 규칙

- AP-Phone = AllPlayerRemote 와 같은 화면(`RemoteKit/`) + 이 아이폰 안에서 재생하는 AllPlayer 엔진(`Sources/`).
- `Sources/` 는 AllPlayer, `RemoteKit/` 은 AllPlayerRemote 에서 가져온 코드다. 2026-12-25 부터 **이 저장소가 원본**이다. 옛 저장소(AllPlayer, AllPlayerRemote)는 더 고치지 않고, 서로 맞추지도 않는다.
- 앱에 영향을 주는 변경은 커밋 전에 `scripts/bump-build.sh` 로 빌드 번호를 올린다 (문서만 바꾸면 제외).
- 푸시 후 GitHub Actions `CI` 가 성공하는지 확인한다. 사용자 안내와 문서는 한국어.
