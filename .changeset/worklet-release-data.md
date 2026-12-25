---
"@zntc/core": patch
---

릴리스 빌드(`process.env.NODE_ENV` 이 `"production"`)의 worklet 에서 개발용 정보를 뺍니다. worklet 마다 원본 파일의 절대 경로(`__initData.location`), `__stackDetails`, `__pluginVersion` 이 들어가 있었습니다. 앱에 개발자 PC 의 경로가 남았고, worklet 을 만들 때마다 쓰지 않는 `Error` 도 하나씩 만들었습니다. 개발 빌드는 그대로입니다.
