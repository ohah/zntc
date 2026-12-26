import { lazy, Suspense, useEffect, useState } from 'react';
import { Counter } from './components/Counter';
import { WorkerSum } from './components/WorkerSum';
import logo from './images/logo.svg';
import photo from './images/photo.png';
import menu from './menu.json';

const pages: Record<string, ReturnType<typeof lazy>> = {
  orders: lazy(() => import('./pages/Orders')),
  people: lazy(() => import('./pages/People')),
  settings: lazy(() => import('./pages/Settings')),
};

const current = () => location.hash.slice(2);

export function App() {
  const [page, setPage] = useState(current);
  useEffect(() => {
    const update = () => setPage(current());
    addEventListener('hashchange', update);
    return () => removeEventListener('hashchange', update);
  }, []);
  const Page = pages[page];
  return (
    <div className='shell'>
      <header>
        <img src={logo} alt='logo' width='32' />
        <h1 id='title'>Bench title</h1>
        <nav>
          {menu.items.map(({ id, label }) => (
            <a key={id} href={'#/' + id}>
              {label}
            </a>
          ))}
        </nav>
      </header>
      <main>
        {Page ? (
          <Suspense fallback={<p>loading</p>}>
            <Page />
          </Suspense>
        ) : (
          <section id='home'>
            <img src={photo} alt='photo' />
            <Counter />
            <WorkerSum />
          </section>
        )}
      </main>
    </div>
  );
}
