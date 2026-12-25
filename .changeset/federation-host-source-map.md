---
"@zntc/core": patch
---

Module Federation 호스트의 소스맵이 올바른 위치를 가리킵니다. 번들 앞에 붙는 연결 코드와 다시 쓴 `import("remote/…")` 만큼 열이 밀리지 않아, 첫 줄의 스택 추적이 엉뚱한 곳을 가리켰습니다. `sourcemapMode: "inline"` 의 맵도 같습니다.
