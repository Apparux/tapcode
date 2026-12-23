#include "drop_target.h"

#include <flutter_windows.h>
#include <shlobj.h>

#include <utility>

namespace tap_paste {
namespace {

// 只複製：回 DROPEFFECT_MOVE 時檔案總管會在放下後刪掉原本的檔案。
DWORD Accepted(DWORD allowed) {
  if ((allowed & DROPEFFECT_COPY) != 0) {
    return DROPEFFECT_COPY;
  }
  if ((allowed & DROPEFFECT_LINK) != 0) {
    return DROPEFFECT_LINK;
  }
  return DROPEFFECT_NONE;
}

}  // namespace

DropTarget::DropTarget(HWND view, OverHandler over, LeaveHandler leave,
                       DropHandler drop)
    : view_(view),
      over_(std::move(over)),
      leave_(std::move(leave)),
      drop_(std::move(drop)) {
  if (FAILED(::CoCreateInstance(CLSID_DragDropHelper, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(helper_.GetAddressOf())))) {
    helper_.Reset();
  }
}

void DropTarget::SetZones(std::optional<DropZones> zones) {
  zones_ = std::move(zones);
}

void DropTarget::Detach() {
  view_ = nullptr;
  over_ = nullptr;
  leave_ = nullptr;
  drop_ = nullptr;
  zones_.reset();
  readable_ = false;
  has_last_ = false;
}

HRESULT DropTarget::QueryInterface(REFIID riid, void** object) {
  if (object == nullptr) {
    return E_POINTER;
  }
  if (IsEqualIID(riid, __uuidof(IUnknown)) ||
      IsEqualIID(riid, __uuidof(IDropTarget))) {
    *object = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }
  *object = nullptr;
  return E_NOINTERFACE;
}

ULONG DropTarget::AddRef() {
  return static_cast<ULONG>(::InterlockedIncrement(&refs_));
}

ULONG DropTarget::Release() {
  const LONG left = ::InterlockedDecrement(&refs_);
  if (left == 0) {
    delete this;
  }
  return static_cast<ULONG>(left);
}

DropTarget::Point DropTarget::Logical(POINTL point) const {
  POINT client{point.x, point.y};
  ::ScreenToClient(view_, &client);
  // Flutter 的邏輯座標 = 實際像素 ÷（DPI ÷ 96），跟引擎算 devicePixelRatio 的方式一樣。
  const UINT dpi = FlutterDesktopGetDpiForHWND(view_);
  const double scale = dpi == 0 ? 1.0 : static_cast<double>(dpi) / 96.0;
  Point result;
  result.x = static_cast<double>(client.x) / scale;
  result.y = static_cast<double>(client.y) / scale;
  return result;
}

DropTarget::Phase DropTarget::PhaseAt(Point point) const {
  if (!zones_) {
    return Phase::kNone;
  }
  const DropZones& zones = *zones_;
  // 跟 lib/logic/drop_zone.dart 的 phaseAt 一樣：會話畫面不含右緣與下緣（Rect.contains），取消區含邊線。
  const bool inside = point.x >= zones.x && point.x < zones.x + zones.width &&
                      point.y >= zones.y && point.y < zones.y + zones.height;
  if (!inside) {
    return Phase::kNone;
  }
  const bool cancel = point.x >= zones.cancel_x &&
                      point.x <= zones.cancel_x + zones.cancel_width &&
                      point.y >= zones.cancel_y &&
                      point.y <= zones.cancel_y + zones.cancel_height;
  return cancel ? Phase::kCancel : Phase::kAdd;
}

DWORD DropTarget::Respond(POINTL point, DWORD allowed) {
  if (!readable_ || view_ == nullptr) {
    return DROPEFFECT_NONE;
  }
  const Point at = Logical(point);
  if (over_ && (!has_last_ || at.x != last_.x || at.y != last_.y)) {
    over_(at.x, at.y);
  }
  has_last_ = true;
  last_ = at;
  if (PhaseAt(at) != Phase::kAdd) {
    return DROPEFFECT_NONE;
  }
  return Accepted(allowed);
}

HRESULT DropTarget::DragEnter(IDataObject* data, DWORD /*keys*/, POINTL point,
                              DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  readable_ = view_ != nullptr && CanReadDataObject(data);
  has_last_ = false;
  *effect = Respond(point, *effect);
  if (helper_ && view_ != nullptr) {
    POINT at{point.x, point.y};
    helper_->DragEnter(view_, data, &at, *effect);
  }
  return S_OK;
}

HRESULT DropTarget::DragOver(DWORD /*keys*/, POINTL point, DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  *effect = Respond(point, *effect);
  if (helper_) {
    POINT at{point.x, point.y};
    helper_->DragOver(&at, *effect);
  }
  return S_OK;
}

HRESULT DropTarget::DragLeave() {
  if (helper_) {
    helper_->DragLeave();
  }
  const bool was_readable = readable_;
  readable_ = false;
  has_last_ = false;
  if (was_readable && leave_) {
    leave_();
  }
  return S_OK;
}

HRESULT DropTarget::Drop(IDataObject* data, DWORD /*keys*/, POINTL point,
                         DWORD* effect) {
  if (effect == nullptr) {
    return E_INVALIDARG;
  }
  const DWORD allowed = *effect;
  const bool readable = readable_ && view_ != nullptr;
  readable_ = false;
  has_last_ = false;
  const Point at = readable ? Logical(point) : Point{};
  const DWORD chosen = Accepted(allowed);
  const bool add =
      readable && PhaseAt(at) == Phase::kAdd && chosen != DROPEFFECT_NONE;
  *effect = add ? chosen : DROPEFFECT_NONE;
  if (helper_) {
    POINT drop_point{point.x, point.y};
    helper_->Drop(data, &drop_point, *effect);
  }
  if (!add) {
    if (readable && leave_) {
      leave_();
    }
    return S_OK;
  }
  // 資料物件只在這次呼叫裡有效（虛擬檔案的內容放開後就拿不到）：在這裡讀完再交給 Dart。
  std::vector<PastedItem> files = ReadDataObject(data);
  if (drop_) {
    drop_(at.x, at.y, std::move(files));
  }
  return S_OK;
}

}  // namespace tap_paste
