import { describe, expect, it } from 'vitest';

import { Trie } from './engine';

/** 原本一層一個字的字典樹（codeg 的寫法）：新的寫法每一次找到的都要跟它一樣。 */
class NestedTrie<T> {
  private readonly root: { next?: Map<string, NestedTrie<T>['root']>; value?: T } = {};

  set(key: string, value: T) {
    let node = this.root;
    for (const ch of key) {
      node.next ??= new Map();
      let child = node.next.get(ch);
      if (!child) {
        child = {};
        node.next.set(ch, child);
      }
      node = child;
    }
    node.value = value;
  }

  longest(chars: readonly string[], start: number, limit = chars.length) {
    let node: NestedTrie<T>['root'] | undefined = this.root;
    let best: { end: number; value: T } | null = null;
    for (let i = start; i < limit; i++) {
      node = node.next?.get(chars[i]);
      if (!node) break;
      if (node.value !== undefined) best = { end: i + 1, value: node.value };
    }
    return best;
  }
}

describe('Trie', () => {
  it('找最長的相符詞：中間那幾個字不是詞，也找得到後面更長的', () => {
    const trie = new Trie<string>();
    trie.set('一', 'A');
    trie.set('一二三', 'C');
    expect(trie.longest([...'一二三四'], 0)).toEqual({ end: 3, value: 'C' });
    expect(trie.longest([...'一二四'], 0)).toEqual({ end: 1, value: 'A' });
    expect(trie.longest([...'二三'], 0)).toBeNull();
  });

  it('從 start 開始找，不超過 limit', () => {
    const trie = new Trie<string>();
    trie.set('二三', 'B');
    trie.set('二', 'b');
    const chars = [...'一二三'];
    expect(trie.longest(chars, 1)).toEqual({ end: 3, value: 'B' });
    expect(trie.longest(chars, 1, 2)).toEqual({ end: 2, value: 'b' });
    expect(trie.longest(chars, 3)).toBeNull();
  });

  it('擴充區的字（兩個 UTF-16 單位）算一個字', () => {
    const trie = new Trie<string>();
    trie.set('𠮷野', 'X');
    expect(trie.longest(Array.from('𠮷野家'), 0)).toEqual({ end: 2, value: 'X' });
  });

  it('格子裡不是剛好一個字（空字串、好幾個字）時對不上', () => {
    const trie = new Trie<string>();
    trie.set('一', 'A');
    trie.set('一二三', 'C');
    expect(trie.longest(['一', '二三'], 0)).toEqual({ end: 1, value: 'A' });
    expect(trie.longest(['一二三'], 0)).toBeNull();
    expect(trie.longest(['', '一'], 0)).toBeNull();
  });

  it('同一個詞放兩次，以後放的為準', () => {
    const trie = new Trie<string>();
    trie.set('一二', 'old');
    trie.set('一二', 'new');
    expect(trie.longest([...'一二'], 0)).toEqual({ end: 2, value: 'new' });
  });

  it('隨機的詞與文字：每一次找到的都跟一層一個字的字典樹一樣', () => {
    let seed = 20261109;
    const random = (n: number) => {
      seed = (seed * 1103515245 + 12345) % 2147483648;
      return seed % n;
    };
    const alphabet = ['一', '二', '三', '四', '𠮷', 'a'];
    const word = (max: number) =>
      Array.from({ length: 1 + random(max) }, () => alphabet[random(alphabet.length)]).join('');
    for (let round = 0; round < 200; round++) {
      const flat = new Trie<number>();
      const nested = new NestedTrie<number>();
      for (let k = 0; k < 1 + random(30); k++) {
        const key = word(6);
        flat.set(key, k);
        nested.set(key, k);
      }
      for (let probe = 0; probe < 50; probe++) {
        const chars = Array.from({ length: random(10) }, () =>
          random(12) === 0 ? ['', '一二'][random(2)] : alphabet[random(alphabet.length)],
        );
        const start = random(chars.length + 1);
        const limit = start + random(chars.length - start + 1);
        expect(flat.longest(chars, start, limit)).toEqual(nested.longest(chars, start, limit));
        expect(flat.longest(chars, start)).toEqual(nested.longest(chars, start));
      }
    }
  });
});
