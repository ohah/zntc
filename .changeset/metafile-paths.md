---
"@zntc/core": patch
---

Write the paths in a metafile relative to the working directory, like esbuild does. Inputs were absolute paths, outputs started at the output folder, and a single output was always called `bundle.js`. A tool that looks up entries of `inputs` by absolute path has to use `src/index.ts` instead of `/home/me/app/src/index.ts`, and `outputs` has `dist/index.js` instead of `index.js`.
