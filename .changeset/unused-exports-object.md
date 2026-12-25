---
"@zntc/core": patch
---

아무도 읽지 않는 모듈의 exports 객체를 번들에서 뺍니다. 감싼 모듈은 export 마다 getter 가 달린 객체를 만드는데, 이름으로만 import 하는 모듈에는 필요 없습니다. 다른 모듈의 export 를 넘겨주기만 하는 getter 는 이제 그 모듈의 객체를 거치지 않고 변수를 바로 읽습니다. React Native 번들과 `import()` 를 한 파일로 묶은 번들이 작아집니다.
