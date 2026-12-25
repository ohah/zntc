---
'@zntc/core': patch
---

기본값이 있는 매개변수를 받는 worklet 함수 선언이 모듈 밖에서 온 이름을 읽으면 빌드가 `invalid transform semantic edit: InvalidScope` 로 멈추던 문제를 고쳤습니다.

```js
import { limit } from './limit';

function clamp(value, low = 0) {
  'worklet';
  return Math.min(Math.max(value, low), limit);
}
```

Reanimated 4.8 에 이런 함수가 있어, Expo SDK 59 앱은 번들을 만들 수 없었습니다.
