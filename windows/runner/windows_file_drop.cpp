#include "windows_file_drop.h"

#include <ole2.h>
#include <shlobj.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstring>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

namespace {

constexpr char kChannel[] = "app.tevelum/windows_file_drop";
constexpr char kFilesDropped[] = "filesDropped";
constexpr size_t kMaxPaths = 1024;
constexpr size_t kMaxPathLength = 32767;
constexpr size_t kMaxUtf8Bytes = 1024 * 1024;
// Allow for UTF-16, terminators and allocation padding in the source medium.
constexpr size_t kMaxDropBytes = 3 * 1024 * 1024;

FORMATETC FileDropFormat() noexcept {
  return {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
}

bool IsDrivePath(std::wstring_view path) noexcept {
  return path.size() >= 3 &&
         ((path[0] >= L'A' && path[0] <= L'Z') ||
          (path[0] >= L'a' && path[0] <= L'z')) &&
         path[1] == L':' && path[2] == L'\\';
}

bool IsUncPath(std::wstring_view path) noexcept {
  const size_t separator = path.find(L'\\');
  if (separator == std::wstring_view::npos || separator == 0) {
    return false;
  }
  const auto server = path.substr(0, separator);
  const auto share = path.substr(separator + 1);
  return server != L"." && server != L".." && server != L"?" &&
         !share.empty() && share.front() != L'\\';
}

bool IsAbsolutePath(std::wstring_view path) noexcept {
  if (IsDrivePath(path)) {
    return true;
  }
  if (path.rfind(L"\\\\?\\", 0) == 0) {
    path.remove_prefix(4);
    return IsDrivePath(path) ||
           (path.rfind(L"UNC\\", 0) == 0 && IsUncPath(path.substr(4)));
  }
  return path.rfind(L"\\\\", 0) == 0 && IsUncPath(path.substr(2));
}

std::optional<std::string> EncodePath(std::wstring_view path,
                                      size_t remaining_bytes) {
  if (path.size() > kMaxPathLength || !IsAbsolutePath(path) ||
      path.find(L'/') != std::wstring_view::npos) {
    return std::nullopt;
  }
  for (const wchar_t character : path) {
    if (character < L' ') {
      return std::nullopt;
    }
  }
  const int length = static_cast<int>(path.size());
  const int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
                                        path.data(), length, nullptr, 0,
                                        nullptr, nullptr);
  if (bytes <= 0 || static_cast<size_t>(bytes) > remaining_bytes) {
    return std::nullopt;
  }
  std::string utf8(static_cast<size_t>(bytes), '\0');
  if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path.data(), length,
                          utf8.data(), bytes, nullptr, nullptr) != bytes) {
    return std::nullopt;
  }
  return utf8;
}

std::optional<flutter::EncodableList> ParseFileDrop(HGLOBAL memory) {
  const size_t size = GlobalSize(memory);
  if (size < sizeof(DROPFILES) || size > kMaxDropBytes) {
    return std::nullopt;
  }
  const auto* data = static_cast<const char*>(GlobalLock(memory));
  if (!data) {
    return std::nullopt;
  }
  const auto unlock = [memory](const char*) { GlobalUnlock(memory); };
  const std::unique_ptr<const char, decltype(unlock)> locked(data, unlock);

  DROPFILES header{};
  std::memcpy(&header, data, sizeof(header));
  if (!header.fWide || header.pFiles < sizeof(header) ||
      header.pFiles >= size || header.pFiles % sizeof(wchar_t) != 0) {
    return std::nullopt;
  }
  const size_t unit_count = (size - header.pFiles) / sizeof(wchar_t);
  std::wstring storage(unit_count, L'\0');
  std::memcpy(storage.data(), data + header.pFiles,
              unit_count * sizeof(wchar_t));

  std::wstring_view remaining(storage);
  flutter::EncodableList paths;
  size_t remaining_bytes = kMaxUtf8Bytes;
  while (!remaining.empty() && remaining.front() != L'\0') {
    const size_t end = remaining.find(L'\0');
    if (end == std::wstring_view::npos || paths.size() == kMaxPaths) {
      return std::nullopt;
    }
    auto path = EncodePath(remaining.substr(0, end), remaining_bytes);
    if (!path) {
      return std::nullopt;
    }
    remaining_bytes -= path->size();
    paths.emplace_back(std::move(*path));
    remaining.remove_prefix(end + 1);
  }
  // The last path must be followed by a second NUL, even at the buffer end.
  if (paths.empty() || remaining.empty()) {
    return std::nullopt;
  }
  return paths;
}

