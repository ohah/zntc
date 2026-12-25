---
"@zntc/core": patch
---

`--rn-version` 이 0.84 보다 낮으면 class 와 async function 도 낮춥니다. React Native 문서는 모든 버전에서 둘을 쓸 수 있다고 하지만, 0.83 까지의 `hermesc` 는 컴파일하지 못해 `invalid statement encountered`·`async functions are unsupported` 로 릴리스 빌드가 실패했습니다. `<=0.84` 처럼 가장 낮은 버전에 맞추는 지정도 같습니다.
