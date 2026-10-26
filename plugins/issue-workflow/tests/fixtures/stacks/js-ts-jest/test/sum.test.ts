import { sum } from '../src/sum';

describe('sum', () => {
  test('adds', () => {
    expect(sum(1, 2)).toBe(3);
  });
});
