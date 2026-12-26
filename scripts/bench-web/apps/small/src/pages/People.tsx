const people = ['Ada', 'Grace', 'Linus'];

export default function People() {
  return (
    <ul id='people'>
      {people.map((name) => (
        <li key={name}>{name}</li>
      ))}
    </ul>
  );
}
