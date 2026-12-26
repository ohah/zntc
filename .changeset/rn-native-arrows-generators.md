---
'@zntc/core': patch
---

React Native 번들에서 화살표 함수와 generator 를 `function` 과 상태 기계로 바꾸지 않고 그대로 둡니다. 지원하는 모든 Hermes 버전이 두 문법을 명세대로 실행합니다. 번들이 작아지고, 화살표 함수에 `new` 를 쓰면 이제 명세대로 `TypeError` 가 납니다.
