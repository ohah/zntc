// Talks to the smoke script: reports go out, commands come in.
const server = 'http://localhost:__SMOKE_PORT__';

type Commands = Record<string, () => void>;
let commands: Commands = {};
let polling = false;

export function report(event: string, data: Record<string, unknown> = {}): void {
  const body = JSON.stringify({ event, at: Date.now(), ...data });
  fetch(`${server}/report`, { method: 'POST', body }).catch(() => {});
}

async function poll(): Promise<void> {
  for (;;) {
    try {
      const { command } = await (await fetch(`${server}/command`)).json();
      if (command) commands[command]?.();
    } catch {
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
  }
}

export function onCommand(next: Commands): () => void {
  commands = next;
  if (!polling) {
    polling = true;
    void poll();
  }
  return () => {
    commands = {};
  };
}
