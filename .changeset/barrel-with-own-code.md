---
'@zntc/core': patch
---

`sideEffects: false` 인 패키지의 배럴 파일에 스스로 실행하는 코드가 있으면 `ReferenceError: ... is not defined` 로 죽던 문제를 고쳤습니다.

```js
import { init } from './observe';
if (typeof window !== 'undefined') init();
export { Image } from './Image';
```

`Image` 만 가져가면 `init` 은 번들에서 빠지는데 `init()` 을 부르는 문장은 남았습니다. Expo SDK 57 의 `expo-image` 가 이 모양입니다. 이제 둘 다 남습니다.
