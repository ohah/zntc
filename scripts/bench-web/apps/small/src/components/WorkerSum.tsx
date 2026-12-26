import { useEffect, useState } from 'react';

export function WorkerSum() {
  const [sum, setSum] = useState<number>();
  useEffect(() => {
    const worker = new Worker(new URL('../sum.worker.ts', import.meta.url), { type: 'module' });
    worker.onmessage = ({ data }) => setSum(data);
    worker.postMessage(100);
    return () => worker.terminate();
  }, []);
  return <output id='worker'>{sum}</output>;
}
