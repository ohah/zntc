import { sumTo } from './lib/sum';

self.onmessage = ({ data }: MessageEvent<number>) => {
  self.postMessage(sumTo(data));
};
