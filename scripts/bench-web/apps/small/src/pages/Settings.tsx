import { useId, useState } from 'react';
import { formatMoney } from '../lib/format';

export default function Settings() {
  const id = useId();
  const [limit, setLimit] = useState(5000);
  return (
    <form id='settings'>
      <label htmlFor={id}>Limit {formatMoney(limit)}</label>
      <input
        id={id}
        type='range'
        max='10000'
        value={limit}
        onChange={(event) => setLimit(Number(event.target.value))}
      />
    </form>
  );
}
