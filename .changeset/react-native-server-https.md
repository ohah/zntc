---
"@zntc/core": minor
"@zntc/react-native": minor
---

`zntc dev --platform=react-native` 도 `--certfile` 과 `--keyfile` 을 받아 https 로 열립니다. 전에는 두 옵션을 말없이 무시했습니다. JS API 에서는 `serveRn` 의 `https: { cert, key }` 입니다.
