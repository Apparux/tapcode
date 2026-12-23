// 呼叫後端（/api/v1）。對應網頁端 web/src/connection.ts 的 request()、ApiError：
// 後端回錯誤時訊息用它給的 `error`，沒有就寫「后端请求失败（狀態碼）」；連不上時是 [ApiError.unreachable]。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:http/http.dart' as http;

import '../logic/compat.dart' show CoreCompat;
import '../platform/platform.dart';
import 'transport.dart';

class ApiError implements Exception {
  const ApiError(this.message, this.status, [this.body]);

  /// 連不上（斷線、後端正在重新啟動、逾時）：狀態碼是 0。
  const ApiError.unreachable() : this('无法连接执行内核', 0);

  /// 連線層帶代碼的錯誤（api/transport.dart）：保留代碼與文案，狀態碼是 0。立即阻擋的代碼
  /// （不支援、指紋不符、要登入…）不算暫時的失敗，重試迴圈遇到就停。
  ApiError.transport(TransportError error) : this(error.message, 0, {'code': error.code, 'error': error.message});

  final String message;
  final int status;
  final Object? body;

  /// 暫時的失敗（斷網、逾時、後端重新啟動中、請求太多）：可以等一下再做同一件事。對應 web/src/pairing.ts 的 transient。
  bool get transient =>
      (status == 0 && !blockingCodes.contains(code)) || status == 408 || status == 429 || status >= 500;

  /// 結構化錯誤的代碼（後端回的 `code`，或連線層的代碼）；沒有時是 null。
  String? get code => switch (body) {
    {'code': final String code} => code,
    _ => null,
  };

  @override
  String toString() => message;
}

class Api {
  /// [transport] 是連到那台的方式（api/transport.dart）；沒給是預設實作（原本的全域 http.Client）。
  Api(this.address, [this.token = '', this.base = '/api/v1', ServerTransport? transport])
    : transport = transport ?? ServerTransport.standard;

  /// 整理過的網址（見 address.dart），沒有結尾的斜線。
  final String address;

  /// 訪問憑據；配對時還沒有，是空的。
  final String token;

  /// 路徑的前綴：直接連的是 `/api/v1`；連上的其他伺服器經本機後端轉過去，是 `/api/v1/servers/<那台>/api`
  /// （web/src/serverRoute.ts 的 apiBase，後端見 server/src/servers.rs 的 forward）。
  final String base;

  /// 連到那台的方式：請求都經它送（經本機轉過去的其他伺服器用本機那台的）。
  final ServerTransport transport;

  /// 後端記在「设备与登录」裡的 User-Agent（網頁版是瀏覽器自己的，見 platform/）。
  static String? get userAgent => clientUserAgent;

  /// 一次請求最多等這麼久：手機網路卡住時可能一直不回（網頁端的配對也是 10 秒）。
  static const timeout = Duration(seconds: 10);

  static const _isolateJsonBytes = 512 * 1024;
  static final _utf8Json = utf8.decoder.fuse(json.decoder);

  /// `wait` 是最多等多久（後端要開 CLI 去問的請求比較久，見 pages/session/limit_resets.dart）。
  Future<T> get<T>(String path, {Duration wait = timeout}) => _send<T>('GET', path, null, wait);