std::optional<flutter::EncodableList> ReadFileDrop(IDataObject* data) {
  FORMATETC format = FileDropFormat();
  STGMEDIUM medium{};
  if (FAILED(data->GetData(&format, &medium))) {
    return std::nullopt;
  }
  const std::unique_ptr<STGMEDIUM, decltype(&ReleaseStgMedium)> release(
      &medium, ReleaseStgMedium);
  if (medium.tymed != TYMED_HGLOBAL || !medium.hGlobal) {
    return std::nullopt;
  }
  return ParseFileDrop(medium.hGlobal);
}

}  // namespace

class WindowsFileDrop::DropTarget final : public IDropTarget {
 public:
  explicit DropTarget(flutter::BinaryMessenger* messenger)
      : messenger_(messenger) {}

  void Detach() noexcept { messenger_ = nullptr; }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid,
                                           void** object) noexcept override {
    if (!object) {
      return E_POINTER;
    }
    *object = nullptr;
    if (!IsEqualIID(iid, IID_IUnknown) && !IsEqualIID(iid, IID_IDropTarget)) {
      return E_NOINTERFACE;
    }
    *object = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }

  ULONG STDMETHODCALLTYPE AddRef() noexcept override { return ++references_; }

  ULONG STDMETHODCALLTYPE Release() noexcept override {
    const ULONG references = --references_;
    if (references == 0) {
      delete this;
    }
    return references;
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL,
                                      DWORD* effect) noexcept override {
    FORMATETC format = FileDropFormat();
    has_file_format_ = messenger_ && data && data->QueryGetData(&format) == S_OK;
    return DragOver(0, {}, effect);
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL,
                                     DWORD* effect) noexcept override {
    if (!effect) {
      return E_POINTER;
    }
    *effect = messenger_ && has_file_format_ ? *effect & DROPEFFECT_COPY
                                              : DROPEFFECT_NONE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() noexcept override {
    has_file_format_ = false;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL,
                                 DWORD* effect) noexcept override {
    has_file_format_ = false;
    if (!effect) {
      return E_POINTER;
    }
    const bool can_copy = (*effect & DROPEFFECT_COPY) != 0;
    *effect = DROPEFFECT_NONE;
    if (!messenger_ || !can_copy || !data) {
      return S_OK;
    }
    try {
      auto paths = ReadFileDrop(data);
      // An OLE call can dispatch window messages during shutdown.
      if (paths && messenger_) {
        flutter::MethodChannel<flutter::EncodableValue> channel(
            messenger_, kChannel, &flutter::StandardMethodCodec::GetInstance());
        channel.InvokeMethod(kFilesDropped,
                             std::make_unique<flutter::EncodableValue>(
                                 std::move(*paths)));
        *effect = DROPEFFECT_COPY;
      }
    } catch (...) {
      // Invalid data or allocation failure must stay inside the COM callback.
    }
    return S_OK;
  }

 private:
  flutter::BinaryMessenger* messenger_;
  ULONG references_ = 1;
  bool has_file_format_ = false;
};

WindowsFileDrop::WindowsFileDrop(HWND window,
                                 flutter::BinaryMessenger* messenger) noexcept
    : window_(window) {
  if (FAILED(OleInitialize(nullptr))) {
    return;
  }
  auto* target = new (std::nothrow) DropTarget(messenger);
  if (target && SUCCEEDED(RegisterDragDrop(window_, target))) {
    target_ = target;
    return;
  }
  if (target) {
    target->Release();
  }
  OleUninitialize();
}

WindowsFileDrop::~WindowsFileDrop() {
  if (target_) {
    target_->Detach();
    RevokeDragDrop(window_);
    target_->Release();
    OleUninitialize();
  }
}
