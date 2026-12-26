import orders from './orders.json';
import { formatMoney, Status } from '../lib/format';
import './orders.css';

export default function Orders() {
  const open = orders.filter((order) => order.status === Status.Open);
  return (
    <table id='orders'>
      <tbody>
        {open.map((order) => (
          <tr key={order.id}>
            <td>{order.id}</td>
            <td className='amount'>{formatMoney(order.cents)}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}
