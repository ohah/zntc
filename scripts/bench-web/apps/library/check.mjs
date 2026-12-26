// Loads each entry of a built library and uses it. Prints "right", or fails. "With copies" means that
// an object of one entry is not an instance of the same class from another one.
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const files = readdirSync(process.argv[2], { recursive: true }).map(String);
const load = (name) => {
  const file = files.find((path) => new RegExp(`(^|/)${name}\\.m?js$`).test(path));
  assert.ok(file, `no output for ${name}`);
  return import(pathToFileURL(join(process.argv[2], file)));
};
const [index, collections, text, async] = await Promise.all(
  ['index', 'collections', 'text', 'async'].map(load),
);
assert.deepEqual(Object.keys(index).sort(), [
  'LruMap',
  'chunk',
  'groupBy',
  'limit',
  'retry',
  'slug',
  'sorted',
  'truncate',
  'version',
  'words',
]);
assert.deepEqual(collections.chunk([1, 2, 3], 2), [[1, 2], [3]]);
assert.throws(() => collections.chunk([1], 0), { name: 'RangeError' });
assert.deepEqual(collections.sorted([3, 1, 2]), [1, 2, 3]);
const lru = new collections.LruMap(1);
lru.set('a', 1);
lru.set('b', 2);
assert.equal(lru.size, 1);
assert.equal(lru.get('a'), undefined);
assert.equal(text.slug('Grüße an Alle'), 'grüße-an-alle');
let tries = 0;
const flaky = async () => (++tries < 3 ? Promise.reject(new Error('no')) : 'yes');
assert.equal(await async.retry(flaky), 'yes');
const one = async.limit(1);
assert.deepEqual(await Promise.all([one(async () => 1), one(async () => 2)]), [1, 2]);
console.log(index.LruMap === collections.LruMap ? 'right' : 'right, with copies');
