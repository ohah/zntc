import React, { useLayoutEffect } from 'react';
import { Text } from 'react-native';

import { report } from './control';

const text = 'first text';

export function Label({ count }: { count: number }) {
  useLayoutEffect(() => {
    report('label', { text, count });
  });
  return (
    <Text style={{ fontSize: 24 }}>
      {text} {count}
    </Text>
  );
}
