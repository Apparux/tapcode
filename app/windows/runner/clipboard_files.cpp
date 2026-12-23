#include "clipboard_files.h"

#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstring>
#include <cwchar>
#include <cwctype>
#include <optional>
#include <utility>

namespace tap_paste {
namespace {

using Microsoft::WRL::ComPtr;

// 剪貼簿與拖放裡圖片原始資料的上限（4K 截圖的 CF_DIB 約 33 MB，轉成 PNG 後才照上傳上限判斷）。
constexpr std::size_t kRawImageLimit = 256 * 1024 * 1024;

constexpr char kReadFailed[] = "无法读取文件";
constexpr char kDropReadFailed[] = "无法读取拖入的文件";

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) {
    return {};
  }
  const int size =
      ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                            nullptr, 0, nullptr, nullptr);
  if (size <= 0) {
    return {};
  }
  std::string utf8(static_cast<std::size_t>(size), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        utf8.data(), size, nullptr, nullptr);
  return utf8;
}

std::string Lower(std::string value) {
  for (auto& ch : value) {
    if (ch >= 'A' && ch <= 'Z') {
      ch = static_cast<char>(ch - 'A' + 'a');
    }
  }
  return value;
}

std::wstring LowerWide(std::wstring value) {
  for (auto& ch : value) {
    ch = static_cast<wchar_t>(std::towlower(ch));
  }
  return value;
}

bool IsSpace(char ch) {
  return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '\f' ||
         ch == '\v';
}

std::string Trim(const std::string& value) {
  std::size_t start = 0;
  std::size_t end = value.size();
  while (start < end && IsSpace(value[start])) {
    ++start;
  }
  while (end > start && IsSpace(value[end - 1])) {
    --end;
  }
  return value.substr(start, end - start);
}

bool StartsWith(const std::string& value, const char* prefix) {
  const std::size_t length = std::strlen(prefix);
  return value.size() >= length && value.compare(0, length, prefix) == 0;
}

// ---- 與 lib/logic/composer.dart 共用的判斷（改規則要一起改） ----

bool HasRtf(const std::vector<std::string>& types) {
  for (const auto& raw : types) {
    const std::string lower = Lower(raw);
    if (lower == "text/rtf" || lower == "application/rtf" ||
        lower.find("rich text") != std::string::npos ||
        lower.find("rtfd") != std::string::npos) {
      return true;
    }
  }
  return false;
}

bool HasUrlType(const std::vector<std::string>& types) {
  for (const auto& raw : types) {
    const std::string lower = Lower(raw);
    if (lower == "uniformresourcelocator" || lower == "uniformresourcelocatorw" ||
        lower == "text/uri-list") {
      return true;
    }
  }
  return false;
}

bool HasRichText(const std::vector<std::string>& types) {
  if (HasRtf(types)) {
    return true;
  }
  for (const auto& raw : types) {
    const std::string lower = Lower(raw);
    if (lower == "html format" || lower == "text/html") {
      return true;
    }
  }
  return false;
}

// 純文字是否只是一個網址（瀏覽器拷貝圖片時連同圖片網址一起放）。
bool IsSingleUrl(const std::string& trimmed) {
  if (trimmed.empty()) {
    return false;
  }
  for (const char ch : trimmed) {
    if (IsSpace(ch)) {
      return false;
    }
  }
  const std::string lower = Lower(trimmed);
  for (const char* scheme : {"http://", "https://"}) {
    if (StartsWith(lower, scheme)) {
      const std::size_t at = std::strlen(scheme);
      return at < lower.size() && lower[at] != '/' && lower[at] != '?' &&
             lower[at] != '#';
    }
  }
  return StartsWith(lower, "data:") || StartsWith(lower, "blob:") ||
         StartsWith(lower, "file:");
}

// 剪貼簿只有圖片（沒有檔案）時要不要讀：照 pastedFiles 的規則，會貼文字的就不讀、不轉碼。
bool ShouldReadImage(const std::vector<std::string>& types,
                     const std::string& text) {
  const std::string trimmed = Trim(text);
  if (trimmed.empty()) {
    return true;
  }
  if (IsSingleUrl(trimmed) && (!HasRtf(types) || HasUrlType(types))) {
    return true;
  }
  return !HasRichText(types);
}

// ---- 檔案 ----

