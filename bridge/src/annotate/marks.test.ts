import { describe, expect, it } from 'vitest';
import {
  addTap,
  bigEnough,
  boxOf,
  ECHO_MS,
  ECHO_SLOP,
  isTap,
  markLabel,
  movedPress,
  overlaps,
  pathBox,
  pressOf,
  shiftPath,
  simplifyPath,
  TAP_SLOP,
  takeEcho,
  type MarkInfo,
  type PointerPoint,
} from './marks';

const mark = (patch: Partial<MarkInfo>): MarkInfo => ({
  index: 1,
  selector: 'button.primary',
  tag: 'button',
  text: '登录',
  rect: { x: 0, y: 0, width: 10, height: 10 },
  styles: {},
  ...patch,
});

describe('框與筆跡的位置', () => {
  it('兩點之間的框，往哪個方向拖都一樣', () => {
    expect(boxOf(30, 40, 10.4, 20.6)).toEqual({ x: 10, y: 21, width: 20, height: 19 });
  });

  it('筆跡圍起來的框；沒有點時是空的', () => {
    expect(pathBox([10, 50, 30, 20, 25, 80])).toEqual({ x: 10, y: 20, width: 20, height: 60 });
    expect(pathBox([])).toEqual({ x: 0, y: 0, width: 0, height: 0 });
  });

  it('太小的不算（只是點了一下、手抖）', () => {
    expect(bigEnough({ x: 0, y: 0, width: 5, height: 3 })).toBe(false);
    expect(bigEnough({ x: 0, y: 0, width: 2, height: 6 })).toBe(true);
  });

  it('筆跡抽點：太近的不留、最後一點一定留，太多時平均抽到上限', () => {
    expect(simplifyPath([0, 0, 1, 1, 2.4, 0, 10, 0, 11, 1])).toEqual([0, 0, 10, 0, 11, 1]);
    const long = Array.from({ length: 1000 }, (_, at) => [at * 5, 0]).flat();
    const kept = simplifyPath(long, 3, 50);
    expect(kept).toHaveLength(100);
    expect(kept.slice(0, 2)).toEqual([0, 0]);
    expect(kept.slice(-2)).toEqual([4995, 0]);
  });

  it('平移筆跡：x 加 dx、y 加 dy', () => {
    expect(shiftPath([1, 2, 3, 4], 10, 100)).toEqual([11, 102, 13, 104]);
  });

  it('兩個框重不重疊（只碰到邊不算）', () => {
    const a = { x: 0, y: 0, width: 10, height: 10 };
    expect(overlaps(a, { x: 5, y: 5, width: 10, height: 10 })).toBe(true);
    expect(overlaps(a, { x: 10, y: 0, width: 5, height: 5 })).toBe(false);
  });
});

describe('点元素：手指或筆點了一下', () => {
  const pointer = (patch: Partial<PointerPoint>): PointerPoint => ({
    pointerId: 7,
    pointerType: 'touch',
    isPrimary: true,
    button: 0,
    clientX: 100,
    clientY: 200,
    ...patch,
  });

  it('只記觸控與筆的第一根手指、主要按鍵；滑鼠照舊靠 click', () => {
    expect(pressOf(pointer({}))).toEqual({ pointerId: 7, x: 100, y: 200, moved: false });
    expect(pressOf(pointer({ pointerType: 'pen' }))).not.toBeNull();
    expect(pressOf(pointer({ pointerType: 'mouse' }))).toBeNull();
    // 第二根手指（雙指縮放）、筆的側鍵：不算。
    expect(pressOf(pointer({ isPrimary: false }))).toBeNull();
    expect(pressOf(pointer({ pointerType: 'pen', button: 2 }))).toBeNull();
  });

  it('沒移出門檻就放開是點了一下；移出過門檻就不算，移回來也不算', () => {
    const press = pressOf(pointer({}))!;
    expect(isTap(press, pointer({ clientX: 100 + TAP_SLOP, clientY: 200 }))).toBe(true);
    expect(isTap(press, pointer({ clientX: 108, clientY: 207 }))).toBe(false);
    const wandered = movedPress(press, pointer({ clientX: 100, clientY: 260 }));
    expect(wandered.moved).toBe(true);
    expect(isTap(wandered, pointer({}))).toBe(false);
    // 小小的晃動不算移動。
    expect(movedPress(press, pointer({ clientX: 103, clientY: 204 }))).toBe(press);
  });

  it('別的手指移動、放開不算；沒有按下（滑鼠、拖動變成捲動已取消）時不算', () => {
    const press = pressOf(pointer({}))!;
    expect(movedPress(press, pointer({ pointerId: 8, clientX: 400 }))).toBe(press);
    expect(isTap(press, pointer({ pointerId: 8 }))).toBe(false);
    expect(isTap(null, pointer({}))).toBe(false);
  });

  it('點了一下之後瀏覽器合成的 click：時間與位置接近才算，一下只抵一個', () => {
    const taps = addTap([], { x: 100, y: 200, time: 1000 });
    const near = takeEcho(taps, { x: 100 + ECHO_SLOP - 1, y: 200, time: 1300 });
    expect(near).toEqual({ echo: true, rest: [] });
    // 同一下已經抵過：再來的 click 是新的一次點擊，照常標。
    expect(takeEcho(near.rest, { x: 100, y: 200, time: 1310 }).echo).toBe(false);
    // 太遠（別處的點擊）、太晚（已過期，順手丟掉）都不算。
    expect(takeEcho(taps, { x: 300, y: 200, time: 1100 })).toEqual({ echo: false, rest: taps });
    expect(takeEcho(taps, { x: 100, y: 200, time: 1000 + ECHO_MS + 1 })).toEqual({
      echo: false,
      rest: [],
    });
  });

  it('連點兩下：兩個合成的 click 各抵各的，不會標第三次', () => {
    let taps = addTap([], { x: 100, y: 200, time: 1000 });
    taps = addTap(taps, { x: 102, y: 201, time: 1150 });
    const first = takeEcho(taps, { x: 100, y: 200, time: 1200 });
    expect(first.echo).toBe(true);
    const second = takeEcho(first.rest, { x: 102, y: 201, time: 1210 });
    expect(second).toEqual({ echo: true, rest: [] });
  });

  it('等不到 click 的（點標題這類不可點的元素）過期後丟掉，不會越積越多', () => {
    let taps = addTap([], { x: 10, y: 10, time: 0 });
    taps = addTap(taps, { x: 20, y: 20, time: 500 });
    taps = addTap(taps, { x: 30, y: 30, time: 500 + ECHO_MS + 1 });
    expect(taps).toEqual([{ x: 30, y: 30, time: 500 + ECHO_MS + 1 }]);
  });
});

describe('記號寫成一句', () => {
  it('元素寫選擇器與字；框、筆跡寫是什麼、在哪個元素裡、裡面有什麼字', () => {
    expect(markLabel(mark({}))).toBe('button.primary「登录」');
    expect(markLabel(mark({ kind: 'region', selector: 'main', text: '欢迎' }))).toBe(
      '框出的一块，在 main 里，里面有「欢迎」',
    );
    expect(markLabel(mark({ kind: 'draw', selector: '', text: '' }))).toBe('画出的地方');
  });
});
