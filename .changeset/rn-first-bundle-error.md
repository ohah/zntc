---
'@zntc/react-native': patch
---

앱이 처음 불러오는 번들을 빌드할 수 없을 때 앱의 빨간 화면에 파일과 줄이 나옵니다.

개발 서버가 오류를 던지는 스크립트 대신 React Native의 네이티브 로더가 읽는 형식(HTTP 500과 JSON)으로 답합니다. 번들의 원래 주소도 `multipart/mixed` 응답에 함께 보냅니다.