std::wstring BaseName(const std::wstring& path) {
  std::wstring trimmed = path;
  while (trimmed.size() > 1 &&
         (trimmed.back() == L'\\' || trimmed.back() == L'/')) {
    trimmed.pop_back();
  }
  const std::size_t slash = trimmed.find_last_of(L"\\/");
  return slash == std::wstring::npos ? trimmed : trimmed.substr(slash + 1);
}

std::string MimeFor(const std::wstring& name) {
  const std::size_t dot = name.find_last_of(L'.');
  if (dot == std::wstring::npos || dot + 1 >= name.size()) {
    return "application/octet-stream";
  }
  const std::wstring ext = LowerWide(name.substr(dot + 1));
  struct Known {
    const wchar_t* ext;
    const char* mime;
  };
  // 常見的先照表（Windows Server 這類精簡的系統上登錄檔不一定有），其餘問系統登記的類型。
  static const Known kKnown[] = {
      {L"png", "image/png"},        {L"jpg", "image/jpeg"},
      {L"jpeg", "image/jpeg"},      {L"gif", "image/gif"},
      {L"webp", "image/webp"},      {L"bmp", "image/bmp"},
      {L"svg", "image/svg+xml"},    {L"heic", "image/heic"},
      {L"pdf", "application/pdf"},  {L"txt", "text/plain"},
      {L"log", "text/plain"},       {L"md", "text/markdown"},
      {L"csv", "text/csv"},         {L"json", "application/json"},
      {L"html", "text/html"},       {L"htm", "text/html"},
      {L"xml", "application/xml"},  {L"zip", "application/zip"},
      {L"mp4", "video/mp4"},        {L"mov", "video/quicktime"},
      {L"mp3", "audio/mpeg"},       {L"wav", "audio/wav"},
  };
  for (const auto& known : kKnown) {
    if (ext == known.ext) {
      return known.mime;
    }
  }
  const std::wstring key = L"." + ext;
  wchar_t buffer[128] = {};
  DWORD size = static_cast<DWORD>(sizeof(buffer));
  if (::RegGetValueW(HKEY_CLASSES_ROOT, key.c_str(), L"Content Type",
                     RRF_RT_REG_SZ, nullptr, buffer, &size) == ERROR_SUCCESS) {
    const std::string mime = WideToUtf8(std::wstring(buffer));
    if (!mime.empty()) {
      return mime;
    }
  }
  return "application/octet-stream";
}

// 一個本機檔案或資料夾：資料夾標記 directory（頁面提示「不支持上传文件夹」）；超過上限的不讀內容。
PastedItem FileItem(const std::wstring& path, const char* failed) {
  PastedItem item;
  const std::wstring name = BaseName(path);
  item.name = WideToUtf8(name);
  const DWORD attributes = ::GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    item.error = failed;
    return item;
  }
  if ((attributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    item.directory = true;
    return item;
  }
  item.type = MimeFor(name);
  HANDLE file = ::CreateFileW(
      path.c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    item.error = failed;
    return item;
  }
  LARGE_INTEGER size{};
  if (!::GetFileSizeEx(file, &size) || size.QuadPart < 0) {
    ::CloseHandle(file);
    item.error = failed;
    return item;
  }
  if (static_cast<unsigned long long>(size.QuadPart) > kUploadLimit) {
    ::CloseHandle(file);
    return item;
  }
  item.data.resize(static_cast<std::size_t>(size.QuadPart));
  std::size_t done = 0;
  while (done < item.data.size()) {
    const DWORD want = static_cast<DWORD>(
        std::min<std::size_t>(item.data.size() - done, std::size_t{1} << 20));
    DWORD read = 0;
    if (!::ReadFile(file, item.data.data() + done, want, &read, nullptr) ||
        read == 0) {
      break;
    }
    done += read;
  }
  ::CloseHandle(file);
  if (done != item.data.size()) {
    item.data.clear();
    item.error = failed;
    return item;
  }
  item.has_data = true;
  return item;
}

std::vector<std::wstring> HdropPaths(HDROP drop) {
  std::vector<std::wstring> paths;
  const UINT count = ::DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count; ++i) {
    const UINT length = ::DragQueryFileW(drop, i, nullptr, 0);
    if (length == 0) {
      continue;
    }
    std::wstring path(static_cast<std::size_t>(length) + 1, L'\0');
    const UINT copied = ::DragQueryFileW(drop, i, path.data(), length + 1);
    path.resize(copied);
    if (!path.empty()) {
      paths.push_back(std::move(path));
    }
  }
  return paths;
}

