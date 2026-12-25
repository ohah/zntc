---
"@zntc/core": patch
---

`import()` 나 `require()` 로 같은 파일에 담긴 ES 모듈도 ES 모듈 출력에서 `import.meta` 를 그대로 씁니다. 예전에는 `import.meta.url` 이 `require("url")` 과 `__filename` 으로 바뀌어 `require is not defined` 로 멈췄습니다(`css-tree`). 코드 분할에서 `createRequire` 를 쓰는 파일이 여럿이면 같은 변수를 두 번 선언하던 문제도 고쳤습니다.
