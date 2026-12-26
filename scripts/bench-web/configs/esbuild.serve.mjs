// The development server from the documentation of esbuild: it builds again and loads the page again.
import * as fs from 'node:fs';
import { context } from 'esbuild';
import { options } from './esbuild.mjs';
import { settings } from './settings.mjs';

const served = await context({ ...options, sourcemap: 'linked' });
fs.mkdirSync(settings.out, { recursive: true });
fs.writeFileSync(`${settings.out}/index.html`, settings.devPage);
await served.watch();
await served.serve({ host: '127.0.0.1', port: settings.port, servedir: settings.out });
