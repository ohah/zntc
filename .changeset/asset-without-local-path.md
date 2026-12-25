---
"@zntc/core": patch
---

React Native 번들의 이미지 정보에서 `fileSystemLocation` 을 뺍니다. 개발자 PC 의 절대 경로가 이미지마다 앱에 들어갔습니다. React Native 는 이 값을 읽지 않고, Metro 도 번들에 넣지 않습니다.
