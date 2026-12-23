// 使用標準 DOM 事件測試早期攔截；真正的 Flutter 拖動另在瀏覽器驗收。
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';
const source = readFileSync(new URL('../web/edge_gestures.js', import.meta.url), 'utf8');
function harness({ coarse = true } = {}) {
  const listeners = new Map();
  class Target {
    constructor({ app = true, native = false } = {}) { this.app = app; this.native = native; }
    closest(selector) { return (selector === 'flutter-view' ? this.app : this.native) ? this : null; }
  }
  vm.runInNewContext(source, {
    document: { addEventListener(type, callback, options) { listeners.set(type, { callback, options }); } },
    Element: Target, innerWidth: 390, matchMedia: () => ({ matches: coarse }),
  });
  const point = (x, y = 100, id = 1) => ({ clientX: x, clientY: y, identifier: id });
  function send(type, { x = 2, y = 100, touches, target = new Target(), cancelable = true } = {}) {
    const event = { target, cancelable, defaultPrevented: false, touches: touches ?? [point(x, y)],
      preventDefault() { this.defaultPrevented = true; } };
    listeners.get(type).callback(event);
    return event;
  }
  return { listeners, Target, point, send };
}
test('主畫面模式沒有歷史紀錄時，左右邊緣仍在 touchstart 攔截，中央不攔截', () => {
  const { send, listeners } = harness();
  for (const x of [0, 24, 366, 390]) assert.equal(send('touchstart', { x }).defaultPrevented, true);
  for (const x of [25, 200, 365]) assert.equal(send('touchstart', { x }).defaultPrevented, false);
  assert.equal(listeners.get('touchstart').options.capture, true);
  assert.equal(listeners.get('touchstart').options.passive, false);
});
test('只限制 Flutter 表面，保留輸入框、連結、選單和外部頁面', () => {
  const { send, Target } = harness();
  assert.equal(send('touchstart', { target: new Target({ native: true }) }).defaultPrevented, false);
  assert.equal(send('touchstart', { target: new Target({ app: false }) }).defaultPrevented, false);
  assert.equal(harness({ coarse: false }).send('touchstart').defaultPrevented, false);
  assert.equal(send('touchstart', { cancelable: false }).defaultPrevented, false);
});
test('後續指標序列交給 Flutter，沒有逐次移動攔截或額外合成點擊', () => {
  const { listeners } = harness();
  assert.equal(listeners.size, 1);
  assert.equal(listeners.has('pointerdown'), false);
  assert.equal(listeners.has('touchmove'), false);
  assert.equal(listeners.has('touchend'), false);
});
test('多指觸控不接管', () => {
  const { send, point } = harness();
  assert.equal(send('touchstart', { touches: [point(1), point(2, 100, 2)] }).defaultPrevented, false);
});
