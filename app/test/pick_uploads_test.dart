// 「+」的上傳（pages/session/session_screen.dart 的 pickUploads）：選圖片時請 iOS 的相簿給相容的格式（HEIC 轉成
// JPEG，CLI 讀不了 HEIC）；上傳文件照原樣。
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/session_screen.dart';

class _Picker extends FilePickerPlatform {
  final calls = <(FileType, DarwinAssetRepresentationMode)>[];

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add((type, darwinOptions.assetRepresentationMode));
    return const [];
  }
}

void main() {
  test('選圖片時要相容的格式（HEIC 轉成 JPEG），上傳文件照原樣', () async {
    final previous = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final picker = _Picker();
    FilePickerPlatform.instance = picker;
    await pickUploads(images: true);
    await pickUploads(images: false);
    expect(picker.calls, [
      (FileType.image, DarwinAssetRepresentationMode.compatible),
      (FileType.any, DarwinAssetRepresentationMode.automatic),
    ]);
  });
}
