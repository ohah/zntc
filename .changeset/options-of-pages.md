---
"@zntc/core": patch
"@zntc/web": patch
---

`zntc build` obeys every option of `zntc bundle`, on the command line and in `zntc.config`. It used to ignore about ninety of them without a word, among them `target`, `browserslist`, `external`, `loader`, `drop` and `conditions`. What a page decides itself (`format`, `platform`, `outfile`, `entryPoints` and a few more) is an error that says why when it is a flag, and a warning when it stands in the config, so that `zntc bundle` and `zntc build` can share one file. A flag that has no effect on the command, such as `zntc build --port`, is an error, too. `zntc build` also prints the warnings of the bundler.

Options of the config that no command read now work: `logLevel`, `jsxDev`, `tsconfigPath`, `aliasExact`, `dropConsole`, `dropDebugger` and `manualChunks`. `outbase` had no effect in any command and now is where `[dir]` in names begins. `manualChunks` works in `buildSync()`, `disableHierarchicalLookup` works in the JavaScript API, and `--line-limit` and `--sourcemap-debug-ids` work with `--splitting`.

`zntc dev` always serves source maps. With `--sourcemap` it used to answer 404 for the map of the bundle. It no longer asks apps without React to install `react-refresh`.

The native command line builds and serves pages with the same options. It reads `entryPoints`, `outfile`, `outdir`, `define`, `alias`, `loader` and everything else that has a flag from `zntc.config.json`, and names what it does not read. `define`, `alias` or `loader` as an object used to make it ignore the whole file. `--outdir` works for a single file.

`zntc a.js b.js` without `--bundle` is an error. It used to convert the first file and say nothing about the others.