  /// 下載二進位的內容（對話裡的圖；網頁端 connection.ts 的 apiBlob）。圖可能不小：多給一點時間。
  Future<Uint8List> bytes(String path) async {
    final request = http.Request('GET', Uri.parse('$address$base$path'))..headers['Accept'] = '*/*';
    if (userAgent != null) request.headers['User-Agent'] = userAgent!;
    if (token.isNotEmpty) request.headers['Authorization'] = 'Bearer $token';
    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await transport.send(request, deadline: const Duration(minutes: 2)).timeout(const Duration(minutes: 1)),
      ).timeout(const Duration(minutes: 1));
    } on TimeoutException {
      throw const ApiError.unreachable();
    } on TransportError catch (error) {
      // 沒有代碼的照原本「无法连接执行内核」；有代碼的保留（見 ApiError.transport）。
      if (error.code.isEmpty) throw const ApiError.unreachable();
      throw ApiError.transport(error);
    } on http.ClientException {
      throw const ApiError.unreachable();
    } catch (error) {
      if (isUnreachable(error)) throw const ApiError.unreachable();
      rethrow;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiError('执行内核请求失败（${response.statusCode}）', response.statusCode);
    }
    return response.bodyBytes;
  }

  Future<T> post<T>(String path, [Object? body, Duration wait = timeout]) =>
      _send<T>('POST', path, body ?? const {}, wait);

  /// 帶上額外標頭的 POST：開了標注的預覽要說明是從哪個來源打開的（`Origin`，後端照它決定標注腳本只跟誰說話，見
  /// server/src/devproxy.rs 的 `origin_of`）。網頁版由瀏覽器自己帶 Origin，不能另外設。
  Future<T> postWith<T>(String path, Object? body, Map<String, String> headers) =>
      _send<T>('POST', path, body ?? const {}, timeout, headers);

  Future<T> put<T>(String path, [Object? body]) => putWithin<T>(path, body, timeout);

  /// 指定最多等多久的 PUT（例如修改單會話上下文上限時，空閒會話可能同步等待 CLI 重連）。
  /// 另開方法而不改 [put] 簽名：測試裡的假 Api 覆寫了 [put]。
  Future<T> putWithin<T>(String path, Object? body, Duration wait) => _send<T>('PUT', path, body ?? const {}, wait);

  Future<T> patch<T>(String path, [Object? body]) => patchWithin<T>(path, body, timeout);

  /// 指定最多等多久的 PATCH（設定「连接方式」的保存要等後端做完 tailnet 探測，見 pages/settings/connection_page.dart）。
  /// 另開一個方法而不在 [patch] 加參數：測試裡有許多假的 Api 覆寫了 [patch]。
  Future<T> patchWithin<T>(String path, Object? body, Duration wait) => _send<T>('PATCH', path, body ?? const {}, wait);

  Future<T> delete<T>(String path) => _send<T>('DELETE', path, null, timeout);

  /// 指定最多等多久的 DELETE（移除項目需結束並清理多個會話，見 pages/sidebar.dart）。
  /// 另開一個方法而不在 [delete] 加參數：測試裡有許多假的 Api 覆寫了 [delete]。
  Future<T> deleteWithin<T>(String path, Duration wait) => _send<T>('DELETE', path, null, wait);

  /// 帶內容的 DELETE（推送訂閱的收件地址放在內容裡，不放網址）。
  Future<T> deleteWith<T>(String path, Object body) => _send<T>('DELETE', path, body);

  /// 上傳一個檔案到會話的專案（`.tap-code/uploads/`，網頁端 connection.ts 的 uploadFile）：傳回相對於專案的路徑。
  Future<String> upload(String session, String name, List<int> bytes, {String? type}) async =>
      (await uploadPaths(session, name, bytes, type: type)).relative;

  /// 同 [upload]，另外傳回絕對路徑（後端回應的 `path`）：工作樹成員讀不到專案根目錄的相對路徑，
  /// 上傳引用寫絕對路徑。舊的後端沒給時是空字串。
  Future<({String path, String relative})> uploadPaths(
    String session,
    String name,
    List<int> bytes, {
    String? type,
  }) async {
    final query = Uri.encodeQueryComponent(name.isEmpty ? 'file' : name);
    final request =
        http.Request('POST', Uri.parse('$address$base/sessions/${Uri.encodeComponent(session)}/uploads?name=$query'))
          ..headers['Content-Type'] = type ?? 'application/octet-stream'
          ..headers['Accept'] = 'application/json'
          ..bodyBytes = bytes;
    if (userAgent != null) request.headers['User-Agent'] = userAgent!;
    if (token.isNotEmpty) request.headers['Authorization'] = 'Bearer $token';
    final http.Response response;
    try {
      // 檔案可能不小：多給一點時間。
      response = await http.Response.fromStream(
        await transport.send(request, deadline: const Duration(minutes: 2)).timeout(const Duration(minutes: 2)),
      );
    } on TimeoutException {
      throw const ApiError.unreachable();
    } on TransportError catch (error) {
      // 沒有代碼的照原本「无法连接执行内核」；有代碼的保留（見 ApiError.transport）。
      if (error.code.isEmpty) throw const ApiError.unreachable();
      throw ApiError.transport(error);
    } on http.ClientException {
      throw const ApiError.unreachable();
    } catch (error) {
      if (isUnreachable(error)) throw const ApiError.unreachable();
      rethrow;
    }
    final responseBytes = response.bodyBytes;
    Object? json;
    if (responseBytes.isNotEmpty) {
      try {
        json = _utf8Json.convert(responseBytes);
      } on FormatException {
        json = null;
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final error = json is Map ? json['error'] : null;
      throw ApiError(
        error is String && error.isNotEmpty
            ? error
            : response.statusCode == 413
            ? '文件太大'
            : '上传失败（${response.statusCode}）',
        response.statusCode,
        json,
      );
    }
    final relative = json is Map ? json['relative'] : null;
    if (relative is! String) throw ApiError('上传失败（${response.statusCode}）', response.statusCode, json);
    final path = json is Map ? json['path'] : null;
    return (path: path is String ? path : '', relative: relative);
  }

  Future<T> _send<T>(
    String method,
    String path, [
    Object? body,
    Duration wait = timeout,
    Map<String, String> extra = const {},
  ]) async {
    final request = http.Request(method, Uri.parse('$address$base$path'))
      ..headers['Content-Type'] = 'application/json'
      ..headers['Accept'] = 'application/json'
      ..headers.addAll(extra);
    if (userAgent != null) request.headers['User-Agent'] = userAgent!;
    if (token.isNotEmpty) request.headers['Authorization'] = 'Bearer $token';
    if (body != null) request.body = jsonEncode(body);
    final http.Response response;
    try {
      response = await http.Response.fromStream(await transport.send(request, deadline: wait * 2).timeout(wait))
          .timeout(wait);
    } on TimeoutException {
      throw const ApiError.unreachable();
    } on TransportError catch (error) {
      // 沒有代碼的照原本「无法连接执行内核」；有代碼的保留（見 ApiError.transport）。
      if (error.code.isEmpty) throw const ApiError.unreachable();
      throw ApiError.transport(error);
    } on http.ClientException {
      throw const ApiError.unreachable();
    } catch (error) {
      if (isUnreachable(error)) throw const ApiError.unreachable();
      rethrow;
    }
    final bytes = response.bodyBytes;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Object? json;
      if (bytes.isNotEmpty) {
        try {
          json = _utf8Json.convert(bytes);
        } on FormatException {
          json = null;
        }
      }
      final error = json is Map ? json['error'] : null;
      throw ApiError(
        error is String && error.isNotEmpty ? error : '执行内核请求失败（${response.statusCode}）',
        response.statusCode,
        json,
      );
    }
    if (response.statusCode == 204 || bytes.isEmpty) return null as T;
    final decoded = !kIsWeb && bytes.length >= _isolateJsonBytes
        ? await compute(_decodeUtf8Json, bytes)
        : _utf8Json.convert(bytes);
    return decoded as T;
  }
}

