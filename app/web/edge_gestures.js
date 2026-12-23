// 跟 React 的 edgeSwipe 一樣，在按下邊緣時就擋瀏覽器換頁；等到 touchmove 才擋，Safari 已經接手。
// Flutter 以 PointerEvent 處理後續拖動、捲動與點擊，不補 DOM click，也不在每次移動時攔截。
(() => {
  const edge = 24;
  const native = 'input, textarea, select, a[href], [contenteditable]:not([contenteditable="false"])';
  document.addEventListener('touchstart', (event) => {
    if (event.touches.length !== 1 || !(event.target instanceof Element)) return;
    if (!event.target.closest('flutter-view') || event.target.closest(native)) return;
    // 主畫面模式也保護邊緣；獨立視窗仍可能在已有導覽紀錄時接手返回手勢。
    if (!matchMedia('(pointer: coarse)').matches) return;
    const touch = event.touches[0];
    if (touch.clientX > edge && touch.clientX < innerWidth - edge) return;
    if (event.cancelable) event.preventDefault();
  }, { capture: true, passive: false });
})();
