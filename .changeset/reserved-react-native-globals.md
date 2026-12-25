---
'@zntc/react-native': patch
---

모듈 안의 이름이 Expo 와 React Native 가 전역에 설치하는 이름과 같아도 앱이 시작합니다.

모듈의 `class Location` 이 번들에서 전역 변수 `Location` 이 되어, Expo 가 같은 이름을 설치할 때 `Cannot redefine property: Location` 로 멈추거나 `Failed to set polyfill. TextEncoderStream is not configurable.` 로 폴리필이 빠졌습니다. 이제 번들이 이 이름들을 피합니다: `Location`, `TextDecoder`, `TextDecoderStream`, `TextEncoderStream`, `structuredClone`, `DOMException`, `Event`, `performance`, `navigator`, `alert` 등.
