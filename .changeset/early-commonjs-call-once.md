---
"@zntc/core": patch
---

여러 ES 모듈이 같은 CommonJS 모듈을 import 할 때 번들이 그 모듈을 미리 한 번만 부릅니다. 지금까지는
import 하는 파일 수만큼 `require_x();` 가 반복되어, 컴포넌트가 많은 React 앱의 번들이 커졌습니다.
