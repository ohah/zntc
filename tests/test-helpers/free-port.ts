import { createServer } from 'node:net';

// The system gives the ports of its own range to the next connection of any process, so one
// found there can be gone before the server under test binds it. Look below that range, and
// leave room for a server that moves on to the following port.
let last = 20_000 + Math.floor(Math.random() * 1_200) * 10;

/** A port that nothing listens on, for a server that a test is about to start. */
export async function findFreePort(): Promise<number> {
  for (;;) {
    last = last + 10 < 32_000 ? last + 10 : 20_000;
    const port = last;
    const free = await new Promise<boolean>((resolve) => {
      const probe = createServer();
      probe.once('error', () => resolve(false));
      probe.listen(port, '0.0.0.0', () => probe.close(() => resolve(true)));
    });
    if (free) return port;
  }
}
