---
'@zntc/core': patch
'@zntc/react-native': patch
---

개발 서버에서 다른 파일을 import하는 모듈을 저장해도 앱이 깨지지 않습니다.

- 웹: 앱의 다른 컴포넌트를 import하는 컴포넌트를 저장하면 `Title is not defined` 오류와 함께 화면이 비었습니다.
- 웹: CommonJS 파일을 다시 내보내는 파일이나 `target: es5`로 만든 파일을 저장하면 페이지가 새로고침됐습니다.
- React Native: 클래스나 async 함수가 있는 파일을 저장하면 상태를 잃고 앱 전체가 다시 시작됐고, 한 파일에 export를 추가한 뒤 다른 파일을 저장하면 `__initialized$2 is not defined` 오류가 났습니다.

이제 개발용 번들은 import한 값을 그 모듈의 exports 객체에서 읽습니다. 저장한 모듈의 새 값은 먼저 실행된 코드에도 보입니다. 개발용 번들이 조금 커집니다(React Native 예제 앱에서 약 4%).