Object? _decodeUtf8Json(Uint8List bytes) => Api._utf8Json.convert(bytes);

/// 後端的基本資訊（`/info`），只取用得到的欄位。
class Info {
  Info(Map<String, dynamic> json)
    : backendId = json['backendId'] as String? ?? '',
      host = json['host'] as String?,
      name = json['name'] as String?,
      version = json['version'] as String?,
      protocolVersion = json['protocolVersion'] as int?,
      listenAddress = json['listenAddress'] as String?,
      lanAddresses = [
        for (final item in (json['lanAddresses'] as List?) ?? const [])
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ],
      compat = CoreCompat.fromJson(json['compat']),
      capabilities = (json['capabilities'] as Map?)?.cast<String, dynamic>() ?? const {},
      webMode = json['webMode'] as String? ?? (json['web'] is Map ? (json['web'] as Map)['mode'] as String? : null);

  final String backendId;
  final String? host;
  final String? name;
  final String? version;
  final int? protocolVersion;
  final String? listenAddress;
  final List<String> lanAddresses;
  final CoreCompat compat;
  final Map<String, dynamic> capabilities;
  final String? webMode;

  /// 給人看的名稱：那台自己取的，其次是主機名稱。
  String get label => [
    name,
    host,
  ].whereType<String>().map((text) => text.trim()).firstWhere((text) => text.isNotEmpty, orElse: () => '');

  static Future<Info> read(Api api) async => Info(await api.get<Map<String, dynamic>>('/info'));
}
