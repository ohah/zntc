---
'@zntc/core': patch
---

`import * as X from './y'; export { X }` 로 내보낸 네임스페이스를 `require()` 로 불러오면 `ReferenceError: X is not defined` 로 죽던 문제를 고쳤습니다.

React Native 0.83 의 `AppRegistry` 가 이 모양이라, `import { AppRegistry } from 'react-native'` 를 쓰는 앱이 시작하지 못했습니다.
