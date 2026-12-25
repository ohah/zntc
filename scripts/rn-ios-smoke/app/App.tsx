import React, { useEffect, useState, type ReactNode } from 'react';
import { Image, Text, View } from 'react-native';

import { onCommand, report } from './control';
import info from './info.json';
import { Label } from './Label';

const scaled = require('./scaled.png');
const only3x = require('./only3x.png');

function Thrower(): ReactNode {
  throw new Error('smoke: thrown while rendering');
}

export default function App() {
  const [count, setCount] = useState(0);
  const [thrown, setThrown] = useState(false);
  const [lazy, setLazy] = useState('');

  useEffect(
    () =>
      onCommand({
        add: () => setCount((n) => n + 1),
        log: () => console.log('smoke: log', { nested: { list: [1, 2] } }),
        lazy: async () => setLazy((await import('./lazy')).message),
        throw: () => setThrown(true),
      }),
    [],
  );
  useEffect(() => report('state', { count, lazy, json: info.message }), [count, lazy]);

  return (
    <View style={{ flex: 1, alignItems: 'center', justifyContent: 'center', gap: 16 }}>
      <Label count={count} />
      <Text>{info.message}</Text>
      <Text>{lazy}</Text>
      {[scaled, only3x].map((source, index) => (
        <Image
          key={index}
          source={source}
          style={{ width: 80, height: 80 }}
          onLoad={({ nativeEvent }) => report('image', { index, width: nativeEvent.source.width })}
          onError={({ nativeEvent }) => report('image', { index, error: nativeEvent.error })}
        />
      ))}
      {thrown && <Thrower />}
    </View>
  );
}
