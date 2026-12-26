---
'@zntc/core': patch
---

React Native 번들에서 export 마다 두던 초기화 표시(`__initialized`)를 없앱니다. 아직 초기화되지 않은 export 는 React Native 에서 `undefined` 로 읽히는데, 낮춘 변수는 표시가 없어도 그렇습니다. 모듈 안에서 먼저 읽을 수 있어 따로 검사하는 변수에만 남습니다. `--preserve-modules` 로 만든 파일이 배럴을 거쳐 읽은 값이 `undefined` 이던 것도 고칩니다.
