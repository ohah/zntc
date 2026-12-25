---
'@zntc/react-native': minor
---

Expo CLI 를 쓰는 앱에서 iOS·Android 번들을 ZNTC 로 만들 수 있습니다. `metro.config.js` 한 줄이면 되고 명령은 그대로 씁니다.

```js
const { getDefaultConfig } = require('expo/metro-config');
const { withZntc } = require('@zntc/react-native');

module.exports = withZntc(getDefaultConfig(__dirname));
```

`expo start` 와 `expo run` 의 개발용 번들과 Fast Refresh, Xcode·Gradle 의 릴리스 번들(`expo export:embed`), `expo export` 가 모두 ZNTC 번들을 씁니다. 웹과 API 라우트는 계속 Metro 가 만듭니다. Expo SDK 55 부터 59 베타까지 번들을 실행해 첫 화면을 확인했고, 실제 기기에서는 아직 확인하지 않았습니다.

`@zntc/react-native` 를 `require()` 로도 불러올 수 있습니다.
