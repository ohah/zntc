---
'@zntc/react-native': patch
---

Fast Refresh로 갱신한 파일에서 난 오류의 stack trace가 올바른 파일과 줄을 가리킵니다.

예전에는 갱신된 코드의 위치를 처음 번들의 source map에서 찾아 상관없는 React Native 파일이 나왔습니다. LogBox에 보이는 코드에는 이제 줄 번호와 오류 위치 표시가 있습니다.