// ---- 位元組 ----

std::vector<uint8_t> GlobalBytes(HGLOBAL handle, std::size_t limit) {
  std::vector<uint8_t> bytes;
  if (handle == nullptr) {
    return bytes;
  }
  const SIZE_T size = ::GlobalSize(handle);
  const void* locked = ::GlobalLock(handle);
  if (locked == nullptr) {
    return bytes;
  }
  const auto* begin = static_cast<const uint8_t*>(locked);
  bytes.assign(begin, begin + std::min<std::size_t>(size, limit));
  ::GlobalUnlock(handle);
  return bytes;
}

struct StreamData {
  std::vector<uint8_t> bytes;
  bool ok = false;
  bool too_large = false;
};

// 從頭讀到尾；超過 [limit] 時停下、不留內容。
StreamData ReadStream(IStream* stream, std::size_t limit) {
  StreamData result;
  if (stream == nullptr) {
    return result;
  }
  // 只能往後讀的串流不能回到開頭：照現在的位置讀。
  LARGE_INTEGER start{};
  stream->Seek(start, STREAM_SEEK_SET, nullptr);
  std::vector<uint8_t> buffer(64 * 1024);
  for (;;) {
    ULONG read = 0;
    const HRESULT hr =
        stream->Read(buffer.data(), static_cast<ULONG>(buffer.size()), &read);
    if (FAILED(hr)) {
      result.bytes.clear();
      return result;
    }
    if (read > 0) {
      if (result.bytes.size() + read > limit) {
        result.bytes.clear();
        result.ok = true;
        result.too_large = true;
        return result;
      }
      result.bytes.insert(result.bytes.end(), buffer.begin(),
                          buffer.begin() + read);
    }
    if (hr == S_FALSE || read == 0) {
      break;
    }
  }
  result.ok = true;
  return result;
}

StreamData MediumBytes(const STGMEDIUM& medium, std::size_t limit) {
  StreamData result;
  if (medium.tymed == static_cast<DWORD>(TYMED_HGLOBAL) &&
      medium.hGlobal != nullptr) {
    result.bytes = GlobalBytes(medium.hGlobal, limit + 1);
    result.ok = true;
    if (result.bytes.size() > limit) {
      result.bytes.clear();
      result.too_large = true;
    }
    return result;
  }
  if (medium.tymed == static_cast<DWORD>(TYMED_ISTREAM)) {
    return ReadStream(medium.pstm, limit);
  }
  return result;
}

// ---- 圖片 ----

// 剪貼簿的 HGLOBAL 可能比實際內容大（配置的粒度）：PNG 截到 IEND 那一段為止，免得上傳尾端多出的位元組。
std::vector<uint8_t> TrimPng(std::vector<uint8_t> png) {
  static const uint8_t kSignature[8] = {0x89, 0x50, 0x4e, 0x47,
                                        0x0d, 0x0a, 0x1a, 0x0a};
  if (png.size() < 8 || std::memcmp(png.data(), kSignature, 8) != 0) {
    return png;
  }
  std::size_t at = 8;
  while (at + 12 <= png.size()) {
    const std::size_t length = (std::size_t{png[at]} << 24) |
                               (std::size_t{png[at + 1]} << 16) |
                               (std::size_t{png[at + 2]} << 8) |
                               std::size_t{png[at + 3]};
    if (length > png.size()) {
      return png;
    }
    const std::size_t end = at + 12 + length;
    if (end > png.size()) {
      return png;
    }
    if (std::memcmp(png.data() + at + 4, "IEND", 4) == 0) {
      png.resize(end);
      return png;
    }
    at = end;
  }
  return png;
}

