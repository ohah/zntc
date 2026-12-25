---
'@zntc/core': patch
---

`watch()`가 도는 동안 `require()`하던 ES 모듈을 지웠다가 다시 쓰면 `EsmRuntimeFactoryIdentityInvalid`로 실패하던 문제를 고쳤습니다.

이런 파일에 필요한 공용 함수는 한 모듈이 맡습니다. 그 모듈이 빠진 사이에 다른 모듈이 맡았는데, 돌아온 모듈도 계속 자기 것이라고 해서 둘이 됐습니다. 0.1.10에는 없던 문제입니다.
