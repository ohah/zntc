---
"@zntc/core": minor
---

React Native 번들이 Metro 와 똑같은 asset 파일을 만듭니다.

- `--dev` 빌드에서도 `--assets-dest` 로 asset 을 복사합니다. 실제 기기에 올리는 Debug 빌드에서 이미지가 빠지지 않습니다.
- `--asset-catalog-dest` 를 지원합니다. iOS 이미지를 `RNAssets.xcassets` 에 넣습니다.
- 1x/2x/3x 파일이 없는 이미지(예: `logo@4x.png` 하나뿐)도 iOS 에 복사합니다.
- 번들 옆에 `logo-a449faeb.png` 같은 사본을 더는 남기지 않습니다. React Native 가 읽지 않는 파일이라 APK 만 커졌습니다.
- asset 을 쓰는데 `--assets-dest` 가 없으면 알려 줍니다. React Native 안의 순환 import 경고는 보이지 않습니다.
