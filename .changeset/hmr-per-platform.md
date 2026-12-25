---
"@zntc/react-native": patch
"@zntc/server": patch
---

iOS 와 Android 앱을 한 dev server 에 함께 연결했을 때, Hot Reload 업데이트를 그것이 만들어진 플랫폼의 앱에만 보냅니다. 전에는 두 플랫폼의 업데이트·새로고침·빌드 오류가 모든 앱에 갔습니다. 그래서 iOS 앱이 `Button.android.js` 의 코드를 받아 실행하거나, 한 번 저장할 때 두 번 갱신됐습니다.

빌드 오류가 난 뒤에 연결한 앱도 지금 있는 오류를 받습니다. 새 앱이 연결해도 다른 앱의 오류 화면이 사라지지 않습니다.
