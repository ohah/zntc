---
"@zntc/react-native": patch
---

React Native 개발 서버가 프로젝트의 비공개 파일을 내주던 문제를 고쳤습니다. `GET /assets/.env` 처럼 요청하면 어떤 파일이든 받을 수 있었습니다. 이제 Metro 처럼 `assetExts` 에 등록한 확장자만 내주고, `.env`, 키와 인증서, `.git`, `zntc.config` 는 등록해도 내주지 않습니다. 다른 웹사이트의 페이지가 보낸 요청은 React Native CLI 와 같은 기준으로 거절합니다. 앱, 에뮬레이터, 터널, DevTools 는 그대로 접속합니다.
