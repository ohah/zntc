import { createServer } from 'node:net';

// The system gives the ports of its own range to the next connection of any process, so one
// found there can be gone before the server under test binds it. Look below that range, and
// leave room for a server that moves on to the following port.
let last = 20_000 + Math.floor(Math.random() * 1_200) * 10;

// macOS lets a socket listen on an address although another one has the port on a different address,
// so a server on ::1 only shows when ::1 itself is tried.
const hosts = ['127.0.0.1', '::1', '0.0.0.0', '::'];

function canListen(port: number, host: string): Promise<boolean> {
  return new Promise((resolve) => {
    const probe = createServer();
    // A machine without IPv6 has nothing there that could be in the way.
    probe.once('error', (error: NodeJS.ErrnoException) => resolve(error.code !== 'EADDRINUSE'));
    probe.listen(port, host, () => probe.close(() => resolve(true)));
  });
}

/** A port that nothing listens on, for a server that a test is about to start. */
export async function findFreePort(): Promise<number> {
  for (;;) {
    last = last + 10 < 32_000 ? last + 10 : 20_000;
    // Concurrent probes advance last while this call is checking the different hosts.
    const port = last;
    let free = true;
    for (const host of hosts) free &&= await canListen(port, host);
    if (free) return port;
  }
}
