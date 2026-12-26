// Fills the folder that bench-web.mjs works in: the bundlers in their exact versions, ZNTC as npm
// would install it, and the projects.
import { execFileSync } from 'node:child_process';
import * as fs from 'node:fs';
import { join, resolve } from 'node:path';
import { CONTENDERS, OTHER_PACKAGES, OVERRIDES, PROJECTS } from './contenders.mjs';

const here = import.meta.dirname;
const run = (command, args, cwd) =>
  execFileSync(command, args, { cwd, stdio: ['ignore', 'inherit', 'inherit'] });
const readJson = (path) => JSON.parse(fs.readFileSync(path, 'utf8'));

/** No install scripts: nobody of these needs one, and the code is not ours. */
const npmInstall = (cwd, ...more) =>
  run('npm', ['install', '--ignore-scripts', '--no-audit', '--no-fund', ...more], cwd);

export function install(dir, { zntc, projects = Object.keys(PROJECTS) }) {
  fs.mkdirSync(dir, { recursive: true });
  const dependencies = { ...OTHER_PACKAGES };
  for (const packages of Object.values(CONTENDERS))
    for (const [name, version] of Object.entries(packages))
      if (version) dependencies[name] = version;
  const manifest = {
    name: 'bench-web',
    private: true,
    type: 'module',
    dependencies,
    overrides: OVERRIDES,
  };
  const text = `${JSON.stringify(manifest, null, 2)}\n`;
  const path = join(dir, 'package.json');
  if (!fs.existsSync(path) || fs.readFileSync(path, 'utf8') !== text) {
    fs.writeFileSync(path, text);
    npmInstall(dir, '--legacy-peer-deps');
  }
  fs.rmSync(join(dir, 'configs'), { recursive: true, force: true });
  fs.cpSync(join(here, 'configs'), join(dir, 'configs'), { recursive: true });
  installZntc(dir, resolve(zntc));
  for (const name of projects) installProject(dir, name, PROJECTS[name]);
}

/** Copies what the packages of this repository publish. */
function installZntc(dir, repository) {
  const platform = `core-${process.platform}-${process.arch}`;
  let commit = '';
  try {
    const args = ['rev-parse', '--short', 'HEAD'];
    commit = `+${execFileSync('git', args, { cwd: repository, encoding: 'utf8' }).trim()}`;
  } catch {} // a copy without history
  for (const name of ['core', 'web']) {
    const from = join(repository, 'packages', name);
    const to = join(dir, 'node_modules/@zntc', name);
    if (!fs.existsSync(join(from, 'dist/index.js')))
      throw new Error(`packages/${name} is not built: bun run --cwd packages/${name} build`);
    fs.rmSync(to, { recursive: true, force: true });
    const manifest = readJson(join(from, 'package.json'));
    for (const file of manifest.files) {
      if (fs.existsSync(join(from, file)))
        fs.cpSync(join(from, file), join(to, file), { recursive: true });
    }
    manifest.version += commit;
    fs.writeFileSync(join(to, 'package.json'), JSON.stringify(manifest, null, 2));
  }
  const addon = [
    join(repository, 'zig-out/lib/zntc.node'),
    join(repository, 'packages/core/zntc.node'),
  ].find((file) => fs.existsSync(file));
  if (!addon) throw new Error('the addon is not built: zig build napi');
  const to = join(dir, 'node_modules/@zntc', platform);
  fs.rmSync(to, { recursive: true, force: true });
  fs.mkdirSync(to, { recursive: true });
  fs.copyFileSync(join(repository, 'packages', platform, 'package.json'), join(to, 'package.json'));
  fs.copyFileSync(addon, join(to, 'zntc.node'));
}

function installProject(dir, name, project) {
  const root = projectRoot(dir, name);
  if (project.local) {
    fs.rmSync(root, { recursive: true, force: true });
    fs.cpSync(join(here, project.local), root, { recursive: true });
    return;
  }
  const { url, commit } = project.source;
  const clone = resolve(root, ...project.folder.split('/').map(() => '..'));
  if (!fs.existsSync(join(clone, '.git'))) {
    fs.mkdirSync(clone, { recursive: true });
    run('git', ['init', '--quiet'], clone);
    run('git', ['fetch', '--quiet', '--depth', '1', url, commit], clone);
    run('git', ['checkout', '--quiet', 'FETCH_HEAD'], clone);
    npmInstall(clone, '--omit=dev', '--legacy-peer-deps');
  }
  if (project.install && !fs.existsSync(join(root, 'node_modules'))) npmInstall(root, '--omit=dev');
  // Parcel 2 only reads `exports` of packages when the package.json of the project says so.
  for (const folder of [clone, root]) {
    const path = join(folder, 'package.json');
    const manifest = readJson(path);
    manifest['@parcel/resolver-default'] = { packageExports: true };
    fs.writeFileSync(path, `${JSON.stringify(manifest, null, 2)}\n`);
  }
  if (project.prepare) run(process.execPath, [project.prepare], root);
  // Only the page is ours: theirs asks for an icon that does not exist, or there is none.
  fs.writeFileSync(join(root, 'index.html'), pageOf(project.entry));
  // The other tools bring this along for their dev server. An application of ZNTC installs it.
  const refresh = join(root, 'node_modules/react-refresh');
  if (!fs.existsSync(refresh)) {
    fs.mkdirSync(join(root, 'node_modules'), { recursive: true });
    fs.symlinkSync(resolve(dir, 'node_modules/react-refresh'), refresh);
  }
  // An application has no `main`. With it, Parcel builds a library.
  const { main: _, ...manifest } = readJson(join(root, 'package.json'));
  fs.writeFileSync(join(root, 'package.json'), `${JSON.stringify(manifest, null, 2)}\n`);
}

const pageOf = (entry) => `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Bench</title>
  </head>
  <body>
    <div id="root"></div>
    <script type="module" src="./${entry}"></script>
  </body>
</html>
`;

export function projectRoot(dir, name) {
  const project = PROJECTS[name];
  return project.local
    ? join(dir, 'projects', name)
    : join(dir, 'projects', project.source.url.match(/([^/]+)\/[^/]+$/)[1], project.folder);
}

export function versionsOf(dir, bundler) {
  const versions = {};
  for (const name of Object.keys(CONTENDERS[bundler])) {
    const path = join(dir, 'node_modules', name, 'package.json');
    if (!fs.existsSync(path)) return null;
    versions[name] = readJson(path).version;
  }
  // The first one says which bundler it is, the others only help.
  const [own] = Object.keys(versions);
  return { [own.replace(/^parcel3$/, 'parcel')]: versions[own] };
}
