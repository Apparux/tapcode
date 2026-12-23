// 用戶端發佈附件的簽章公鑰（與 app/signing/client-update-pubkeys.txt 一致，由 test/logic/sshsig_test.dart 核對）。
// macOS 由 app/macos/scripts/gen-update-pubkeys.sh 產生 Swift 常數；Windows 版在 Dart 端驗簽，讀這一份。
// 輪替金鑰時同時保留新舊兩把（最多兩把），改 txt 後同步這裡；只放類型與金鑰，不放註解。
const clientUpdatePublicKeys = <String>[
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBRVkO3IdeKUC0XS0R0rWi54V2OQLzJVNWImRhmqReyU',
];

/// Windows 發佈附件的簽章命名空間（scripts/sign-client-artifact.sh --platform windows）。
const windowsUpdateNamespace = 'tap-code-update-windows';
