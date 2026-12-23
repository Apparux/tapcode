#ifndef RUNNER_DROP_TARGET_H_
#define RUNNER_DROP_TARGET_H_

// 把檔案拖進會話畫面（Dart 那邊見 lib/platform/drop_files.dart，平台通道 `tap-code/drop`）：Flutter 畫面的視窗登記成
// OLE 的拖放目標。拖動中要當下回答收不收（游標的「+」），不能等 Dart：Dart 把會話畫面收得下的範圍與上方的取消區交過來
// （`zones`），這裡照它判斷，同時把位置送過去（`over`）；離開、結束時送 `leave`；在收得下的地方放開時讀好檔案經 `drop`
// 交過去（格式跟貼上的 `read` 一樣，太大的沒有內容）。

#include <windows.h>
#include <ole2.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <functional>
#include <optional>
#include <vector>

#include "clipboard_files.h"

namespace tap_paste {

// 會話畫面收得下的範圍與上方的取消區（Flutter 的邏輯座標；lib/logic/drop_zone.dart 的 DropZones.toMap）。
struct DropZones {
  double x = 0;
  double y = 0;
  double width = 0;
  double height = 0;
  double cancel_x = 0;
  double cancel_y = 0;
  double cancel_width = 0;
  double cancel_height = 0;
};

class DropTarget final : public IDropTarget {
 public:
  using OverHandler = std::function<void(double x, double y)>;
  using LeaveHandler = std::function<void()>;
  using DropHandler =
      std::function<void(double x, double y, std::vector<PastedItem> files)>;

  // 參照計數從 1 開始，由建立的人 Release。
  DropTarget(HWND view, OverHandler over, LeaveHandler leave, DropHandler drop);

  DropTarget(const DropTarget&) = delete;
  DropTarget& operator=(const DropTarget&) = delete;

  // Dart 交來的範圍；null 是沒有會話畫面在收。
  void SetZones(std::optional<DropZones> zones);

  // 視窗要關了：之後的拖放一律不收、不通知（OLE 可能還拿著參照）。
  void Detach();

  // IUnknown
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** object) override;
  ULONG STDMETHODCALLTYPE AddRef() override;
  ULONG STDMETHODCALLTYPE Release() override;

  // IDropTarget
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD keys,
                                      POINTL point, DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragOver(DWORD keys, POINTL point,
                                     DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragLeave() override;
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD keys, POINTL point,
                                 DWORD* effect) override;

 private:
  ~DropTarget() = default;

  enum class Phase { kNone, kAdd, kCancel };

  struct Point {
    double x = 0;
    double y = 0;
  };

  Point Logical(POINTL point) const;
  Phase PhaseAt(Point point) const;
  DWORD Respond(POINTL point, DWORD allowed);

  LONG refs_ = 1;
  HWND view_ = nullptr;
  OverHandler over_;
  LeaveHandler leave_;
  DropHandler drop_;
  std::optional<DropZones> zones_;
  // 拖動檔案總管的檔案時畫出半透明的縮圖；建不起來時照樣收。
  Microsoft::WRL::ComPtr<IDropTargetHelper> helper_;
  // 這一次拖進來的有收得下的東西。
  bool readable_ = false;
  // 上一次送給 Dart 的位置（游標沒動時 OLE 也會定時問，一樣的不再送）。
  bool has_last_ = false;
  Point last_;
};

}  // namespace tap_paste

#endif  // RUNNER_DROP_TARGET_H_
