// 網頁版沒有 dart:io：Windows 本機執行內核的替身，永遠不會被呼叫（LocalService.supported 在網頁版是 false）。
import '../logic/local_service_windows.dart';

WindowsLocalBackend createWindowsLocalBackend({
  required String releaseRepo,
  required Future<String?> Function() loginRecord,
  String name = windowsLocalInstance,
  String? testListen,
}) => throw UnsupportedError('网页版不能管理本机执行内核');

String? windowsTestEnvironment(String key) => null;
