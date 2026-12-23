// 網頁版沒有 Windows 自更新：回傳 macOS 通道的封裝，它在非 macOS 平台一律回不支援。
import 'self_update.dart';

SelfUpdateChannel createWindowsSelfUpdater() => SelfUpdateChannel();
