---
'@zntc/core': patch
---

`watch()`가 도는 동안 `require()`하던 ES 모듈을 `import`만 하게 고치면, 새로 빌드한 것과 결과가 달랐던 문제를 고쳤습니다.

`require()`에 필요한 껍데기가 그 파일과 그 파일이 import하는 파일들에 계속 남았습니다. 그래서 결과가 더 컸고, 코드 분할에서는 `Duplicate export`로 실행되지 않거나 `preserveModules`에서 값이 빠지기도 했습니다. 이제 다시 쓰는 모듈도 파싱한 직후의 상태에서 새로 정합니다.
