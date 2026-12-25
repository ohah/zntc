---
'@zntc/core': patch
---

개발 서버에서 문법 오류를 저장했다가 고쳐도 앱의 상태가 남습니다.

예전에는 빌드가 한 번 실패하면 다음 성공이 전체 새로고침이 되어 입력하던 내용이나 화면 위치를 잃었습니다. 이제 고친 모듈만 갱신합니다. `watch()`의 `onRebuild`와 `--watch-json`도 이때 `graphChanged` 대신 `updates`를 알립니다. 실패한 동안 `package.json`, `tsconfig.json`, polyfill 같은 다른 입력이 바뀌었거나 모듈이 늘거나 줄었으면 전과 같이 전체를 새로 읽습니다.
