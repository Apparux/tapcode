// 一個檔案的差異：展開時才讀，收起再展開不重讀。衝突處理頁與推送確認共用。
import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/diff.dart' show parseUnifiedDiff;
import '../../logic/pool.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../session/diff_view.dart' show DiffView;
import 'parts.dart';

class PoolDiffLoader extends ChangeNotifier {
  PoolDiffLoader(this._read);

  final Future<PoolFileDiff> Function() _read;
  PoolFileDiff? _diff;
  String? _error;
  var _loading = false;
  var _disposed = false;

  /// 第一次展開或讀取失敗後重試；讀到過就不重讀。
  Future<void> load() async {
    if (_loading || _diff != null) return;
    _loading = true;
    if (_error != null) {
      _error = null;
      notifyListeners();
    }
    try {
      _diff = await _read();
    } catch (error) {
      _error = error is ApiError ? error.message : '$error';
    }
    _loading = false;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class PoolDiffBody extends StatelessWidget {
  const PoolDiffBody({super.key, required this.loader, this.legend, required this.same});

  final PoolDiffLoader loader;

  /// 「−」與「＋」各是哪一份內容；刪除與新增一看就懂時不必寫。
  final String? legend;

  /// 內容沒有差異時的說明。
  final String same;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: loader,
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      if (loader._error case final error?) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            FormError(error),
            TapButton(label: '重试', small: true, onPressed: () => unawaited(loader.load())),
          ],
        );
      }
      final diff = loader._diff;
      if (diff == null) {
        return Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 14 * k, color: c.mutedFg),
            Text('正在读取差异…', style: settingsNoteStyle(c)),
          ],
        );
      }
      final hunks = parseUnifiedDiff(diff.text).hunks;
      if (diff.note != null || hunks.isEmpty) return Text(diff.note ?? same, style: settingsNoteStyle(c));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (legend case final legend?) Text(legend, style: settingsNoteStyle(c)),
          DiffView(hunks: hunks, truncated: diff.truncated),
        ],
      );
    },
  );
}
