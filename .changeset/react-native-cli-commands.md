---
"@zntc/react-native": minor
---

`npx react-native start` 와 `npx react-native bundle` 을 ZNTC 로 돌릴 수 있습니다. `react-native.config.js` 에 `commands: require('@zntc/react-native/commands')` 를 적으면 `run-ios`, `run-android` 와 Gradle release 빌드도 따라옵니다. Xcode 는 `ios/.xcode.env` 에 `CLI_PATH` 한 줄을 더하면 됩니다. 원래 명령의 옵션을 그대로 받고, Metro 에만 뜻이 있는 옵션은 경고합니다.
