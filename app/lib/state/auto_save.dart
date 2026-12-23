// 改了就存的狀態：設定檔（ConfigDoc）、多組配置的編輯頁（ProfileSaver）與程式路徑這類單一值（ValueSaver）共用同一種
// 狀態列（ui/agent_pages.dart 的 SaveStatus），平常、保存中、已保存可撤銷、保存失敗可重試四種寫法一致。
import 'dart:async';

import 'package:flutter/foundation.dart';

abstract interface class AutoSave implements Listenable {
  /// 正在保存。
  bool get saving;

  /// 剛存好的時刻（毫秒，狀態列寫「已保存」6 秒）。
  int? get savedAt;

  /// 存不進去或填寫有誤的原因。
  String? get error;

  /// 存不進去時能照同一份再存一次（填寫有誤的不行）。
  bool get canRetry;

  /// 剛存好的那一次能撤銷。
  bool get canUndo;

  Future<bool> retry();

  void undo();
}

/// 一個值改了就存：存好可以撤銷（換回存之前的那一個），存不進去可以照同一個再存一次；正在存時記下最新的那一個，存完
/// 再存。填寫有誤時以 [problem] 寫原因（不存、不重試）。
class ValueSaver<T> extends ChangeNotifier implements AutoSave {
  ValueSaver(this.saved, this._write, {this.onRestore});

  /// 存進去的那一個。
  T saved;

  final Future<void> Function(T value) _write;

  /// 撤銷存好了：畫面換回存之前的那一個。
  final void Function(T value)? onRestore;

  @override
  var saving = false;

  @override
  int? savedAt;

  @override
  String? error;

  ({T value})? _failed;
  ({T value})? _queued;
  ({T before})? _undo;
  var _disposed = false;

  @override
  bool get canRetry => error != null && _failed != null;

  @override
  bool get canUndo => _undo != null && !saving;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void problem(String? text) {
    if (error == text && _failed == null) return;
    error = text;
    _failed = null;
    _notify();
  }

  Future<bool> save(T next, {bool undoing = false}) async {
    if (saving) {
      _queued = (value: next);
      return true;
    }
    final before = saved;
    saving = true;
    error = null;
    _failed = null;
    _notify();
    var ok = false;
    try {
      await _write(next);
      saved = next;
      _undo = undoing ? null : (before: before);
      savedAt = DateTime.now().millisecondsSinceEpoch;
      ok = true;
    } on Object catch (failure) {
      error = '保存失败：$failure';
      _failed = (value: next);
    }
    saving = false;
    _notify();
    final queued = _queued;
    _queued = null;
    // 離開那一頁之後也存完。
    if (queued != null) return save(queued.value);
    return ok;
  }

  @override
  Future<bool> retry() {
    final failed = _failed;
    return failed == null ? Future.value(false) : save(failed.value);
  }

  @override
  void undo() {
    final step = _undo;
    if (step == null || saving) return;
    _undo = null;
    unawaited(
      save(step.before, undoing: true).then((ok) {
        if (ok && !_disposed) onRestore?.call(step.before);
      }),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
