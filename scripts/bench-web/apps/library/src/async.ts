import { invariant } from './shared/invariant';

export interface RetryOptions {
  times?: number;
  delay?: (attempt: number) => number;
}

export async function retry<T>(
  task: () => Promise<T>,
  { times = 3, delay = () => 0 }: RetryOptions = {},
): Promise<T> {
  invariant(times > 0, 'times has to be positive');
  for (let attempt = 1; ; attempt++) {
    try {
      return await task();
    } catch (error) {
      if (attempt >= times) throw error;
      await new Promise((done) => setTimeout(done, delay(attempt)));
    }
  }
}

/** Runs at most `max` tasks at the same time. */
export function limit(max: number) {
  const { queue, next } = createQueue(max);
  return <T>(task: () => Promise<T>): Promise<T> =>
    new Promise((done, fail) => {
      queue.push(() => task().then(done, fail).finally(next));
      next.start();
    });
}

function createQueue(max: number) {
  const queue: (() => void)[] = [];
  let active = 0;
  const start = () => {
    if (active >= max || queue.length === 0) return;
    active++;
    queue.shift()!();
  };
  const next = Object.assign(
    () => {
      active--;
      start();
    },
    { start },
  );
  return { queue, next };
}
