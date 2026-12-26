---
"@zntc/core": patch
---

`--minify` 에서 CommonJS 모듈의 같은 멤버를 여러 파일이 한 글자 이름으로 가져올 때, 함수 안의 같은 글자 변수에
가려지던 문제를 고쳤습니다(예: `@headlessui/react` 의 `Fragment`).
