// CLI 自己的設定檔與會話等級的設定：清單上的一個檔、讀出來的原文與版本、`GET /sessions/{id}/settings` 讀到的（專案裡
// 的設定檔清單、本會話允許的規則）。對應 web/src/agentLaunch.ts 的 AgentFile、AgentFileOpened、SessionSettings、fileApi、
// sessionSettingsApi 的路徑，與 web/src/AgentNative.tsx 的 when（修改時間的寫法）。
import '../api/models.dart' show Json;

String _text(Object? value) => value is String ? value : '';

int? _int(Object? value) => value is num ? value.toInt() : null;

/// CLI 自己的一個設定檔（`GET /agents/{id}/files`、會話設定的 `files`）。[id] 是網址裡用的名稱（settings、memory、
/// local、project…），[label] 是檔名，[path] 是路徑（家目錄底下的寫成 `~/…`），[format] 是 json、toml、markdown、yaml。
class AgentFile {
  const AgentFile({
    required this.id,
    required this.label,
    required this.path,
    this.format = 'json',
    this.note = '',
    this.exists = false,
    this.size,
    this.modified,
  });

  factory AgentFile.fromJson(Json json) => AgentFile(
    id: _text(json['id']),
    label: _text(json['label']),
    path: _text(json['path']),
    format: _text(json['format']),
    note: _text(json['note']),
    exists: json['exists'] == true,
    size: _int(json['size']),
    modified: _int(json['modified']),
  );

  final String id;
  final String label;
  final String path;
  final String format;
  final String note;
  final bool exists;
  final int? size;
  final int? modified;
}

/// 讀出來的原文與版本（還沒有這個檔時是空的，版本是空字串）。
class AgentFileOpened {
  const AgentFileOpened({
    required this.path,
    required this.content,
    required this.etag,
    this.exists = false,
    this.format = '',
  });

  factory AgentFileOpened.fromJson(Json json) => AgentFileOpened(
    path: _text(json['path']),
    content: _text(json['content']),
    etag: _text(json['etag']),
    exists: json['exists'] == true,
    format: _text(json['format']),
  );

  final String path;
  final String content;
  final String etag;
  final bool exists;
  final String format;

  /// 存好之後換上的內容與版本（檔案一定存在了）。
  AgentFileOpened saved(String content, String etag) =>
      AgentFileOpened(path: path, content: content, etag: etag, exists: true, format: format);
}

/// 會話等級的設定（`GET /sessions/{id}/settings`）：只管這個會話與它的專案。[dir] 是會話的專案目錄（家目錄底下的寫成
/// `~/…`），[running] 是 CLI 還在跑（「本会话」的規則只在跑著的程序裡），[granted] 是在 Tap-Code 上選「本会话都允许」交給
/// CLI 的規則，[files] 是專案裡的設定檔（.claude/settings.local.json、CLAUDE.md…）。
class SessionSettings {
  const SessionSettings({
    required this.agent,
    required this.dir,
    this.running = false,
    this.granted = const [],
    this.files = const [],
  });

  factory SessionSettings.fromJson(Json json) => SessionSettings(
    agent: _text(json['agent']),
    dir: _text(json['dir']),
    running: json['running'] == true,
    granted: [
      if (json['granted'] is List)
        for (final item in json['granted'] as List)
          if (item is String) item,
    ],
    files: [
      if (json['files'] is List)
        for (final item in json['files'] as List)
          if (item is Map) AgentFile.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String agent;
  final String dir;
  final bool running;
  final List<String> granted;
  final List<AgentFile> files;
}

/// 會話設定的路徑（`/sessions/{id}/settings`，後面接設定檔的 ID 是那一個檔）。
String sessionSettingsPath(String id, [String? file]) =>
    '/sessions/${Uri.encodeComponent(id)}/settings${file == null ? '' : '/${Uri.encodeComponent(file)}'}';

/// CLI 自己的設定檔的路徑（`/agents/{id}/files/{file}`）。
String agentFilePath(String agent, String file) =>
    '/agents/${Uri.encodeComponent(agent)}/files/${Uri.encodeComponent(file)}';

/// 「10/24 11:30」（照這台裝置的時區）。
String when(int ms) {
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${time.month}/${time.day} ${time.hour}:${time.minute.toString().padLeft(2, '0')}';
}
