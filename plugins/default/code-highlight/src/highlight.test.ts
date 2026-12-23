import { describe, expect, it } from 'vitest';
import { highlight } from './highlight';

describe('代码高亮', () => {
  it('照語言與別名上色', () => {
    expect(highlight('const a = 1;', 'ts')).toContain('<span class="hljs-keyword">const</span>');
    expect(highlight('fn main() {}', 'rs')).toContain('hljs-');
    expect(highlight('echo "$HOME"', 'sh')).toContain('hljs-string');
    expect(highlight('+ added\n- removed', 'diff')).toContain('hljs-addition');
  });
  it('認不得的語言、太大的程式碼不上色', () => {
    expect(highlight('x', 'brainfuck')).toBeNull();
    expect(highlight('a'.repeat(70_000), 'ts')).toBeNull();
  });
  it('上色後仍然是跳脫過的文字', () => {
    expect(highlight('const s = "<script>";', 'ts')).toContain('&lt;script&gt;');
  });
});
