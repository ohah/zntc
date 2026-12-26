// Parcel gives the URL of an imported image only for `url:./image.png`. The sources are the same for
// all bundlers, so this adds the prefix.
import { dirname, join } from 'node:path';
import { Resolver } from '@parcel/plugin';

export default new Resolver({
  resolve({ specifier, dependency }) {
    const { sourcePath } = dependency;
    if (!/^\..*\.(svg|png)$/.test(specifier) || !/\.[jt]sx?$/.test(sourcePath ?? '')) return null;
    return { filePath: join(dirname(sourcePath), specifier), pipeline: 'url' };
  },
});
