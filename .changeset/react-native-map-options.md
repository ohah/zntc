---
"@zntc/core": patch
---

React Native 번들에서 빠지던 옵션과 소스맵 링크를 고쳤습니다. `--max-workers`(`--jobs`)와 `--sourcemap-debug-ids` 가 이제 적용됩니다. `--sourcemap-output` 을 쓰면 번들 끝에 링크가 두 개 생기고 그중 하나에 빌드한 컴퓨터의 전체 경로가 들어갔는데, 이제 소스맵 파일 이름만 하나 남습니다.