// 用 WIC 把一份 BMP 檔解開、存成 PNG（32 位元 BGRA：沒有透明度的補成不透明）。
std::vector<uint8_t> BmpToPng(const std::vector<uint8_t>& bmp) {
  ComPtr<IWICImagingFactory> factory;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(factory.GetAddressOf())))) {
    return {};
  }
  ComPtr<IWICStream> input;
  if (FAILED(factory->CreateStream(input.GetAddressOf())) ||
      FAILED(input->InitializeFromMemory(const_cast<BYTE*>(bmp.data()),
                                         static_cast<DWORD>(bmp.size())))) {
    return {};
  }
  ComPtr<IWICBitmapDecoder> decoder;
  if (FAILED(factory->CreateDecoderFromStream(input.Get(), nullptr,
                                              WICDecodeMetadataCacheOnDemand,
                                              decoder.GetAddressOf()))) {
    return {};
  }
  ComPtr<IWICBitmapFrameDecode> frame;
  if (FAILED(decoder->GetFrame(0, frame.GetAddressOf()))) {
    return {};
  }
  UINT width = 0;
  UINT height = 0;
  if (FAILED(frame->GetSize(&width, &height)) || width == 0 || height == 0) {
    return {};
  }
  ComPtr<IStream> output;
  if (FAILED(::CreateStreamOnHGlobal(nullptr, TRUE, output.GetAddressOf()))) {
    return {};
  }
  ComPtr<IWICBitmapEncoder> encoder;
  if (FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr,
                                    encoder.GetAddressOf())) ||
      FAILED(encoder->Initialize(output.Get(), WICBitmapEncoderNoCache))) {
    return {};
  }
  ComPtr<IWICBitmapFrameEncode> target;
  ComPtr<IPropertyBag2> options;
  if (FAILED(encoder->CreateNewFrame(target.GetAddressOf(),
                                     options.GetAddressOf())) ||
      FAILED(target->Initialize(options.Get())) ||
      FAILED(target->SetSize(width, height))) {
    return {};
  }
  // 編碼器不支援時會改成最接近的格式：照它改過的轉。
  WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
  if (FAILED(target->SetPixelFormat(&format))) {
    return {};
  }
  ComPtr<IWICFormatConverter> converter;
  if (FAILED(factory->CreateFormatConverter(converter.GetAddressOf())) ||
      FAILED(converter->Initialize(frame.Get(), format, WICBitmapDitherTypeNone,
                                   nullptr, 0.0, WICBitmapPaletteTypeCustom))) {
    return {};
  }
  if (FAILED(target->WriteSource(converter.Get(), nullptr)) ||
      FAILED(target->Commit()) || FAILED(encoder->Commit())) {
    return {};
  }
  StreamData png = ReadStream(output.Get(), kRawImageLimit);
  return png.ok && !png.too_large ? std::move(png.bytes) : std::vector<uint8_t>{};
}

// CF_DIB／CF_DIBV5（BITMAPINFOHEADER 起頭、沒有檔頭）補上 BITMAPFILEHEADER 變成 BMP 檔，再轉成 PNG。
std::vector<uint8_t> DibToPng(const std::vector<uint8_t>& dib) {
  if (dib.size() < sizeof(BITMAPINFOHEADER)) {
    return {};
  }
  BITMAPINFOHEADER header{};
  std::memcpy(&header, dib.data(), sizeof(header));
  if (header.biSize < sizeof(BITMAPINFOHEADER) || header.biSize > dib.size()) {
    return {};
  }
  std::size_t offset = header.biSize;
  // 只有 BITMAPINFOHEADER 時，BI_BITFIELDS 的三個遮罩接在表頭後面（V4、V5 的表頭裡已經有）。
  if (header.biSize == sizeof(BITMAPINFOHEADER) &&
      header.biCompression == static_cast<DWORD>(BI_BITFIELDS)) {
    offset += 3 * sizeof(DWORD);
  }
  std::size_t colors = header.biClrUsed;
  if (colors == 0 && header.biBitCount > 0 && header.biBitCount <= 8) {
    colors = std::size_t{1} << header.biBitCount;
  }
  offset += colors * sizeof(RGBQUAD);
  if (offset > dib.size()) {
    return {};
  }
  BITMAPFILEHEADER file{};
  file.bfType = 0x4D42;  // "BM"
  file.bfSize = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + dib.size());
  file.bfOffBits = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + offset);
  std::vector<uint8_t> bmp(sizeof(BITMAPFILEHEADER) + dib.size());
  std::memcpy(bmp.data(), &file, sizeof(file));
  std::memcpy(bmp.data() + sizeof(file), dib.data(), dib.size());
  return BmpToPng(bmp);
}

