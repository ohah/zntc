# @zntc/web

## 0.2.0

### Breaking changes

Read hashed script and stylesheet names from the generated HTML and remove calls to the former style rewriting helpers. See the [0.2.0 migration guide](https://github.com/ohah/zntc/blob/v0.2.0/documents/src/content/docs/guides/migration.md).

### Minor Changes

- c3b6b0f: 개발 중에 새 파일을 만들어 import하거나 import를 지워도 앱의 상태가 남습니다.

  예전에는 모듈이 하나라도 늘거나 줄면 웹 페이지와 React Native 앱이 전체를 새로 읽었습니다. 이제 새 모듈을 갱신에 함께 보냅니다. React Native 앱은 이때 전체 번들을 다시 만들 때까지 기다리지도 않습니다. `zntc dev`의 웹 페이지는 새로 만든 JSON이나 이미지를 import할 때도 새로 읽지 않습니다. stylesheet나 설정 파일이 바뀌면 전과 같이 새로 읽습니다.

  `watch()`의 `onRebuild`와 `--watch-json`은 모듈이 늘거나 줄면 `graphChanged: true`와 함께 `updates`를 알립니다. `updates`가 있으면 그것만 적용해도 되고, 없으면 전체를 새로 읽어야 합니다. `graphChanged`만 보고 새로 읽던 코드는 그대로 동작합니다.

- 0a98a34: 앱 폴더 밖의 스타일도 앱 안의 스타일과 똑같이 처리합니다. 공용 폴더나 워크스페이스 패키지의 `.scss`, `.module.css`, 일반 CSS를 JS·CSS·HTML에서 바로 쓸 수 있고, 앱의 Sass·PostCSS 설정이 적용됩니다. `node_modules`에 설치된 패키지의 `.scss`와 `.module.css`도 import할 수 있습니다.

  같이 바뀐 것:
  - `@import`된 CSS를 고치면 새로고침 없이 스타일만 바뀝니다.
  - PostCSS·Sass·CSS Modules를 쓰는 앱의 오류가 임시 폴더 대신 사용자 파일의 경로를 알려 줍니다.
  - 감시 이벤트의 오류 항목에 오류 종류(`code`)가 들어갑니다.
  - `@zntc/web`의 `rewriteSassReferences`, `rewriteCssModuleReferences`, `isStyleReferenceSource`, `runPostcssIfConfigured`를 없앴습니다. 이제 번들러가 경로를 해석할 때 처리된 스타일을 고릅니다.

- 02cd7f5: PostCSS·Sass·CSS Modules를 쓰는 앱을 더 이상 임시 폴더에 통째로 복사하지 않습니다. 원본은 있는 자리에서 읽고 만든 CSS만 임시 폴더에 씁니다. 파일이 많은 앱일수록 `zntc build`와 `zntc dev`의 시작이 빨라집니다. 파일이 25,000개인 앱에서 빌드가 약 11초에서 1.6초로 줄었습니다.

  같이 바뀐 것:
  - metafile과 플러그인에 임시 폴더 대신 실제 파일의 경로가 나옵니다. 스타일의 `onLoad`에는 처리된 내용이 있는 파일의 경로가 갑니다.
  - 앱 밖의 `.scss`, `.module.css`를 쓰면 소스맵에 임시 폴더의 경로가 들어가 빌드할 때마다 결과가 달라지던 문제를 고쳤습니다.
  - 소스가 그대로인데도 빌드할 때마다 청크 파일의 이름이 바뀔 수 있던 문제를 고쳤습니다. `--jsx-dev`의 파일 이름과 styled-components의 `componentId`에도 임시 폴더가 섞여 있었습니다.
  - `--disk-cache`가 이런 앱에서는 한 번도 맞지 않고 빌드할 때마다 파일만 늘어나던 문제를 고쳤습니다.
  - `runBeforeMain`의 파일을 앱에서도 불러오면 두 번 실행되던 문제를 고쳤습니다.
  - `look.css`와 `look.scss`가 함께 있으면 `look.css`를 불러도 `look.scss`의 결과가 나오던 문제를 고쳤습니다.
  - 개발 서버에서 스타일시트를 삭제해도 `public`에서 가져온 같은 이름의 소스맵은 유지됩니다.
  - `import.meta.glob('./*.js')`에 CSS Modules와 Sass용으로 만든 파일이 섞이던 문제를 고쳤습니다.
  - PostCSS 플러그인이 `@import "./look.css"`를 직접 읽는 경우 `look.scss`만 있으면 이제 찾지 못합니다. 오류 문구가 `look.scss`를 알려 줍니다. 스크립트나 다른 Sass 파일에서 불러 주세요.
  - `@zntc/web`의 `prepareAppCssPipelineRoot`는 `prepareAppStyles`로 바뀌었고, `runPostcssForAppDev`, `transformCssPreprocessors`, `transformCssModules`, `cssPreprocessorProxyPath`, `blameOriginals`, `cleanupPostcssTempRoot`를 없앴습니다.

### Patch Changes

- 91d0ce8: Reduce startup time and memory use in `zntc dev` for large projects. The server now checks each file once per scan while still catching changes made during startup.
- 21ed0a2: Keep route styles out of other tabs when the dev server compiles a first visit and a CSS edit together. The open page receives the edited stylesheet without losing its state.
- c40961b: In `zntc dev --lazy`, opening a route in one tab no longer adds its styles to the initial page in other tabs. Editing those styles updates only tabs that loaded the route.

- 9f2358d: `zntc dev` no longer misses changes to files outside the app folder, like a stylesheet of the monorepo that the app imports. It relied on events of the system alone, which macOS drops when it is busy and does not send at all right after the server has started. The server now compares these files every second as well. A file that was saved while the server was reading it is read again.
- a321946: Accept the documented `zntc bundle <entry>` command, and report build errors as `file:line:column: reason` in the terminal, the overlay and the React Native error screen instead of `BundleFailed`.
- 0599c14: Find files with spaces, Korean or other non-ASCII characters and `%` in their names, in `dev`, `preview` and `--serve`, and write addresses that lead to them into HTML, CSS and bundles.
- 8b7bbb7: 개발 중에 `import()` 가 있는 파일을 저장한 뒤에도 그 `import()` 가 동작합니다. 예전에는 갱신된 코드가 서버에 없는 파일을 요청하거나(웹) 앱의 변수를 찾지 못했습니다(React Native). 새 파일을 `import()` 하거나 아직 불러오지 않은 파일을 고쳐도 됩니다.

  `--bundle --dev` 와 `devMode` 빌드도 파일을 나누지 않으면 `import()` 대상을 번들에 함께 담습니다.

- 7365331: A source file that is a symbolic link belongs to where it really is, as in Node: `src/link.js`, a link to `../real/real.js`, finds `./near.js` in `real`, not in `src`, and several links to one file are one module. With `preserveSymlinks` it stays where the link is.

  An app with PostCSS, Sass or CSS Modules finds packages in the `node_modules` of a subfolder. The build used to stop with `ZNTC0100`.

- 5434a3f: `zntc build` obeys every option of `zntc bundle`, on the command line and in `zntc.config`. It used to ignore about ninety of them without a word, among them `target`, `browserslist`, `external`, `loader`, `drop` and `conditions`. What a page decides itself (`format`, `platform`, `outfile`, `entryPoints` and a few more) is an error that says why when it is a flag, and a warning when it stands in the config, so that `zntc bundle` and `zntc build` can share one file. A flag that has no effect on the command, such as `zntc build --port`, is an error, too. `zntc build` also prints the warnings of the bundler.

  Options of the config that no command read now work: `logLevel`, `jsxDev`, `tsconfigPath`, `aliasExact`, `dropConsole`, `dropDebugger` and `manualChunks`. `outbase` had no effect in any command and now is where `[dir]` in names begins. `manualChunks` works in `buildSync()`, `disableHierarchicalLookup` works in the JavaScript API, and `--line-limit` and `--sourcemap-debug-ids` work with `--splitting`.

  `zntc dev` always serves source maps. With `--sourcemap` it used to answer 404 for the map of the bundle. It no longer asks apps without React to install `react-refresh`.

  The native command line builds and serves pages with the same options. It reads `entryPoints`, `outfile`, `outdir`, `define`, `alias`, `loader` and everything else that has a flag from `zntc.config.json`, and names what it does not read. `define`, `alias` or `loader` as an object used to make it ignore the whole file. `--outdir` works for a single file.

  `zntc a.js b.js` without `--bundle` is an error. It used to convert the first file and say nothing about the others.

- efcdcdd: Plugins can use `namespace` in `onResolve`, `onLoad` and `onTransform` as in esbuild. It was ignored before, so an `onLoad` for virtual modules received every file. A module is identified by its namespace and path, and `onLoad` may return `resolveDir` to say where its imports are looked up. An `onLoad` without a namespace also receives the modules of other namespaces; add `namespace: "file"` if it reads from the disk.
- 19019bc: CSS Modules나 Sass를 쓰는 앱에서 PostCSS 플러그인이 없으면 설정 검색 뒤에 PostCSS 엔진을 불러오지 않아 빌드와 개발 서버 시작 비용이 줄었습니다.
- 09d9252: The development servers find `react-refresh` wherever an import of it would: in all folders above the app, as in a workspace with packages at its root, and for an app that is reached through a link. They only looked next to the entry file and in the working directory. They warned "react-refresh not found" although it was installed, and components of a linked app, or of an app served with `zntc --serve`, lost their state on a save.
- db44ea1: Treat `--base ./` like `--base .`: assets get relative addresses instead of `/./main.js`.
- d0dea83: `zntc dev` no longer reloads the page for files that did not change. On macOS, files written shortly before the server started could be reported late and cost the state of the page. Editors that save through a temporary or backup file, like JetBrains IDEs and Vim, reloaded the page with every save. Now a saved stylesheet or script is updated in place there, too. A save during the first build, or one that macOS does not report, no longer gets lost.
- Updated dependencies [c1a2f9c]
- Updated dependencies [d92169d]
- Updated dependencies [d723b15]
- Updated dependencies [25f2bac]
- Updated dependencies [fa2207b]
- Updated dependencies [8ef8877]
- Updated dependencies [96ae6f6]
- Updated dependencies [09b50ef]
- Updated dependencies [da13af1]
- Updated dependencies [876dd67]
- Updated dependencies [0da0607]
- Updated dependencies [d8ad842]
- Updated dependencies [d66a9aa]
- Updated dependencies [d9325d3]
- Updated dependencies [25a4e73]
- Updated dependencies [ded0096]
- Updated dependencies [acf69f4]
- Updated dependencies [3c6757c]
- Updated dependencies [1d7925e]
- Updated dependencies [a6e48f1]
- Updated dependencies [9859f65]
- Updated dependencies [4808530]
- Updated dependencies [5865c17]
- Updated dependencies [1239b72]
- Updated dependencies [56e372e]
- Updated dependencies [36a11e5]
- Updated dependencies [59684e0]
- Updated dependencies [3f4f26c]
- Updated dependencies [bf04bae]
- Updated dependencies [2b0ff45]
- Updated dependencies [e265deb]
- Updated dependencies [e5aab8b]
- Updated dependencies [6bf51d4]
- Updated dependencies [99c5e39]
- Updated dependencies [60bde7e]
- Updated dependencies [ad720a0]
- Updated dependencies [09ffcb0]
- Updated dependencies [4e50c9e]
- Updated dependencies [7e1bbbd]
- Updated dependencies [21056c9]
- Updated dependencies [9f2358d]
- Updated dependencies [18b0f7e]
- Updated dependencies [e595b0e]
- Updated dependencies [08fcff2]
- Updated dependencies [111ccb6]
- Updated dependencies [4112b3e]
- Updated dependencies [80e8ac9]
- Updated dependencies [4c286c6]
- Updated dependencies [ab47d65]
- Updated dependencies [a518663]
- Updated dependencies [9e4eae0]
- Updated dependencies [8cecd3e]
- Updated dependencies [50faa97]
- Updated dependencies [4d14d32]
- Updated dependencies [318e91d]
- Updated dependencies [8b244fb]
- Updated dependencies [6a6c145]
- Updated dependencies [2dfd430]
- Updated dependencies [850ba9d]
- Updated dependencies [3b813fc]
- Updated dependencies [3f3735f]
- Updated dependencies [53615bf]
- Updated dependencies [230055d]
- Updated dependencies [3c75a5a]
- Updated dependencies [aefc491]
- Updated dependencies [f309c8e]
- Updated dependencies [adbb893]
- Updated dependencies [06d7e7a]
- Updated dependencies [dc62e37]
- Updated dependencies [c8e274c]
- Updated dependencies [94ac572]
- Updated dependencies [f971003]
- Updated dependencies [c85feb8]
- Updated dependencies [1a23c32]
- Updated dependencies [369e2c0]
- Updated dependencies [392b001]
- Updated dependencies [1c1aa88]
- Updated dependencies [ed1e639]
- Updated dependencies [1c1aa88]
- Updated dependencies [586bb66]
- Updated dependencies [dc1b958]
- Updated dependencies [eaabc8c]
- Updated dependencies [7c03535]
- Updated dependencies [b0891e2]
- Updated dependencies [4c9a26c]
- Updated dependencies [a5a07f2]
- Updated dependencies [55852d4]
- Updated dependencies [c0ffc33]
- Updated dependencies [4e744cc]
- Updated dependencies [e81777c]
- Updated dependencies [187d4ae]
- Updated dependencies [66b0f1f]
- Updated dependencies [0827b45]
- Updated dependencies [9cdfb2a]
- Updated dependencies [f0b5ee7]
- Updated dependencies [7bf3667]
- Updated dependencies [c6377a4]
- Updated dependencies [959be19]
- Updated dependencies [206ce4a]
- Updated dependencies [5e4b939]
- Updated dependencies [a698143]
- Updated dependencies [050d572]
- Updated dependencies [b0050de]
- Updated dependencies [9fbefd5]
- Updated dependencies [93ead4e]
- Updated dependencies [9452eaf]
- Updated dependencies [03c831e]
- Updated dependencies [6e28516]
- Updated dependencies [b80e9cb]
- Updated dependencies [a14b108]
- Updated dependencies [fcaa86c]
- Updated dependencies [482af28]
- Updated dependencies [006d768]
- Updated dependencies [f6441b1]
- Updated dependencies [d1d9881]
- Updated dependencies [2255879]
- Updated dependencies [765f3eb]
- Updated dependencies [af38652]
- Updated dependencies [15ce5f5]
- Updated dependencies [6cc89ae]
- Updated dependencies [c105ec2]
- Updated dependencies [29d5a52]
- Updated dependencies [c867ff0]
- Updated dependencies [b5cc569]
- Updated dependencies [f6dd9b2]
- Updated dependencies [a321946]
- Updated dependencies [ea6e9eb]
- Updated dependencies [f73f2a8]
- Updated dependencies [7d609e6]
- Updated dependencies [79a3676]
- Updated dependencies [ad2d754]
- Updated dependencies [f79dfff]
- Updated dependencies [d8758cf]
- Updated dependencies [33a7378]
- Updated dependencies [3ca120a]
- Updated dependencies [6ccf433]
- Updated dependencies [65bde0c]
- Updated dependencies [f8d2fd0]
- Updated dependencies [d07f8f6]
- Updated dependencies [1bafe73]
- Updated dependencies [7ecaae6]
- Updated dependencies [03f6cd9]
- Updated dependencies [9cc1bd7]
- Updated dependencies [b7939d3]
- Updated dependencies [c776591]
- Updated dependencies [f7ea0ee]
- Updated dependencies [60de5d5]
- Updated dependencies [9a0c1ec]
- Updated dependencies [9725fa3]
- Updated dependencies [ef5d56f]
- Updated dependencies [bf32aff]
- Updated dependencies [614e801]
- Updated dependencies [2e0cd14]
- Updated dependencies [8b157ad]
- Updated dependencies [7239448]
- Updated dependencies [b1b834e]
- Updated dependencies [e410674]
- Updated dependencies [1261c2e]
- Updated dependencies [37e4174]
- Updated dependencies [97bd9f3]
- Updated dependencies [4cc7798]
- Updated dependencies [da296dc]
- Updated dependencies [94983d8]
- Updated dependencies [517dd50]
- Updated dependencies [4d49e30]
- Updated dependencies [a01c3e4]
- Updated dependencies [9d8163f]
- Updated dependencies [ff5dd93]
- Updated dependencies [4d080ea]
- Updated dependencies [7e2b630]
- Updated dependencies [0599c14]
- Updated dependencies [177fe1a]
- Updated dependencies [41c968d]
- Updated dependencies [27fc092]
- Updated dependencies [562d80e]
- Updated dependencies [a4a1d54]
- Updated dependencies [e04e27a]
- Updated dependencies [fff3ecd]
- Updated dependencies [ab4deb3]
- Updated dependencies [66a62f3]
- Updated dependencies [ab03f48]
- Updated dependencies [d39646b]
- Updated dependencies [02d2845]
- Updated dependencies [e86ca3e]
- Updated dependencies [f25afd4]
- Updated dependencies [8b797f5]
- Updated dependencies [147297d]
- Updated dependencies [ae0844b]
- Updated dependencies [239b1ef]
- Updated dependencies [24f127a]
- Updated dependencies [8fd68b7]
- Updated dependencies [62a1802]
- Updated dependencies [158495f]
- Updated dependencies [4bfba91]
- Updated dependencies [75c5df5]
- Updated dependencies [d9f3313]
- Updated dependencies [8c7f61c]
- Updated dependencies [5ee92d6]
- Updated dependencies [181f9d3]
- Updated dependencies [4011d78]
- Updated dependencies [62b995e]
- Updated dependencies [017da22]
- Updated dependencies [0a4db6e]
- Updated dependencies [c58f2d5]
- Updated dependencies [a0d22d5]
- Updated dependencies [f00e3f0]
- Updated dependencies [a8dd156]
- Updated dependencies [07f5446]
- Updated dependencies [5e16bec]
- Updated dependencies [65c38e8]
- Updated dependencies [f0b3bcf]
- Updated dependencies [0c0b9df]
- Updated dependencies [ddd0cab]
- Updated dependencies [b884721]
- Updated dependencies [522aa73]
- Updated dependencies [8b7bbb7]
- Updated dependencies [4e37337]
- Updated dependencies [1947c54]
- Updated dependencies [852197f]
- Updated dependencies [afcaa16]
- Updated dependencies [79879e9]
- Updated dependencies [e2a3a03]
- Updated dependencies [b25921c]
- Updated dependencies [29c91a7]
- Updated dependencies [7042ce7]
- Updated dependencies [0ce8d32]
- Updated dependencies [0d2ca62]
- Updated dependencies [dcb8d0f]
- Updated dependencies [08faecf]
- Updated dependencies [2065f8d]
- Updated dependencies [6a2e90e]
- Updated dependencies [4e31dac]
- Updated dependencies [77284f1]
- Updated dependencies [259209d]
- Updated dependencies [5865c17]
- Updated dependencies [53ab005]
- Updated dependencies [0eb8b87]
- Updated dependencies [a0ec7e7]
- Updated dependencies [b12c43c]
- Updated dependencies [272d25a]
- Updated dependencies [51a241d]
- Updated dependencies [1441748]
- Updated dependencies [dc503b9]
- Updated dependencies [3a4cf72]
- Updated dependencies [b1052bf]
- Updated dependencies [130296a]
- Updated dependencies [a0de433]
- Updated dependencies [769b82f]
- Updated dependencies [dbbf34e]
- Updated dependencies [df72a54]
- Updated dependencies [5682724]
- Updated dependencies [7365331]
- Updated dependencies [b526820]
- Updated dependencies [de04488]
- Updated dependencies [9735c3d]
- Updated dependencies [7a53966]
- Updated dependencies [312d04d]
- Updated dependencies [6ae6152]
- Updated dependencies [1f4d079]
- Updated dependencies [da6d1b3]
- Updated dependencies [56bec36]
- Updated dependencies [d3ce855]
- Updated dependencies [6254dde]
- Updated dependencies [506fa56]
- Updated dependencies [db2b966]
- Updated dependencies [315089f]
- Updated dependencies [0e6a1a9]
- Updated dependencies [564b87d]
- Updated dependencies [d218af0]
- Updated dependencies [37df2cf]
- Updated dependencies [f990f3e]
- Updated dependencies [f41d529]
- Updated dependencies [f7947f3]
- Updated dependencies [409222e]
- Updated dependencies [f4a1c9d]
- Updated dependencies [73d5eab]
- Updated dependencies [54b4684]
- Updated dependencies [abc94de]
- Updated dependencies [970f12f]
- Updated dependencies [8e70440]
- Updated dependencies [b9b1867]
- Updated dependencies [b4ca80c]
- Updated dependencies [d56cb9c]
- Updated dependencies [a572917]
- Updated dependencies [f998ffc]
- Updated dependencies [cd51dac]
- Updated dependencies [f26b776]
- Updated dependencies [49df831]
- Updated dependencies [232d707]
- Updated dependencies [b3718c6]
- Updated dependencies [eb7308b]
- Updated dependencies [8af27b3]
- Updated dependencies [0fa76f3]
- Updated dependencies [9cec8ca]
- Updated dependencies [86da64d]
- Updated dependencies [7ac2c89]
- Updated dependencies [d18a269]
- Updated dependencies [61de9f0]
- Updated dependencies [d903d59]
- Updated dependencies [7658491]
- Updated dependencies [6cee4e5]
- Updated dependencies [363b99c]
- Updated dependencies [9e703f0]
- Updated dependencies [2b460fd]
- Updated dependencies [fbe7a06]
- Updated dependencies [48cd81c]
- Updated dependencies [ee4dfd6]
- Updated dependencies [3d0d55d]
- Updated dependencies [29190fc]
- Updated dependencies [a7ca561]
- Updated dependencies [fb8c57c]
- Updated dependencies [56e5f86]
- Updated dependencies [00db2e2]
- Updated dependencies [c920f26]
- Updated dependencies [c3b6b0f]
- Updated dependencies [f183afa]
- Updated dependencies [857f7a8]
- Updated dependencies [d8028a9]
- Updated dependencies [ca253ad]
- Updated dependencies [cc30b95]
- Updated dependencies [2888e0b]
- Updated dependencies [216b96a]
- Updated dependencies [7a7d4bb]
- Updated dependencies [1011d99]
- Updated dependencies [2ff629e]
- Updated dependencies [ce04194]
- Updated dependencies [f1e9df4]
- Updated dependencies [01015c3]
- Updated dependencies [c45cf8a]
- Updated dependencies [625a68f]
- Updated dependencies [dbecd04]
- Updated dependencies [2e6b810]
- Updated dependencies [0a514ea]
- Updated dependencies [cb314e4]
- Updated dependencies [5434a3f]
- Updated dependencies [c5bd33b]
- Updated dependencies [bf0b08f]
- Updated dependencies [62328bd]
- Updated dependencies [8c470b8]
- Updated dependencies [d364ceb]
- Updated dependencies [f112ca4]
- Updated dependencies [67f9b68]
- Updated dependencies [7c90d60]
- Updated dependencies [5d41243]
- Updated dependencies [cdbdc57]
- Updated dependencies [5bcd4a3]
- Updated dependencies [a2df170]
- Updated dependencies [c68d785]
- Updated dependencies [7e62e0c]
- Updated dependencies [3cc7de1]
- Updated dependencies [b819a18]
- Updated dependencies [1e224c1]
- Updated dependencies [b0b9402]
- Updated dependencies [efcdcdd]
- Updated dependencies [a9802a2]
- Updated dependencies [94bbcca]
- Updated dependencies [c39a18a]
- Updated dependencies [22de2a2]
- Updated dependencies [b8ad921]
- Updated dependencies [84d2b52]
- Updated dependencies [d473549]
- Updated dependencies [6fa7c6c]
- Updated dependencies [fcd9ac0]
- Updated dependencies [990e8b5]
- Updated dependencies [e9080e8]
- Updated dependencies [234f006]
- Updated dependencies [5d74784]
- Updated dependencies [71bce2d]
- Updated dependencies [485709e]
- Updated dependencies [e8536c9]
- Updated dependencies [e2e2f37]
- Updated dependencies [b3b1253]
- Updated dependencies [0aca80d]
- Updated dependencies [c6924f8]
- Updated dependencies [114e5ff]
- Updated dependencies [94bf06f]
- Updated dependencies [5b39cdb]
- Updated dependencies [e5f5b24]
- Updated dependencies [6a2d9b3]
- Updated dependencies [476b141]
- Updated dependencies [e77f517]
- Updated dependencies [6443f52]
- Updated dependencies [2f43976]
- Updated dependencies [91e7782]
- Updated dependencies [e786db2]
- Updated dependencies [8040d76]
- Updated dependencies [6f65465]
- Updated dependencies [27e77cb]
- Updated dependencies [a35358a]
- Updated dependencies [a803370]
- Updated dependencies [bc790bb]
- Updated dependencies [01c2560]
- Updated dependencies [54388de]
- Updated dependencies [970cb19]
- Updated dependencies [dac0ba6]
- Updated dependencies [3e4942b]
- Updated dependencies [09d9252]
- Updated dependencies [2c89c1d]
- Updated dependencies [08a45ee]
- Updated dependencies [4c7fe12]
- Updated dependencies [1738d62]
- Updated dependencies [b169117]
- Updated dependencies [c69e37a]
- Updated dependencies [db44ea1]
- Updated dependencies [d0dea83]
- Updated dependencies [b512eb1]
- Updated dependencies [2de72a8]
- Updated dependencies [7c2cf58]
- Updated dependencies [a336b56]
- Updated dependencies [9522ba2]
- Updated dependencies [3e34c80]
- Updated dependencies [4902c2e]
- Updated dependencies [fe2e30e]
- Updated dependencies [5177168]
- Updated dependencies [c5c1159]
- Updated dependencies [bb9a9cc]
- Updated dependencies [914ed40]
- Updated dependencies [d3ce855]
- Updated dependencies [69b6a7c]
- Updated dependencies [221a282]
- Updated dependencies [213ad41]
- Updated dependencies [2327314]
- Updated dependencies [90aea82]
- Updated dependencies [26debc4]
- Updated dependencies [17bf0da]
- Updated dependencies [c267e7d]
- Updated dependencies [a371ef6]
- Updated dependencies [981ce5c]
- Updated dependencies [d376390]
- Updated dependencies [85f186a]
- Updated dependencies [3b51bc9]
- Updated dependencies [5281885]
- Updated dependencies [cd3978d]
- Updated dependencies [f3db5bf]
- Updated dependencies [a345097]
- Updated dependencies [f096e59]
- Updated dependencies [056fc6b]
- Updated dependencies [9118ef9]
- Updated dependencies [4b98bf6]
- Updated dependencies [a8af951]
- Updated dependencies [2a818e2]
- Updated dependencies [7ab8c5d]
- Updated dependencies [4a81f73]
- Updated dependencies [5159b09]
- Updated dependencies [d997db7]
- Updated dependencies [f8b9dfa]
- Updated dependencies [f0c759f]
- Updated dependencies [1b86cce]
- Updated dependencies [2b6c301]
- Updated dependencies [7f472e2]
- Updated dependencies [669236d]
- Updated dependencies [f32c67c]
- Updated dependencies [a211d83]
- Updated dependencies [fb76583]
- Updated dependencies [40b0555]
- Updated dependencies [813b5cf]
- Updated dependencies [854b177]
- Updated dependencies [7881a0c]
- Updated dependencies [142e067]
- Updated dependencies [c851e0e]
- Updated dependencies [9b91e38]
- Updated dependencies [3795ade]
- Updated dependencies [89ab7b9]
- Updated dependencies [7842588]
- Updated dependencies [e36e70b]
- Updated dependencies [7ed360c]
- Updated dependencies [af847b5]
- Updated dependencies [a2b664d]
- Updated dependencies [1dc2151]
- Updated dependencies [acb9630]
- Updated dependencies [a88eb97]
- Updated dependencies [5c592dd]
- Updated dependencies [df163bc]
- Updated dependencies [624c9cb]
- Updated dependencies [e62d386]
- Updated dependencies [91a771a]
- Updated dependencies [5cf8e2f]
- Updated dependencies [6426411]
- Updated dependencies [6c6824c]
- Updated dependencies [45083a5]
- Updated dependencies [a952bb5]
- Updated dependencies [bf6ee49]
- Updated dependencies [272c15a]
- Updated dependencies [b1b4d2a]
- Updated dependencies [1840756]
- Updated dependencies [6964d49]
- Updated dependencies [282e031]
- Updated dependencies [795b434]
- Updated dependencies [a7e9d92]
- Updated dependencies [d95f6ba]
- Updated dependencies [b76f4f8]
- Updated dependencies [5cac8e1]
- Updated dependencies [4bbeff5]
- Updated dependencies [48453dd]
- Updated dependencies [f4e9801]
- Updated dependencies [0a98a34]
- Updated dependencies [02cd7f5]
- Updated dependencies [bbf5b42]
- Updated dependencies [32132aa]
- Updated dependencies [cec98fc]
- Updated dependencies [88db2a4]
- Updated dependencies [1188089]
- Updated dependencies [f009ac3]
- Updated dependencies [803f803]
- Updated dependencies [7d219f1]
- Updated dependencies [48a00c5]
- Updated dependencies [b01fbff]
- Updated dependencies [b14a6a4]
- Updated dependencies [c038330]
- Updated dependencies [a68b7e6]
- Updated dependencies [16277e9]
- Updated dependencies [d78b2c3]
- Updated dependencies [28f7c90]
- Updated dependencies [b2a98ca]
- Updated dependencies [ab1f794]
- Updated dependencies [634f034]
- Updated dependencies [929bbb2]
- Updated dependencies [55e4f12]
- Updated dependencies [ac1c4ff]
- Updated dependencies [ab70ea2]
- Updated dependencies [119190a]
- Updated dependencies [e7a183e]
- Updated dependencies [375123e]
- Updated dependencies [637a18a]
- Updated dependencies [7c023ea]
- Updated dependencies [e5634f6]
- Updated dependencies [d4073b4]
- Updated dependencies [fa3da89]
- Updated dependencies [d15a2a2]
- Updated dependencies [d582088]
- Updated dependencies [287badc]
- Updated dependencies [e7bd302]
- Updated dependencies [3f76c6e]
- Updated dependencies [0a9faef]
- Updated dependencies [1872248]
- Updated dependencies [e78b336]
- Updated dependencies [dcd234e]
- Updated dependencies [aeb3c3e]
- Updated dependencies [c09dad5]
- Updated dependencies [0c27e5c]
- Updated dependencies [71721cd]
- Updated dependencies [4d5c982]
- Updated dependencies [3aa6db4]
- Updated dependencies [f411ed0]
- Updated dependencies [a6489e7]
- Updated dependencies [687700d]
- Updated dependencies [1540d8a]
- Updated dependencies [4127fca]
  - @zntc/core@0.2.0

## 0.1.10

### Patch Changes

- 7e023f9: `zntc dev` 에서 CSS 를 수정할 때마다 hot swap 대신 **전체 페이지 리로드**가 일어나던 문제를
  고쳤다 (#4672).

  HMR 클라이언트는 `css-update` 의 `href` 와 pathname 이 일치하는 `<link>` 만 교체하고, 하나도
  못 맞추면 페이지를 리로드한다. 그런데 변경 통지는 소스 미러 경로(`/styles.css`)를 가리키고
  주입된 링크는 번들 CSS(`/main.css`)라 언제나 어긋났다.

  이제 dev 컨트롤러가 **자신이 주입한 href 를 기억**해 두고, 변경된 소스가 그중 하나면 그
  href 를 정확히 지목한다. 번들 CSS 로 합쳐져 어느 링크인지 단정할 수 없으면 `href` 를 비워
  보내 클라이언트가 **모든 stylesheet 를 갱신**하게 한다 — 전체 리로드보다 훨씬 싸고 앱 상태도
  보존된다.

- 9e42ba9: dev 컨트롤러에서 호출자가 없는 `injectBundleCssLinksFromOutdir` 를 제거하고, HMR `css-update` 메시지의 `href` 타입을 실제 동작에 맞췄습니다 (#4680, #4681).

  `href` 는 "어느 stylesheet 를 갱신할지" 를 가리키는데, 단정할 수 없을 때는 `null` 을 보내 **모든 stylesheet 를 갱신**하게 합니다. 타입은 `string` 으로만 선언돼 있어 실제와 어긋나 있었습니다.

  `@zntc/web` 의 `AppDevController` 인터페이스에서 메서드 하나가 빠집니다. dev 컨트롤러를 직접 임베드해 그 메서드를 호출하던 코드가 있다면 영향을 받습니다 — 저장소 안에는 호출자가 없었습니다.

- 757ccd9: `zntc dev` 에서 CSS Module / SCSS 와 plain `.css` 를 함께 import 하면 plain CSS 가 적용되지 않던 문제를 고쳤습니다 (#4675).

  dev 는 SCSS / CSS Modules 의 생성 CSS 만 페이지에 연결했습니다. plain `.css` 는 디스크에 미러돼 서빙까지 되는데 `<link>` 가 없어 도달하지 못했습니다.

  이제 **번들러가 실제로 따라간 CSS 목록**으로 링크를 겁니다. 디렉토리를 훑어 붙이면 import 하지도 않은 CSS 까지 적용되므로, 모듈 그래프에 들어온 것만 연결합니다. 같은 내용의 합본인 번들 CSS 는 중복이라 이 경우 연결하지 않습니다.

  CSS 를 고칠 때 해당 링크 하나만 정확히 갱신되는 것도 함께 고쳐집니다 — 예전에는 plain CSS 가 링크에 없어 "어느 링크인지 모름" 으로 떨어져 모든 stylesheet 를 다시 받았습니다.

- b558d49: `zntc dev` 를 한 번 돌린 프로젝트에서 `zntc build` 가 실패하던 문제를 고쳤다 (#4674).

  ```
  error: ENOENT: no such file or directory, open
    '/var/.../zntc-postcss-build-XXXX/.zntc-dev/s.module.css'
  ```

  PostCSS temp root 로 프로젝트를 복사할 때는 dev 산출 디렉토리(`.zntc-dev`)를 제외하는데,
  CSS Module **탐색**은 `outdir` 하나만 제외해서 `.zntc-dev` 안의 `.module.css` 를 처리 대상으로
  잡았다. 복사본에 그 파일이 없으니 열다가 죽었다.

  "무엇이 source 인가" 라는 같은 질문에 복사와 탐색이 다르게 답하던 것을 **하나의 목록**
  (`postcssExcludedDirs`)으로 합쳤다. `collectAppFiles` 에 `skipDirs` 를 추가해 같은 목록을
  그대로 넘긴다.

- 0ab0b3e: `zntc dev` 에서 PostCSS 설정이 있을 때 번들 CSS 가 망가지던 문제를 고쳤습니다 (#4679).

  첫 CSS 편집에서 PostCSS 변환이 통째로 사라지고 그 뒤로는 갱신이 멈췄습니다. Tailwind 처럼 PostCSS 에 의존하는 설정에서는 저장 한 번에 스타일이 사라진 채 고정됐습니다.

  원인이 둘이었습니다. dev 에서는 번들러가 PostCSS 임시 트리를 입력으로 읽는데, CSS 를 고치면 그 트리에 원본이 덮여 쓰이고 처리 결과는 되돌아오지 않았습니다. 그리고 그 덮어쓰기가 파일을 교체해 macOS 의 파일 감시가 끊겼습니다 (#4682).

  부수 효과로, macOS 에서 **에디터의 원자적 저장**(임시파일을 쓰고 이름을 바꾸는 방식 — JetBrains IDE, `vim` 기본 설정, 많은 포매터가 이렇게 저장합니다) 이후 해당 파일의 변경이 영영 감지되지 않던 문제도 함께 해결됩니다. 이전에는 dev 서버를 재시작해야 했습니다.

- be5f0fb: `zntc dev` 에서 CSS import 를 지워도 스타일이 계속 적용되던 문제를 고쳤습니다 (#4671).

  링크 주입기가 추가만 하고 지우지 않아, JS 에서 `import './styles.css'` 를 없애도 `<link>` 가 HTML 에 남아 있었습니다. 이제 매 rebuild 마다 실제로 필요한 링크 집합에 맞춰 남은 링크를 지웁니다.

  주입한 링크에만 표시를 달아 구분하므로, `index.html` 에 직접 적어 둔 `<link>` 는 그대로 유지됩니다.

- f16ab4d: 하위 디렉토리에 `zntc dev` 산출물(`.zntc-dev`)이 남아 있으면 `zntc build` 가 같은 CSS Module 을 두 번 처리하던 문제를 고쳤습니다 (#4678).

  dev 산출 디렉토리에는 서빙용으로 **소스 CSS 가 그대로 미러**돼 있습니다. 예전에는 앱 루트의 `.zntc-dev` 만 걸러내서, 하위 앱이 dev 를 돌려 남긴 `sub/.zntc-dev` 가 소스로 취급됐습니다. 출력은 같았지만 빌드가 느려졌습니다.

  ⚠️ `--outdir` 로 이름을 바꾼 dev 산출물은 여전히 걸러지지 않습니다. `zntc build` 는 직전 `zntc dev` 가 어떤 outdir 을 썼는지 알 방법이 없습니다 — 알려진 한계로 #4678 에 남겨 둡니다.

- Updated dependencies [bfb98cf]
- Updated dependencies [757ccd9]
- Updated dependencies [0ab0b3e]
- Updated dependencies [be5f0fb]
- Updated dependencies [e113dc9]
  - @zntc/core@0.1.10

## 0.1.9

### Patch Changes

- Updated dependencies [85922e3]
- Updated dependencies [13c21ca]
- Updated dependencies [7e3ea66]
- Updated dependencies [e28ca9d]
  - @zntc/core@0.1.9

## 0.1.8

### Patch Changes

- Updated dependencies [c6885f6]
- Updated dependencies [f1c7dff]
- Updated dependencies [b3b8752]
- Updated dependencies [9c531f6]
- Updated dependencies [cdf7c85]
- Updated dependencies [4c18dfd]
- Updated dependencies [19944ac]
  - @zntc/core@0.1.8

## 0.1.7

### Patch Changes

- Updated dependencies [9f04c3a]
  - @zntc/core@0.1.7

## 0.1.6

### Patch Changes

- Updated dependencies [e3c8ac8]
  - @zntc/core@0.1.6

## 0.1.5

### Patch Changes

- Updated dependencies [5593c0e]
- Updated dependencies [413e86b]
- Updated dependencies [69dcc34]
- Updated dependencies [7b7afd9]
- Updated dependencies [3efda7c]
- Updated dependencies [43ad307]
- Updated dependencies [9274e02]
- Updated dependencies [2686be2]
- Updated dependencies [040b4be]
- Updated dependencies [19f9445]
- Updated dependencies [bd2fcaf]
- Updated dependencies [5e3bcbf]
- Updated dependencies [cc1f6de]
- Updated dependencies [593f4fe]
- Updated dependencies [2b6eaa6]
- Updated dependencies [ba6790e]
  - @zntc/core@0.1.5

## 0.1.4

### Patch Changes

- Updated dependencies [4cd691e]
- Updated dependencies [345d2cc]
- Updated dependencies [d916ea3]
- Updated dependencies [43245e6]
- Updated dependencies [c0cc120]
- Updated dependencies [5b8b6b2]
- Updated dependencies [3400ae1]
- Updated dependencies [5886863]
- Updated dependencies [51ff984]
- Updated dependencies [07eb2ba]
- Updated dependencies [20b3d1f]
- Updated dependencies [4cd691e]
- Updated dependencies [5a20552]
- Updated dependencies [8f0a320]
- Updated dependencies [7d55d86]
- Updated dependencies [00b5b66]
- Updated dependencies [2a926ba]
- Updated dependencies [b99caca]
- Updated dependencies [4cd691e]
- Updated dependencies [6222bf2]
- Updated dependencies [77409b1]
- Updated dependencies [53ab25e]
- Updated dependencies [4cd691e]
- Updated dependencies [d5f026b]
- Updated dependencies [7ad3022]
- Updated dependencies [6c292a3]
- Updated dependencies [cb58f6f]
- Updated dependencies [7242aa5]
- Updated dependencies [45a783c]
- Updated dependencies [33fcbb0]
- Updated dependencies [c06a4e9]
- Updated dependencies [311e32d]
- Updated dependencies [67bfbe5]
- Updated dependencies [20a894d]
- Updated dependencies [41abf90]
- Updated dependencies [1e48739]
- Updated dependencies [de1e03c]
- Updated dependencies [e66329b]
- Updated dependencies [62eef66]
- Updated dependencies [40e3d82]
- Updated dependencies [9593983]
- Updated dependencies [9433f96]
- Updated dependencies [7916018]
- Updated dependencies [6881eb0]
- Updated dependencies [4cd691e]
- Updated dependencies [16f1fda]
- Updated dependencies [9a26e88]
- Updated dependencies [8685326]
- Updated dependencies [e2026d6]
- Updated dependencies [8c5b013]
- Updated dependencies [eba909b]
- Updated dependencies [2f6adc9]
- Updated dependencies [f115678]
- Updated dependencies [07dd074]
  - @zntc/core@0.1.4

## 0.1.3

### Patch Changes

- Updated dependencies [c608d1b]
- Updated dependencies [b0d6898]
- Updated dependencies [b91fc85]
- Updated dependencies [872bf64]
- Updated dependencies [f91a98b]
- Updated dependencies [1f92385]
  - @zntc/core@0.1.3

## 0.1.2

### Patch Changes

- Updated dependencies [ab2c450]
  - @zntc/core@0.1.2
