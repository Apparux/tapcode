// 兩邊共用的 WebSocket 介面：收到的是 String（文字框）或 Uint8List（二進位框）。
import 'dart:typed_data';

abstract class TapSocket {
  /// 收到的每一框；連線結束時結束（出錯也是結束）。
  Stream<Object> get messages;

  /// 送一框：String 是文字框，Uint8List 是二進位框。
  void add(Object data);

  Future<void> close();
}

/// 本機記著的一個小檔案（偏好、重新安裝的記號）：讀寫都是同步的，存不進去就算了（下次再寫）。
abstract class LocalFile {
  /// 沒有這個檔時是 null。
  String? read();
  void write(String text);
}

/// 轉成二進位框要送的資料。
Uint8List asBytes(List<int> data) => data is Uint8List ? data : Uint8List.fromList(data);

/// 會話串流的壓縮（web/src/wire.ts）：登入時說解得開（`deflate: true`），後端之後每一則（太短的照原樣送）都放進同一條
/// raw deflate 串流（每則 sync flush，共用前面的內容當字典），包成二進位：`0x5A`、原本是文字（0）還是二進位（1）、解開後的
/// 長度（4 位元組，大端），接著是壓縮後的內容。一條連線一個，照收到的順序解開。
abstract class Inflater {
  /// 解開一則壓縮的訊框：文字是 String，二進位是 Uint8List。解不開時丟出例外（呼叫的一方斷線重連）。
  Object inflate(Uint8List frame);
}

/// 壓縮過的訊框的開頭。
const packedMark = 0x5a;

/// 切換根伺服器時，等待正在建立與剛卸載的連線完成清理，避免新舊伺服器同時持有輸入權。
class SocketClosures {
  static final _pending = <Future<void>>{};

  static Future<void> track(Future<void> closing) {
    late Future<void> done;
    done = closing.catchError((Object _) {}).whenComplete(() => _pending.remove(done));
    _pending.add(done);
    return done;
  }

  static Future<void> drain() async {
    while (_pending.isNotEmpty) {
      await Future.wait([..._pending]);
    }
  }
}