// 截圖、拷貝的圖片：名稱跟 macOS 一樣是 image.png；轉好的 PNG 超過上傳上限時不帶內容。
PastedItem ImageItem(std::vector<uint8_t> png) {
  PastedItem item;
  item.name = "image.png";
  item.type = "image/png";
  if (png.size() <= kUploadLimit) {
    item.data = std::move(png);
    item.has_data = true;
  }
  return item;
}

UINT PngFormat() {
  static const UINT format = ::RegisterClipboardFormatW(L"PNG");
  return format;
}

UINT DescriptorFormat() {
  static const UINT format = ::RegisterClipboardFormatW(L"FileGroupDescriptorW");
  return format;
}

UINT ContentsFormat() {
  static const UINT format = ::RegisterClipboardFormatW(L"FileContents");
  return format;
}

// ---- 剪貼簿 ----

// 別的程式可能剛好拿著剪貼簿（剛拷貝完的那一刻）：重試幾次。
class ClipboardLock {
 public:
  explicit ClipboardLock(HWND owner) {
    for (int attempt = 0; attempt < 10; ++attempt) {
      if (::OpenClipboard(owner)) {
        open_ = true;
        return;
      }
      ::Sleep(10);
    }
  }
  ~ClipboardLock() {
    if (open_) {
      ::CloseClipboard();
    }
  }
  ClipboardLock(const ClipboardLock&) = delete;
  ClipboardLock& operator=(const ClipboardLock&) = delete;

  bool open() const { return open_; }

 private:
  bool open_ = false;
};

// 剪貼簿的格式名稱：系統的寫 CF_ 開頭的常數名，程式登記的寫登記的名稱（HTML Format、Rich Text Format、PNG…）。
std::string FormatName(UINT format) {
  switch (format) {
    case CF_TEXT:
      return "CF_TEXT";
    case CF_BITMAP:
      return "CF_BITMAP";
    case CF_METAFILEPICT:
      return "CF_METAFILEPICT";
    case CF_OEMTEXT:
      return "CF_OEMTEXT";
    case CF_DIB:
      return "CF_DIB";
    case CF_UNICODETEXT:
      return "CF_UNICODETEXT";
    case CF_ENHMETAFILE:
      return "CF_ENHMETAFILE";
    case CF_HDROP:
      return "CF_HDROP";
    case CF_LOCALE:
      return "CF_LOCALE";
    case CF_DIBV5:
      return "CF_DIBV5";
    default:
      break;
  }
  wchar_t name[256] = {};
  const int length = ::GetClipboardFormatNameW(format, name, 256);
  if (length > 0) {
    return WideToUtf8(std::wstring(name, static_cast<std::size_t>(length)));
  }
  return "CF_" + std::to_string(format);
}

std::string ClipboardText() {
  HANDLE handle = ::GetClipboardData(CF_UNICODETEXT);
  if (handle == nullptr) {
    return {};
  }
  const auto* text = static_cast<const wchar_t*>(::GlobalLock(handle));
  if (text == nullptr) {
    return {};
  }
  // 不假設結尾一定有 NUL：最多讀到配置的大小。
  const std::size_t max_chars = ::GlobalSize(handle) / sizeof(wchar_t);
  std::size_t length = 0;
  while (length < max_chars && text[length] != L'\0') {
    ++length;
  }
  std::wstring wide(text, length);
  ::GlobalUnlock(handle);
  return WideToUtf8(wide);
}

// ---- 拖放的資料物件 ----

FORMATETC Format(UINT format, DWORD tymed, LONG index = -1) {
  FORMATETC result{};
  result.cfFormat = static_cast<CLIPFORMAT>(format);
  result.ptd = nullptr;
  result.dwAspect = DVASPECT_CONTENT;
  result.lindex = index;
  result.tymed = tymed;
  return result;
}

bool Offers(IDataObject* data, UINT format, DWORD tymed) {
  if (format == 0) {
    return false;
  }
  FORMATETC query = Format(format, tymed);
  return data->QueryGetData(&query) == S_OK;
}

constexpr DWORD kGlobalOrStream =
    static_cast<DWORD>(TYMED_HGLOBAL) | static_cast<DWORD>(TYMED_ISTREAM);

