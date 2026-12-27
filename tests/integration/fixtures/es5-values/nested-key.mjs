// The key's nested class moves out of the class body with the key.
(async () => {
  const K = class extends null {
    static [
      class Key {
        static toString() {
          return 'x';
        }
      }
    ] = 7;
  };
  console.log(K.x);
})();
