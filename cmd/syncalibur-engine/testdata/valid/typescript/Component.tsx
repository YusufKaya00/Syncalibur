export const Item = ({ n }: { n: number }) => {
  /* it's a list :( */
  return (
    <ul>
      <li>Don't (stop at {n > 1 ? `${n} items` : "one item"}</li>
      <li>1) see https://example.com/a {/* comment } */}</li>
      <br />
    </ul>
  );
};