// 虛擬檔案（瀏覽器拖出來的圖片、Outlook 的附件）：清單在 FileGroupDescriptorW，第 i 個的內容在 lindex = i 的 FileContents。
std::vector<PastedItem> ReadVirtualFiles(IDataObject* data) {
  std::vector<PastedItem> items;
  const UINT descriptor_format = DescriptorFormat();
  const UINT contents_format = ContentsFormat();
  if (descriptor_format == 0 || contents_format == 0) {
    return items;
  }
  FORMATETC format =
      Format(descriptor_format, static_cast<DWORD>(TYMED_HGLOBAL));
  STGMEDIUM medium{};
  if (FAILED(data->GetData(&format, &medium))) {
    return items;
  }
  std::vector<FILEDESCRIPTORW> descriptors;
  if (medium.tymed == static_cast<DWORD>(TYMED_HGLOBAL) &&
      medium.hGlobal != nullptr) {
    const SIZE_T size = ::GlobalSize(medium.hGlobal);
    const auto* group =
        static_cast<const FILEGROUPDESCRIPTORW*>(::GlobalLock(medium.hGlobal));
    if (group != nullptr) {
      const std::size_t head = offsetof(FILEGROUPDESCRIPTORW, fgd);
      if (size >= head) {
        const std::size_t room = (size - head) / sizeof(FILEDESCRIPTORW);
        const std::size_t count =
            std::min<std::size_t>(group->cItems, room);
        for (std::size_t i = 0; i < count; ++i) {
          descriptors.push_back(group->fgd[i]);
        }
      }
      ::GlobalUnlock(medium.hGlobal);
    }
  }
  ::ReleaseStgMedium(&medium);

  for (std::size_t i = 0; i < descriptors.size(); ++i) {
    const FILEDESCRIPTORW& descriptor = descriptors[i];
    const std::wstring name(descriptor.cFileName,
                            ::wcsnlen(descriptor.cFileName, MAX_PATH));
    // 拖的是資料夾時清單裡也有它底下的檔案（名稱帶著上層的路徑）：只收最上層的項目。
    if (name.empty() || name.find_first_of(L"\\/") != std::wstring::npos) {
      continue;
    }
    PastedItem item;
    item.name = WideToUtf8(name);
    const bool has_attributes = (descriptor.dwFlags & FD_ATTRIBUTES) != 0;
    if (has_attributes &&
        (descriptor.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      item.directory = true;
      items.push_back(std::move(item));
      continue;
    }
    item.type = MimeFor(name);
    const bool sized = (descriptor.dwFlags & FD_FILESIZE) != 0;
    const unsigned long long declared =
        (static_cast<unsigned long long>(descriptor.nFileSizeHigh) << 32) |
        descriptor.nFileSizeLow;
    if (sized && declared > kUploadLimit) {
      items.push_back(std::move(item));
      continue;
    }
    FORMATETC contents =
        Format(contents_format, kGlobalOrStream, static_cast<LONG>(i));
    STGMEDIUM content{};
    if (FAILED(data->GetData(&contents, &content))) {
      item.error = kDropReadFailed;
      items.push_back(std::move(item));
      continue;
    }
    StreamData bytes = MediumBytes(content, kUploadLimit);
    ::ReleaseStgMedium(&content);
    if (!bytes.ok) {
      item.error = kDropReadFailed;
    } else if (!bytes.too_large) {
      // HGLOBAL 可能比檔案大：有寫大小時截到那裡。
      if (sized && bytes.bytes.size() > declared) {
        bytes.bytes.resize(static_cast<std::size_t>(declared));
      }
      item.data = std::move(bytes.bytes);
      item.has_data = true;
    }
    items.push_back(std::move(item));
  }
  return items;
}

std::optional<PastedItem> ReadDataObjectImage(IDataObject* data) {
  const UINT png = PngFormat();
  if (png != 0) {
    FORMATETC format = Format(png, kGlobalOrStream);
    STGMEDIUM medium{};
    if (SUCCEEDED(data->GetData(&format, &medium))) {
      StreamData bytes = MediumBytes(medium, kRawImageLimit);
      ::ReleaseStgMedium(&medium);
      if (bytes.ok && !bytes.too_large && !bytes.bytes.empty()) {
        return ImageItem(TrimPng(std::move(bytes.bytes)));
      }
    }
  }
  const UINT dibs[] = {CF_DIB, CF_DIBV5};
  for (const UINT dib : dibs) {
    FORMATETC format = Format(dib, static_cast<DWORD>(TYMED_HGLOBAL));
    STGMEDIUM medium{};
    if (FAILED(data->GetData(&format, &medium))) {
      continue;
    }
    StreamData bytes = MediumBytes(medium, kRawImageLimit);
    ::ReleaseStgMedium(&medium);
    if (!bytes.ok || bytes.too_large) {
      continue;
    }
    std::vector<uint8_t> encoded = DibToPng(bytes.bytes);
    if (!encoded.empty()) {
      return ImageItem(std::move(encoded));
    }
  }
  return std::nullopt;
}

}  // namespace

