// 穩定的排序：比不出先後的照原本的順序。網頁端用的 JS Array.prototype.sort 是穩定的，Dart 的 List.sort 不保證
// （長的清單用快速排序）；會話欄的順序靠它（同一刻建立的會話照清單原本的順序），搬過來的排序都用這個。

extension StableSort<T> on List<T> {
  /// 照 [compare] 原地排好；比不出先後的照原本的順序（跟 JS 的 sort 一樣）。
  void sortStable(int Function(T a, T b) compare) {
    final indexed = [for (var index = 0; index < length; index++) (index, this[index])];
    indexed.sort((a, b) {
      final order = compare(a.$2, b.$2);
      return order != 0 ? order : a.$1 - b.$1;
    });
    for (var index = 0; index < indexed.length; index++) {
      this[index] = indexed[index].$2;
    }
  }
}
