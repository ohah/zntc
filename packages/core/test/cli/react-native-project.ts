import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

/** A project with just enough of React Native to run its bundle in Node. */
export function createReactNativeProject() {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), 'zntc-cli-rn-project-')));
  const put = (path: string, text: string) => {
    mkdirSync(join(dir, path, '..'), { recursive: true });
    writeFileSync(join(dir, path), text);
  };
  const rn = 'node_modules/react-native';
  put('package.json', '{"name":"app"}');
  put(`${rn}/package.json`, '{"name":"react-native","version":"0.85.0","main":"index.js"}');
  put(`${rn}/index.js`, "exports.cycle = require('./cycle');");
  put(`${rn}/cycle.js`, "exports.back = () => require('./index');");
  put(`${rn}/rn-get-polyfills.js`, 'module.exports = () => [];');
  put(`${rn}/Libraries/Core/InitializeCore.js`, '');
  put(
    `${rn}/Libraries/Image/AssetRegistry.js`,
    'exports.registerAsset = (asset) => console.log(JSON.stringify(asset));',
  );
  return { dir, put, remove: () => rmSync(dir, { recursive: true, force: true }) };
}