ClipboardContent ReadClipboard(HWND owner) {
  ClipboardContent content;
  std::vector<std::wstring> paths;
  std::vector<uint8_t> png;
  std::vector<uint8_t> dib;
  {
    // 只在拿著剪貼簿時取出路徑與圖片的原始資料；讀檔與轉碼在放開之後做，不讓別的程式等。
    ClipboardLock lock(owner);
    if (!lock.open()) {
      return content;
    }
    for (UINT format = ::EnumClipboardFormats(0); format != 0;
         format = ::EnumClipboardFormats(format)) {
      content.types.push_back(FormatName(format));
    }
    content.text = ClipboardText();
    if (::IsClipboardFormatAvailable(CF_HDROP)) {
      HANDLE handle = ::GetClipboardData(CF_HDROP);
      if (handle != nullptr) {
        paths = HdropPaths(static_cast<HDROP>(handle));
      }
    }
    if (paths.empty() && ShouldReadImage(content.types, content.text)) {
      const UINT png_format = PngFormat();
      if (png_format != 0 && ::IsClipboardFormatAvailable(png_format)) {
        png = GlobalBytes(::GetClipboardData(png_format), kRawImageLimit);
      }
      if (png.empty()) {
        // CF_DIB 優先：一般程式放的 32 位元 CF_DIB 第四個位元組多半不是透明度，照 CF_DIB 讀（當成不透明）才不會整張變透明。
        const UINT formats[] = {CF_DIB, CF_DIBV5};
        for (const UINT format : formats) {
          if (::IsClipboardFormatAvailable(format)) {
            dib = GlobalBytes(::GetClipboardData(format), kRawImageLimit);
            if (!dib.empty()) {
              break;
            }
          }
        }
      }
    }
  }
  if (!paths.empty()) {
    for (const auto& path : paths) {
      content.files.push_back(FileItem(path, kReadFailed));
    }
    return content;
  }
  if (!png.empty()) {
    content.files.push_back(ImageItem(TrimPng(std::move(png))));
  } else if (!dib.empty()) {
    std::vector<uint8_t> encoded = DibToPng(dib);
    if (!encoded.empty()) {
      content.files.push_back(ImageItem(std::move(encoded)));
    }
  }
  return content;
}

bool CanReadDataObject(IDataObject* data) {
  if (data == nullptr) {
    return false;
  }
  const DWORD global = static_cast<DWORD>(TYMED_HGLOBAL);
  return Offers(data, CF_HDROP, global) ||
         Offers(data, DescriptorFormat(), global) ||
         Offers(data, PngFormat(), kGlobalOrStream) ||
         Offers(data, CF_DIB, global) || Offers(data, CF_DIBV5, global);
}

std::vector<PastedItem> ReadDataObject(IDataObject* data) {
  std::vector<PastedItem> items;
  if (data == nullptr) {
    return items;
  }
  // 1. 檔案總管與大多數程式：本機路徑。
  FORMATETC format = Format(CF_HDROP, static_cast<DWORD>(TYMED_HGLOBAL));
  STGMEDIUM medium{};
  if (SUCCEEDED(data->GetData(&format, &medium))) {
    std::vector<std::wstring> paths;
    if (medium.tymed == static_cast<DWORD>(TYMED_HGLOBAL) &&
        medium.hGlobal != nullptr) {
      paths = HdropPaths(static_cast<HDROP>(medium.hGlobal));
    }
    ::ReleaseStgMedium(&medium);
    if (!paths.empty()) {
      for (const auto& path : paths) {
        items.push_back(FileItem(path, kDropReadFailed));
      }
      return items;
    }
  }
  // 2. 只給內容的虛擬檔案。
  items = ReadVirtualFiles(data);
  if (!items.empty()) {
    return items;
  }
  // 3. 只有圖片資料。
  if (auto image = ReadDataObjectImage(data)) {
    items.push_back(std::move(*image));
  }
  return items;
}

}  // namespace tap_paste
