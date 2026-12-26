import { useState } from 'react';
import styles from './Counter.module.css';

export function Counter() {
  const [count, setCount] = useState(0);
  return (
    <button id='counter' className={styles.button} onClick={() => setCount(count + 1)}>
      count {count}
    </button>
  );
}
