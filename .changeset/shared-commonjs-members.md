---
"@zntc/core": patch
---

CommonJS 모듈의 같은 멤버(`react/jsx-runtime` 의 `jsx`, `react` 의 `useState` 등)를 여러 파일이 가져오면
출력 파일마다 변수 하나만 만들고 함께 씁니다. 그 변수의 이름도 이제 줄입니다. 컴포넌트가 많은 앱에서 파일마다
100바이트쯤 줄어듭니다.
