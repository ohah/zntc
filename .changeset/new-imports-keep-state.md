---
'@zntc/core': minor
'@zntc/server': minor
'@zntc/web': minor
'@zntc/react-native': patch
---

개발 중에 새 파일을 만들어 import하거나 import를 지워도 앱의 상태가 남습니다.

예전에는 모듈이 하나라도 늘거나 줄면 웹 페이지와 React Native 앱이 전체를 새로 읽었습니다. 이제 새 모듈을 갱신에 함께 보냅니다. React Native 앱은 이때 전체 번들을 다시 만들 때까지 기다리지도 않습니다. `zntc dev`의 웹 페이지는 새로 만든 JSON이나 이미지를 import할 때도 새로 읽지 않습니다. stylesheet나 설정 파일이 바뀌면 전과 같이 새로 읽습니다.

`watch()`의 `onRebuild`와 `--watch-json`은 모듈이 늘거나 줄면 `graphChanged: true`와 함께 `updates`를 알립니다. `updates`가 있으면 그것만 적용해도 되고, 없으면 전체를 새로 읽어야 합니다. `graphChanged`만 보고 새로 읽던 코드는 그대로 동작합니다.
