---
'@zntc/core': patch
---

`watch()`와 `--watch`가 `minify`, `minifySyntax`를 켰을 때나 React Native 릴리스 빌드에서 두 번째 저장부터 `InvalidCrossChunkExport`로 실패하던 문제를 고쳤습니다.

출력하면서 이웃한 선언을 합치거나 상수를 계산한 결과를 다음 빌드가 다시 쓰는 구문 트리에 그대로 적었습니다. 이제 모듈마다 사본을 만들어 출력합니다. `import * as x`를 객체로 쓰는 프로젝트에서 생겼고, 0.1.10에는 없던 문제입니다.
