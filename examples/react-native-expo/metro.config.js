// Expo CLI 가 읽는 설정. iOS·Android 번들은 ZNTC 가, 나머지는 Metro 가 만든다.
const { getDefaultConfig } = require('expo/metro-config');
const { withZntc } = require('@zntc/react-native');

module.exports = withZntc(getDefaultConfig(__dirname));
