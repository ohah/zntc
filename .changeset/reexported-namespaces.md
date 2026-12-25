---
"@zntc/core": patch
---

`--preserve-modules` 에서 다른 파일을 거쳐 다시 내보낸 네임스페이스(`export * as ns`, `import * as ns; export { ns }`)를 통째로 읽거나 또 내보내면 없는 변수를 가리키던 문제를 고쳤습니다. `Export 'ns' is not defined in module` 이나 `ReferenceError` 로 멈췄습니다.
