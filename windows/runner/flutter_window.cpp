#include "flutter_window.h"

#include <algorithm>
using std::max;
using std::min;
#include <commdlg.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <flutter/standard_method_codec.h>
#include <objidl.h>
#include <gdiplus.h>
#include <mmsystem.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#pragma comment(lib, "gdiplus.lib")
#pragma comment(lib, "winmm.lib")
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")

#include <atomic>
#include <cctype>
#include <cmath>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

namespace {

constexpr UINT kWmFileDragDelta = WM_APP + 0x41;
constexpr UINT kWmFilesDropped = WM_APP + 0x42;
constexpr UINT kWmPickFilesDone = WM_APP + 0x43;
constexpr UINT kWmLocalPtyOutput = WM_APP + 0x44;
constexpr UINT kWmLocalPtyExit = WM_APP + 0x45;
constexpr UINT kWmDesktopCaptureDone = WM_APP + 0x46;
constexpr UINT kWmStartOutboundFileDrag = WM_APP + 0x47;

struct DesktopCaptureResultPayload {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  bool ok = false;
  std::vector<uint8_t> jpeg_bytes;
  int width = 1280;
  int height = 720;
  double cursor_x = 0.5;
  double cursor_y = 0.5;
  int display_count = 1;
  int display_index = -1;
};

using WinPtyHandle = void*;
using PFN_CreatePseudoConsole =
    HRESULT(WINAPI*)(COORD, HANDLE, HANDLE, DWORD, WinPtyHandle*);
using PFN_ResizePseudoConsole = HRESULT(WINAPI*)(WinPtyHandle, COORD);
using PFN_ClosePseudoConsole = void(WINAPI*)(WinPtyHandle);
constexpr DWORD_PTR kWinProcThreadAttrPseudoConsole = 0x00020016;

struct LocalPtyOutputPayload {
  int session_id = 0;
  std::vector<uint8_t> bytes;
};

struct WinLocalPtySession {
  int session_id = 0;
  std::mutex io_mutex;
  WinPtyHandle hpc = nullptr;
  PFN_ResizePseudoConsole resize_fn = nullptr;
  PFN_ClosePseudoConsole close_fn = nullptr;
  HANDLE app_write_pipe = INVALID_HANDLE_VALUE;
  HANDLE app_read_pipe = INVALID_HANDLE_VALUE;
  HANDLE process_handle = INVALID_HANDLE_VALUE;
  std::atomic<bool> closed{false};
};

std::mutex g_pty_sessions_mutex;
std::map<int, std::shared_ptr<WinLocalPtySession>> g_pty_sessions;

std::wstring WideFromUtf8String(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  int wlen = ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), -1, nullptr, 0);
  if (wlen <= 1) {
    return std::wstring();
  }
  std::wstring out(static_cast<size_t>(wlen) - 1, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), -1, out.data(), wlen);
  return out;
}

void ShutdownWinLocalPtySession(const std::shared_ptr<WinLocalPtySession>& s,
                                bool terminate_proc) {
  if (!s || s->closed.exchange(true)) {
    return;
  }
  std::lock_guard<std::mutex> lock(s->io_mutex);
  if (s->app_write_pipe != INVALID_HANDLE_VALUE) {
    ::CloseHandle(s->app_write_pipe);
    s->app_write_pipe = INVALID_HANDLE_VALUE;
  }
  if (s->hpc != nullptr && s->close_fn != nullptr) {
    s->close_fn(s->hpc);
    s->hpc = nullptr;
  }
  if (s->process_handle != INVALID_HANDLE_VALUE) {
    if (terminate_proc) {
      ::TerminateProcess(s->process_handle, 0);
    }
    ::CloseHandle(s->process_handle);
    s->process_handle = INVALID_HANDLE_VALUE;
  }
  if (s->app_read_pipe != INVALID_HANDLE_VALUE) {
    ::CancelIoEx(s->app_read_pipe, nullptr);
    ::CloseHandle(s->app_read_pipe);
    s->app_read_pipe = INVALID_HANDLE_VALUE;
  }
}

void CloseAllWinLocalPtySessions() {
  std::vector<std::shared_ptr<WinLocalPtySession>> list;
  {
    std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
    for (auto& kv : g_pty_sessions) {
      list.push_back(kv.second);
    }
    g_pty_sessions.clear();
  }
  for (const auto& s : list) {
    ShutdownWinLocalPtySession(s, true);
  }
}

WNDPROC g_prev_child_wndproc = nullptr;
HWND g_hooked_child_hwnd = nullptr;
FlutterWindow* g_active_flutter_window = nullptr;
std::atomic<bool> g_internal_outbound_drag_active{false};

struct PickFilesResultPayload {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  flutter::EncodableList items;
};

void ComputeWinDirectoryStats(const std::wstring& dir_path,
                              int64_t* out_total_bytes,
                              int* out_file_count,
                              bool* out_partial = nullptr,
                              ULONGLONG deadline_tick = 0,
                              int max_files = 400,
                              int depth = 0) {
  if (!out_total_bytes || !out_file_count || dir_path.empty()) {
    return;
  }
  if (depth > 32 || *out_file_count >= max_files ||
      (deadline_tick > 0 && ::GetTickCount64() >= deadline_tick)) {
    if (out_partial) *out_partial = true;
    return;
  }
  if (deadline_tick == 0) {
    deadline_tick = ::GetTickCount64() + 25;
  }
  std::wstring pattern = dir_path;
  while (pattern.size() > 3 &&
         (pattern.back() == L'\\' || pattern.back() == L'/')) {
    pattern.pop_back();
  }
  if (pattern.back() != L'\\' && pattern.back() != L'/') {
    pattern.push_back(L'\\');
  }
  std::wstring dir_prefix = pattern;
  pattern.push_back(L'*');

  WIN32_FIND_DATAW find_data = {};
  HANDLE find_handle = ::FindFirstFileW(pattern.c_str(), &find_data);
  if (find_handle == INVALID_HANDLE_VALUE) {
    return;
  }
  int step = 0;
  do {
    if (wcscmp(find_data.cFileName, L".") == 0 ||
        wcscmp(find_data.cFileName, L"..") == 0) {
      continue;
    }
    if ((find_data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      continue;
    }
    if ((++step & 31) == 0 && ::GetTickCount64() >= deadline_tick) {
      if (out_partial) *out_partial = true;
      break;
    }
    std::wstring child_path = dir_prefix + find_data.cFileName;
    if ((find_data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      ComputeWinDirectoryStats(child_path, out_total_bytes, out_file_count,
                               out_partial, deadline_tick, max_files,
                               depth + 1);
      if (out_partial && *out_partial) {
        break;
      }
    } else {
      uint64_t high = static_cast<uint64_t>(find_data.nFileSizeHigh);
      uint64_t low = static_cast<uint64_t>(find_data.nFileSizeLow);
      *out_total_bytes += static_cast<int64_t>((high << 32) | low);
      *out_file_count += 1;
      if (*out_file_count >= max_files) {
        if (out_partial) *out_partial = true;
        break;
      }
    }
  } while (::FindNextFileW(find_handle, &find_data));
  ::FindClose(find_handle);
}

void CollectPayloadFromPath(const std::wstring& raw_input_path,
                            flutter::EncodableList* out_items,
                            size_t max_items) {
  if (!out_items || out_items->size() >= max_items || raw_input_path.empty()) {
    return;
  }
  std::wstring raw_path = raw_input_path;
  while (raw_path.size() > 3 &&
         (raw_path.back() == L'\\' || raw_path.back() == L'/')) {
    raw_path.pop_back();
  }

  WIN32_FILE_ATTRIBUTE_DATA attr = {};
  if (!::GetFileAttributesExW(raw_path.c_str(), GetFileExInfoStandard, &attr)) {
    return;
  }

  size_t sep = raw_path.find_last_of(L"\\/");
  std::wstring base_name =
      (sep == std::wstring::npos) ? raw_path : raw_path.substr(sep + 1);
  if (base_name.empty()) {
    base_name = raw_path;
  }
  std::string name_utf8 = Utf8FromUtf16(base_name.c_str());
  std::string path_utf8 = Utf8FromUtf16(raw_path.c_str());
  if (path_utf8.empty()) {
    return;
  }

  if ((attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    int64_t dir_bytes = 0;
    int dir_files = 0;
    bool dir_partial = false;
    ComputeWinDirectoryStats(raw_path, &dir_bytes, &dir_files, &dir_partial);
    flutter::EncodableMap item;
    item[flutter::EncodableValue("name")] = flutter::EncodableValue(name_utf8);
    item[flutter::EncodableValue("path")] = flutter::EncodableValue(path_utf8);
    item[flutter::EncodableValue("isDirectory")] =
        flutter::EncodableValue(true);
    item[flutter::EncodableValue("size")] = flutter::EncodableValue(dir_bytes);
    item[flutter::EncodableValue("fileCount")] =
        flutter::EncodableValue(dir_files);
    item[flutter::EncodableValue("statsPartial")] =
        flutter::EncodableValue(dir_partial);
    out_items->push_back(flutter::EncodableValue(item));
    return;
  }

  uint64_t high = static_cast<uint64_t>(attr.nFileSizeHigh);
  uint64_t low = static_cast<uint64_t>(attr.nFileSizeLow);
  int64_t file_size = static_cast<int64_t>((high << 32) | low);
  if (file_size < 0) {
    return;
  }

  flutter::EncodableMap item;
  item[flutter::EncodableValue("name")] = flutter::EncodableValue(name_utf8);
  item[flutter::EncodableValue("path")] = flutter::EncodableValue(path_utf8);
  item[flutter::EncodableValue("isDirectory")] = flutter::EncodableValue(false);
  item[flutter::EncodableValue("size")] = flutter::EncodableValue(file_size);
  item[flutter::EncodableValue("fileCount")] = flutter::EncodableValue(1);
  out_items->push_back(flutter::EncodableValue(item));
}

std::vector<std::wstring> ExtractPathsFromHdrop(HDROP hdrop) {
  std::vector<std::wstring> paths;
  if (!hdrop) {
    return paths;
  }
  UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count && paths.size() < 50; ++i) {
    UINT len = ::DragQueryFileW(hdrop, i, nullptr, 0);
    if (len > 0) {
      std::wstring path(static_cast<size_t>(len) + 1, L'\0');
      ::DragQueryFileW(hdrop, i, path.data(), len + 1);
      path.resize(len);
      paths.push_back(path);
    }
  }
  return paths;
}

LRESULT CALLBACK ChildDropSubclassProc(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam) {
  if (message == WM_DROPFILES && g_active_flutter_window) {
    HDROP hdrop = reinterpret_cast<HDROP>(wparam);
    std::vector<std::wstring> paths = ExtractPathsFromHdrop(hdrop);
    ::DragFinish(hdrop);
    if (!paths.empty()) {
      g_active_flutter_window->PostFilesDropped(std::move(paths));
    }
    return 0;
  }
  if (g_prev_child_wndproc) {
    return ::CallWindowProcW(g_prev_child_wndproc, hwnd, message, wparam,
                             lparam);
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

class WinFileDropTarget final : public IDropTarget {
 public:
  explicit WinFileDropTarget(FlutterWindow* owner)
      : ref_count_(1), owner_(owner), has_files_(false), is_entered_(false) {}

  virtual ~WinFileDropTarget() = default;

  void DetachOwner() { owner_ = nullptr; }

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) {
      return E_POINTER;
    }
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IDropTarget)) {
      *ppv = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override {
    return static_cast<ULONG>(::InterlockedIncrement(&ref_count_));
  }

  STDMETHODIMP_(ULONG) Release() override {
    LONG count = ::InterlockedDecrement(&ref_count_);
    if (count == 0) {
      delete this;
      return 0;
    }
    return static_cast<ULONG>(count);
  }

  STDMETHODIMP DragEnter(IDataObject* data_object,
                         DWORD /*key_state*/,
                         POINTL /*pt*/,
                         DWORD* effect) override {
    if (g_internal_outbound_drag_active.load()) {
      has_files_ = false;
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    has_files_ = HasSupportedFileData(data_object);
    if (effect) {
      *effect = ChooseDropEffect(has_files_, *effect);
    }
    if (has_files_ && !is_entered_) {
      is_entered_ = true;
      if (owner_) {
        owner_->PostFileDragDelta(1);
      }
    }
    return S_OK;
  }

  STDMETHODIMP DragOver(DWORD /*key_state*/,
                        POINTL /*pt*/,
                        DWORD* effect) override {
    if (g_internal_outbound_drag_active.load()) {
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    if (effect) {
      *effect = ChooseDropEffect(has_files_, *effect);
    }
    return S_OK;
  }

  STDMETHODIMP DragLeave() override {
    has_files_ = false;
    if (is_entered_) {
      is_entered_ = false;
      if (owner_) {
        owner_->PostFileDragDelta(-1);
      }
    }
    return S_OK;
  }

  STDMETHODIMP Drop(IDataObject* data_object,
                    DWORD /*key_state*/,
                    POINTL /*pt*/,
                    DWORD* effect) override {
    if (g_internal_outbound_drag_active.load()) {
      has_files_ = false;
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    if (is_entered_) {
      is_entered_ = false;
      if (owner_) {
        owner_->PostFileDragDelta(-1);
      }
    }

    std::vector<std::wstring> paths = ExtractPathsFromDataObject(data_object);
    if (paths.empty()) {
      if (effect) {
        *effect = DROPEFFECT_NONE;
      }
      has_files_ = false;
      return S_OK;
    }

    if (effect) {
      *effect = ChooseDropEffect(true, *effect);
    }
    has_files_ = false;
    if (owner_) {
      owner_->PostFilesDropped(std::move(paths));
    }
    return S_OK;
  }

 private:
  static DWORD ChooseDropEffect(bool has_files, DWORD allowed) {
    if (!has_files) {
      return DROPEFFECT_NONE;
    }
    if ((allowed & DROPEFFECT_COPY) != 0) {
      return DROPEFFECT_COPY;
    }
    if ((allowed & DROPEFFECT_MOVE) != 0) {
      return DROPEFFECT_MOVE;
    }
    if ((allowed & DROPEFFECT_LINK) != 0) {
      return DROPEFFECT_LINK;
    }
    return DROPEFFECT_COPY;
  }

  static UINT GetFileNameWFormat() {
    static UINT fmt = ::RegisterClipboardFormatW(CFSTR_FILENAMEW);
    return fmt;
  }

  static bool HasSupportedFileData(IDataObject* data_object) {
    if (!data_object) {
      return false;
    }
    FORMATETC fmt_hdrop = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1,
                           TYMED_HGLOBAL};
    if (SUCCEEDED(data_object->QueryGetData(&fmt_hdrop))) {
      return true;
    }
    UINT fn_fmt = GetFileNameWFormat();
    if (fn_fmt != 0) {
      FORMATETC fmt_fn = {static_cast<CLIPFORMAT>(fn_fmt), nullptr,
                          DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
      if (SUCCEEDED(data_object->QueryGetData(&fmt_fn))) {
        return true;
      }
    }
    return false;
  }

  static std::vector<std::wstring> ExtractPathsFromDataObject(
      IDataObject* data_object) {
    std::vector<std::wstring> paths;
    if (!data_object) {
      return paths;
    }

    FORMATETC fmt_hdrop = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1,
                           TYMED_HGLOBAL};
    STGMEDIUM stg = {};
    if (SUCCEEDED(data_object->GetData(&fmt_hdrop, &stg))) {
      HDROP hdrop = static_cast<HDROP>(::GlobalLock(stg.hGlobal));
      if (hdrop) {
        paths = ExtractPathsFromHdrop(hdrop);
        ::GlobalUnlock(stg.hGlobal);
      }
      ::ReleaseStgMedium(&stg);
    }

    if (paths.empty()) {
      UINT fn_fmt = GetFileNameWFormat();
      if (fn_fmt != 0) {
        FORMATETC fmt_fn = {static_cast<CLIPFORMAT>(fn_fmt), nullptr,
                            DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
        STGMEDIUM stg_fn = {};
        if (SUCCEEDED(data_object->GetData(&fmt_fn, &stg_fn))) {
          const wchar_t* raw_str =
              static_cast<const wchar_t*>(::GlobalLock(stg_fn.hGlobal));
          if (raw_str && raw_str[0] != L'\0') {
            paths.emplace_back(raw_str);
          }
          if (raw_str) {
            ::GlobalUnlock(stg_fn.hGlobal);
          }
          ::ReleaseStgMedium(&stg_fn);
        }
      }
    }
    return paths;
  }

  LONG ref_count_;
  FlutterWindow* owner_;
  bool has_files_;
  bool is_entered_;
};

HWND CreateTopmostDialogOwnerWindow(HWND reference_hwnd) {
  int x = 200;
  int y = 200;
  if (reference_hwnd && ::IsWindow(reference_hwnd)) {
    RECT rc = {};
    if (::GetWindowRect(reference_hwnd, &rc)) {
      x = rc.left + 40;
      y = rc.top + 40;
    }
  }
  HWND owner = ::CreateWindowExW(
      WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"STATIC", L"",
      WS_POPUP, x, y, 1, 1, nullptr, nullptr, ::GetModuleHandleW(nullptr),
      nullptr);
  if (owner) {
    ::ShowWindow(owner, SW_SHOWNA);
    ::SetForegroundWindow(owner);
  }
  return owner;
}

std::vector<std::wstring> ShowWinGetOpenFileNameFallback(bool media_only,
                                                         HWND owner_hwnd) {
  std::vector<std::wstring> selected_paths;
  std::vector<wchar_t> buffer(32768, L'\0');

  OPENFILENAMEW ofn = {};
  ofn.lStructSize = sizeof(OPENFILENAMEW);
  ofn.hwndOwner = owner_hwnd;
  ofn.lpstrFile = buffer.data();
  ofn.nMaxFile = static_cast<DWORD>(buffer.size());
  if (media_only) {
    ofn.lpstrFilter =
        L"Images & Videos\0*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.mp4;*.mov;*.mkv;*.webm;*.avi;*.m4v\0All Files\0*.*\0\0";
  } else {
    ofn.lpstrFilter = L"All Files\0*.*\0\0";
  }
  ofn.nFilterIndex = 1;
  ofn.Flags = OFN_EXPLORER | OFN_ALLOWMULTISELECT | OFN_FILEMUSTEXIST |
              OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR | OFN_HIDEREADONLY |
              OFN_DONTADDTORECENT;

  if (::GetOpenFileNameW(&ofn)) {
    const wchar_t* p = buffer.data();
    std::wstring first(p);
    p += first.size() + 1;
    if (*p == L'\0') {
      if (!first.empty()) {
        selected_paths.push_back(first);
      }
    } else {
      std::wstring dir = first;
      if (!dir.empty() && dir.back() != L'\\' && dir.back() != L'/') {
        dir.push_back(L'\\');
      }
      while (*p != L'\0' && selected_paths.size() < 10) {
        std::wstring fname(p);
        selected_paths.push_back(dir + fname);
        p += fname.size() + 1;
      }
    }
  }
  return selected_paths;
}

std::vector<std::wstring> ShowWinFileOpenDialog(bool media_only,
                                                bool pick_directories,
                                                HWND reference_hwnd) {
  HWND owner_hwnd = CreateTopmostDialogOwnerWindow(reference_hwnd);
  std::vector<std::wstring> selected_paths;
  IFileOpenDialog* dialog = nullptr;
  HRESULT hr = ::CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
  if (FAILED(hr) || !dialog) {
    if (!pick_directories) {
      selected_paths = ShowWinGetOpenFileNameFallback(media_only, owner_hwnd);
    }
    if (owner_hwnd) {
      ::DestroyWindow(owner_hwnd);
    }
    return selected_paths;
  }

  DWORD options = 0;
  if (SUCCEEDED(dialog->GetOptions(&options))) {
    DWORD flags = options | FOS_FORCEFILESYSTEM | FOS_ALLOWMULTISELECT |
                  FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR | FOS_DONTADDTORECENT;
    if (pick_directories) {
      flags |= FOS_PICKFOLDERS;
    } else {
      flags |= FOS_FILEMUSTEXIST;
    }
    dialog->SetOptions(flags);
  }

  if (!pick_directories) {
    if (media_only) {
      const COMDLG_FILTERSPEC filters[] = {
          {L"Images & Videos",
           L"*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.mp4;*.mov;*.mkv;*.webm;*.avi;*.m4v"},
          {L"All Files", L"*.*"},
      };
      dialog->SetFileTypes(2, filters);
    } else {
      const COMDLG_FILTERSPEC filters[] = {
          {L"All Files", L"*.*"},
      };
      dialog->SetFileTypes(1, filters);
    }
  }

  HRESULT show_hr = dialog->Show(owner_hwnd);
  if (SUCCEEDED(show_hr)) {
    IShellItemArray* items = nullptr;
    if (SUCCEEDED(dialog->GetResults(&items)) && items) {
      DWORD count = 0;
      items->GetCount(&count);
      for (DWORD i = 0; i < count && selected_paths.size() < 30; ++i) {
        IShellItem* item = nullptr;
        if (SUCCEEDED(items->GetItemAt(i, &item)) && item) {
          PWSTR psz_path = nullptr;
          if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &psz_path)) &&
              psz_path) {
            selected_paths.emplace_back(psz_path);
            ::CoTaskMemFree(psz_path);
          }
          item->Release();
        }
      }
      items->Release();
    }
  } else if (!pick_directories && show_hr != HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    dialog->Release();
    selected_paths = ShowWinGetOpenFileNameFallback(media_only, owner_hwnd);
    if (owner_hwnd) {
      ::DestroyWindow(owner_hwnd);
    }
    return selected_paths;
  }

  dialog->Release();
  if (owner_hwnd) {
    ::DestroyWindow(owner_hwnd);
  }
  return selected_paths;
}

void EnableWindowDragMessages(HWND hwnd) {
  if (!hwnd) {
    return;
  }
  ::DragAcceptFiles(hwnd, TRUE);
  ::ChangeWindowMessageFilterEx(hwnd, WM_DROPFILES, MSGFLT_ALLOW, nullptr);
  ::ChangeWindowMessageFilterEx(hwnd, WM_COPYDATA, MSGFLT_ALLOW, nullptr);
  ::ChangeWindowMessageFilterEx(hwnd, 0x0049 /*WM_COPYGLOBALDATA*/,
                                MSGFLT_ALLOW, nullptr);
}

void EnsureGdiPlusInitialized() {
  static std::atomic<bool> initialized{false};
  if (!initialized.exchange(true)) {
    Gdiplus::GdiplusStartupInput input;
    ULONG_PTR token = 0;
    Gdiplus::GdiplusStartup(&token, &input, nullptr);
  }
}

bool GetPngEncoderClsid(CLSID* out_clsid) {
  static bool cached = false;
  static CLSID cached_clsid = {};
  if (cached) {
    *out_clsid = cached_clsid;
    return true;
  }
  UINT num = 0;
  UINT size = 0;
  Gdiplus::GetImageEncodersSize(&num, &size);
  if (size == 0) {
    return false;
  }
  std::vector<uint8_t> buf(size);
  auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
  if (Gdiplus::GetImageEncoders(num, size, info) != Gdiplus::Ok) {
    return false;
  }
  for (UINT i = 0; i < num; ++i) {
    if (info[i].MimeType && wcscmp(info[i].MimeType, L"image/png") == 0) {
      cached_clsid = info[i].Clsid;
      cached = true;
      *out_clsid = cached_clsid;
      return true;
    }
  }
  return false;
}

bool ReadWinClipboardPngBytes(HWND owner_hwnd,
                              std::vector<uint8_t>* out_bytes,
                              int* out_w,
                              int* out_h) {
  if (!out_bytes) return false;
  out_bytes->clear();
  if (out_w) *out_w = 0;
  if (out_h) *out_h = 0;

  EnsureGdiPlusInitialized();
  if (!::OpenClipboard(owner_hwnd)) {
    return false;
  }

  static UINT png_fmt = ::RegisterClipboardFormatW(L"PNG");
  bool ok = false;
  if (png_fmt != 0 && ::IsClipboardFormatAvailable(png_fmt)) {
    HANDLE hdata = ::GetClipboardData(png_fmt);
    if (hdata) {
      const SIZE_T sz = ::GlobalSize(hdata);
      const void* ptr = ::GlobalLock(hdata);
      if (ptr && sz > 8 && sz <= 12 * 1024 * 1024) {
        out_bytes->resize(static_cast<size_t>(sz));
        std::memcpy(out_bytes->data(), ptr, static_cast<size_t>(sz));
        ok = true;
      }
      if (ptr) ::GlobalUnlock(hdata);
    }
  }

  if (!ok && ::IsClipboardFormatAvailable(CF_BITMAP)) {
    HBITMAP hbmp = static_cast<HBITMAP>(::GetClipboardData(CF_BITMAP));
    CLSID png_clsid = {};
    if (hbmp && GetPngEncoderClsid(&png_clsid)) {
      Gdiplus::Bitmap bmp(hbmp, nullptr);
      if (bmp.GetLastStatus() == Gdiplus::Ok && bmp.GetWidth() > 0 &&
          bmp.GetHeight() > 0) {
        IStream* stream = nullptr;
        if (SUCCEEDED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) &&
            stream) {
          if (bmp.Save(stream, &png_clsid, nullptr) == Gdiplus::Ok) {
            HGLOBAL hmem = nullptr;
            STATSTG stat = {};
            if (SUCCEEDED(::GetHGlobalFromStream(stream, &hmem)) && hmem &&
                SUCCEEDED(stream->Stat(&stat, STATFLAG_NONAME)) &&
                stat.cbSize.QuadPart > 0 &&
                stat.cbSize.QuadPart <= 12 * 1024 * 1024) {
              const size_t len = static_cast<size_t>(stat.cbSize.QuadPart);
              const void* ptr = ::GlobalLock(hmem);
              if (ptr) {
                out_bytes->resize(len);
                std::memcpy(out_bytes->data(), ptr, len);
                if (out_w) *out_w = static_cast<int>(bmp.GetWidth());
                if (out_h) *out_h = static_cast<int>(bmp.GetHeight());
                ok = true;
                ::GlobalUnlock(hmem);
              }
            }
          }
          stream->Release();
        }
      }
    }
  }

  ::CloseClipboard();
  return ok && !out_bytes->empty();
}

bool WriteWinClipboardImageBytes(HWND owner_hwnd,
                                 const std::vector<uint8_t>& image_bytes) {
  if (image_bytes.empty()) return false;
  EnsureGdiPlusInitialized();

  HGLOBAL hstream_mem =
      ::GlobalAlloc(GMEM_MOVEABLE, static_cast<SIZE_T>(image_bytes.size()));
  if (!hstream_mem) return false;
  void* stream_ptr = ::GlobalLock(hstream_mem);
  if (!stream_ptr) {
    ::GlobalFree(hstream_mem);
    return false;
  }
  std::memcpy(stream_ptr, image_bytes.data(), image_bytes.size());
  ::GlobalUnlock(hstream_mem);

  IStream* stream = nullptr;
  if (FAILED(::CreateStreamOnHGlobal(hstream_mem, TRUE, &stream)) || !stream) {
    ::GlobalFree(hstream_mem);
    return false;
  }

  Gdiplus::Bitmap bmp(stream);
  if (bmp.GetLastStatus() != Gdiplus::Ok || bmp.GetWidth() == 0 ||
      bmp.GetHeight() == 0) {
    stream->Release();
    return false;
  }

  HBITMAP hbitmap = nullptr;
  bmp.GetHBITMAP(Gdiplus::Color(255, 255, 255, 255), &hbitmap);
  stream->Release();
  if (!hbitmap) {
    return false;
  }

  if (!::OpenClipboard(owner_hwnd)) {
    ::DeleteObject(hbitmap);
    return false;
  }
  ::EmptyClipboard();

  static UINT png_fmt = ::RegisterClipboardFormatW(L"PNG");
  if (png_fmt != 0) {
    HGLOBAL hpng =
        ::GlobalAlloc(GMEM_MOVEABLE, static_cast<SIZE_T>(image_bytes.size()));
    if (hpng) {
      void* p = ::GlobalLock(hpng);
      if (p) {
        std::memcpy(p, image_bytes.data(), image_bytes.size());
        ::GlobalUnlock(hpng);
        if (!::SetClipboardData(png_fmt, hpng)) {
          ::GlobalFree(hpng);
        }
      } else {
        ::GlobalFree(hpng);
      }
    }
  }

  bool ok = (::SetClipboardData(CF_BITMAP, hbitmap) != nullptr);
  if (!ok) {
    ::DeleteObject(hbitmap);
  }
  ::CloseClipboard();
  return ok;
}

void ReadWinClipboardFiles(HWND owner_hwnd, flutter::EncodableList* out_items) {
  if (!out_items) return;
  out_items->clear();
  if (!::IsClipboardFormatAvailable(CF_HDROP)) {
    return;
  }
  if (!::OpenClipboard(owner_hwnd)) {
    return;
  }
  std::vector<std::wstring> paths;
  HANDLE hdata = ::GetClipboardData(CF_HDROP);
  if (hdata) {
    HDROP hdrop = static_cast<HDROP>(::GlobalLock(hdata));
    if (hdrop) {
      paths = ExtractPathsFromHdrop(hdrop);
      ::GlobalUnlock(hdata);
    }
  }
  ::CloseClipboard();
  for (const auto& p : paths) {
    if (out_items->size() >= 50) break;
    CollectPayloadFromPath(p, out_items, 50);
  }
}

bool WriteWinClipboardFiles(HWND owner_hwnd,
                            const std::vector<std::wstring>& raw_paths) {
  std::vector<std::wstring> valid_paths;
  for (auto p : raw_paths) {
    for (auto& ch : p) {
      if (ch == L'/') ch = L'\\';
    }
    while (p.size() > 3 && p.back() == L'\\') {
      p.pop_back();
    }
    if (!p.empty() && ::GetFileAttributesW(p.c_str()) != INVALID_FILE_ATTRIBUTES) {
      valid_paths.push_back(std::move(p));
    }
  }
  if (valid_paths.empty()) {
    return false;
  }

  size_t total_wchars = 1;  // Final trailing null for double-null termination
  for (const auto& p : valid_paths) {
    total_wchars += p.size() + 1;
  }
  const SIZE_T total_bytes =
      sizeof(DROPFILES) + total_wchars * sizeof(wchar_t);
  HGLOBAL hdrop_mem =
      ::GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
  if (!hdrop_mem) {
    return false;
  }
  uint8_t* base_ptr = static_cast<uint8_t*>(::GlobalLock(hdrop_mem));
  if (!base_ptr) {
    ::GlobalFree(hdrop_mem);
    return false;
  }
  auto* df = reinterpret_cast<DROPFILES*>(base_ptr);
  df->pFiles = sizeof(DROPFILES);
  df->fWide = TRUE;
  wchar_t* dst = reinterpret_cast<wchar_t*>(base_ptr + sizeof(DROPFILES));
  for (const auto& p : valid_paths) {
    std::memcpy(dst, p.c_str(), (p.size() + 1) * sizeof(wchar_t));
    dst += p.size() + 1;
  }
  *dst = L'\0';
  ::GlobalUnlock(hdrop_mem);

  if (!::OpenClipboard(owner_hwnd)) {
    ::GlobalFree(hdrop_mem);
    return false;
  }
  ::EmptyClipboard();
  bool ok = (::SetClipboardData(CF_HDROP, hdrop_mem) != nullptr);
  if (!ok) {
    ::GlobalFree(hdrop_mem);
  } else {
    static UINT drop_effect_fmt =
        ::RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT);
    if (drop_effect_fmt != 0) {
      HGLOBAL heffect = ::GlobalAlloc(GMEM_MOVEABLE, sizeof(DWORD));
      if (heffect) {
        DWORD* peff = static_cast<DWORD*>(::GlobalLock(heffect));
        if (peff) {
          *peff = DROPEFFECT_COPY;
          ::GlobalUnlock(heffect);
          if (!::SetClipboardData(drop_effect_fmt, heffect)) {
            ::GlobalFree(heffect);
          }
        } else {
          ::GlobalFree(heffect);
        }
      }
    }
  }
  ::CloseClipboard();
  return ok;
}

class WinSimpleDropSource final : public IDropSource {
 public:
  WinSimpleDropSource() : ref_count_(1) {}
  virtual ~WinSimpleDropSource() = default;

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IDropSource)) {
      *ppv = static_cast<IDropSource*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override {
    return static_cast<ULONG>(::InterlockedIncrement(&ref_count_));
  }

  STDMETHODIMP_(ULONG) Release() override {
    LONG c = ::InterlockedDecrement(&ref_count_);
    if (c == 0) {
      delete this;
      return 0;
    }
    return static_cast<ULONG>(c);
  }

  STDMETHODIMP QueryContinueDrag(BOOL escape_pressed,
                                 DWORD key_state) override {
    if (escape_pressed) {
      return DRAGDROP_S_CANCEL;
    }
    if ((key_state & (MK_LBUTTON | MK_RBUTTON)) == 0) {
      return DRAGDROP_S_DROP;
    }
    return S_OK;
  }

  STDMETHODIMP GiveFeedback(DWORD /*effect*/) override {
    return DRAGDROP_S_USEDEFAULTCURSORS;
  }

 private:
  LONG ref_count_;
};

void ExecuteWinNativeOutboundFileDrag(const std::vector<std::wstring>& paths) {
  std::vector<PCIDLIST_ABSOLUTE> raw_pidls;
  std::vector<PIDLIST_ABSOLUTE> owned_pidls;
  for (auto p : paths) {
    for (auto& ch : p) {
      if (ch == L'/') ch = L'\\';
    }
    while (p.size() > 3 && p.back() == L'\\') {
      p.pop_back();
    }
    if (p.empty() || ::GetFileAttributesW(p.c_str()) == INVALID_FILE_ATTRIBUTES) {
      continue;
    }
    PIDLIST_ABSOLUTE pidl = ::ILCreateFromPathW(p.c_str());
    if (pidl) {
      owned_pidls.push_back(pidl);
      raw_pidls.push_back(pidl);
    }
  }
  if (raw_pidls.empty()) {
    return;
  }

  IShellItemArray* item_array = nullptr;
  HRESULT hr = ::SHCreateShellItemArrayFromIDLists(
      static_cast<UINT>(raw_pidls.size()), raw_pidls.data(), &item_array);
  if (SUCCEEDED(hr) && item_array) {
    IDataObject* data_obj = nullptr;
    if (SUCCEEDED(item_array->BindToHandler(nullptr, BHID_DataObject,
                                            IID_PPV_ARGS(&data_obj))) &&
        data_obj) {
      auto* drop_src = new WinSimpleDropSource();
      DWORD effect = DROPEFFECT_NONE;
      g_internal_outbound_drag_active.store(true);
      ::DoDragDrop(data_obj, drop_src, DROPEFFECT_COPY, &effect);
      g_internal_outbound_drag_active.store(false);
      drop_src->Release();
      data_obj->Release();
    }
    item_array->Release();
  }

  for (auto pidl : owned_pidls) {
    ::ILFree(pidl);
  }
}

bool GetJpegEncoderClsid(CLSID* out_clsid) {
  static bool cached = false;
  static CLSID cached_clsid = {};
  if (cached) {
    *out_clsid = cached_clsid;
    return true;
  }
  UINT num = 0;
  UINT size = 0;
  Gdiplus::GetImageEncodersSize(&num, &size);
  if (size == 0) {
    return false;
  }
  std::vector<uint8_t> buf(size);
  auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
  if (Gdiplus::GetImageEncoders(num, size, info) != Gdiplus::Ok) {
    return false;
  }
  for (UINT i = 0; i < num; ++i) {
    if ( info[i].MimeType && wcscmp(info[i].MimeType, L"image/jpeg") == 0) {
      cached_clsid = info[i].Clsid;
      cached = true;
      *out_clsid = cached_clsid;
      return true;
    }
  }
  return false;
}

void EnsureThreadPerMonitorDpiAware() {
  using PFN_SetThreadDpiAwarenessContext = HANDLE(WINAPI*)(HANDLE);
  static PFN_SetThreadDpiAwarenessContext fn = []() -> PFN_SetThreadDpiAwarenessContext {
    HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
    if (!user32) {
      return nullptr;
    }
    return reinterpret_cast<PFN_SetThreadDpiAwarenessContext>(
        ::GetProcAddress(user32, "SetThreadDpiAwarenessContext"));
  }();
  if (fn) {
    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4, PER_MONITOR_AWARE = -3
    if (!fn(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-4)))) {
      fn(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-3)));
    }
  }
}

struct WinMonitorEntry {
  RECT rect = {0, 0, 0, 0};
  bool is_primary = false;
};

BOOL CALLBACK EnumWinMonitorsProc(HMONITOR hmon,
                                  HDC /*hdc*/,
                                  LPRECT /*lprc*/,
                                  LPARAM lparam) {
  auto* list = reinterpret_cast<std::vector<WinMonitorEntry>*>(lparam);
  if (!list) {
    return FALSE;
  }
  MONITORINFO mi = {};
  mi.cbSize = sizeof(mi);
  if (::GetMonitorInfoW(hmon, &mi)) {
    if (mi.rcMonitor.right > mi.rcMonitor.left &&
        mi.rcMonitor.bottom > mi.rcMonitor.top) {
      WinMonitorEntry entry;
      entry.rect = mi.rcMonitor;
      entry.is_primary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0;
      list->push_back(entry);
    }
  }
  return TRUE;
}

std::vector<WinMonitorEntry> EnumerateWinMonitors() {
  std::vector<WinMonitorEntry> list;
  ::EnumDisplayMonitors(nullptr, nullptr, EnumWinMonitorsProc,
                        reinterpret_cast<LPARAM>(&list));
  std::sort(list.begin(), list.end(),
            [](const WinMonitorEntry& a, const WinMonitorEntry& b) {
              if (a.is_primary != b.is_primary) {
                return a.is_primary > b.is_primary;
              }
              if (a.rect.left != b.rect.left) {
                return a.rect.left < b.rect.left;
              }
              return a.rect.top < b.rect.top;
            });
  return list;
}

RECT GetVirtualScreenRectFallback() {
  int vx = ::GetSystemMetrics(SM_XVIRTUALSCREEN);
  int vy = ::GetSystemMetrics(SM_YVIRTUALSCREEN);
  int vw = ::GetSystemMetrics(SM_CXVIRTUALSCREEN);
  int vh = ::GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (vw <= 0 || vh <= 0) {
    vx = 0;
    vy = 0;
    vw = max(1, ::GetSystemMetrics(SM_CXSCREEN));
    vh = max(1, ::GetSystemMetrics(SM_CYSCREEN));
  }
  RECT r = {vx, vy, vx + vw, vy + vh};
  return r;
}

std::mutex g_active_capture_rect_mutex;
RECT g_active_capture_rect = {0, 0, 0, 0};

void SetActiveWinCaptureRect(const RECT& r) {
  std::lock_guard<std::mutex> lock(g_active_capture_rect_mutex);
  g_active_capture_rect = r;
}

RECT GetActiveWinCaptureRect() {
  std::lock_guard<std::mutex> lock(g_active_capture_rect_mutex);
  if (g_active_capture_rect.right > g_active_capture_rect.left &&
      g_active_capture_rect.bottom > g_active_capture_rect.top) {
    return g_active_capture_rect;
  }
  return GetVirtualScreenRectFallback();
}

// Persistent DXGI Desktop Duplication helper (RustDesk / OBS fast path)
class WinDxgiDesktopDuplicator {
 public:
  bool CaptureMonitorBgra(const RECT& target_rect,
                          std::vector<uint8_t>* out_bgra,
                          int* out_w,
                          int* out_h) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!EnsureInitializedForRect(target_rect)) {
      return false;
    }
    if (!duplication_ || !device_ || !context_) {
      return false;
    }

    DXGI_OUTDUPL_FRAME_INFO frame_info = {};
    Microsoft::WRL::ComPtr<IDXGIResource> desktop_resource;
    HRESULT hr = duplication_->AcquireNextFrame(
        has_cached_frame_ ? 4 : 32, &frame_info, &desktop_resource);
    if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
      if (has_cached_frame_ && !cached_bgra_.empty() && cached_w_ > 0 &&
          cached_h_ > 0) {
        *out_bgra = cached_bgra_;
        *out_w = cached_w_;
        *out_h = cached_h_;
        return true;
      }
      return false;
    }
    if (FAILED(hr) || !desktop_resource) {
      ResetLocked();
      return false;
    }

    bool copied_ok = false;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> gpu_tex;
    if (SUCCEEDED(desktop_resource.As(&gpu_tex)) && gpu_tex) {
      D3D11_TEXTURE2D_DESC desc = {};
      gpu_tex->GetDesc(&desc);
      if (desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM && desc.Width > 0 &&
          desc.Height > 0) {
        if (!staging_tex_ || staging_w_ != static_cast<int>(desc.Width) ||
            staging_h_ != static_cast<int>(desc.Height)) {
          staging_tex_.Reset();
          D3D11_TEXTURE2D_DESC st_desc = desc;
          st_desc.Usage = D3D11_USAGE_STAGING;
          st_desc.BindFlags = 0;
          st_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
          st_desc.MiscFlags = 0;
          if (SUCCEEDED(
                  device_->CreateTexture2D(&st_desc, nullptr, &staging_tex_))) {
            staging_w_ = static_cast<int>(desc.Width);
            staging_h_ = static_cast<int>(desc.Height);
          }
        }
        if (staging_tex_) {
          context_->CopyResource(staging_tex_.Get(), gpu_tex.Get());
          D3D11_MAPPED_SUBRESOURCE mapped = {};
          if (SUCCEEDED(context_->Map(staging_tex_.Get(), 0, D3D11_MAP_READ, 0,
                                      &mapped)) &&
              mapped.pData) {
            const size_t row_bytes = static_cast<size_t>(staging_w_) * 4;
            cached_bgra_.resize(row_bytes * static_cast<size_t>(staging_h_));
            const auto* src_base = static_cast<const uint8_t*>(mapped.pData);
            for (int y = 0; y < staging_h_; ++y) {
              std::memcpy(
                  cached_bgra_.data() + static_cast<size_t>(y) * row_bytes,
                  src_base + static_cast<size_t>(y) * mapped.RowPitch,
                  row_bytes);
            }
            context_->Unmap(staging_tex_.Get(), 0);
            cached_w_ = staging_w_;
            cached_h_ = staging_h_;
            has_cached_frame_ = true;
            copied_ok = true;
          }
        }
      }
    }

    duplication_->ReleaseFrame();
    if (!copied_ok) {
      return false;
    }
    *out_bgra = cached_bgra_;
    *out_w = cached_w_;
    *out_h = cached_h_;
    return true;
  }

 private:
  bool EnsureInitializedForRect(const RECT& target_rect) {
    if (duplication_ && bound_rect_.left == target_rect.left &&
        bound_rect_.top == target_rect.top &&
        bound_rect_.right == target_rect.right &&
        bound_rect_.bottom == target_rect.bottom) {
      return true;
    }
    ResetLocked();

    Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
    if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
      return false;
    }

    for (UINT ai = 0;; ++ai) {
      Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
      if (factory->EnumAdapters1(ai, &adapter) == DXGI_ERROR_NOT_FOUND ||
          !adapter) {
        break;
      }
      for (UINT oi = 0;; ++oi) {
        Microsoft::WRL::ComPtr<IDXGIOutput> output;
        if (adapter->EnumOutputs(oi, &output) == DXGI_ERROR_NOT_FOUND ||
            !output) {
          break;
        }
        DXGI_OUTPUT_DESC out_desc = {};
        if (FAILED(output->GetDesc(&out_desc)) || !out_desc.AttachedToDesktop) {
          continue;
        }
        if (out_desc.Rotation != DXGI_MODE_ROTATION_IDENTITY &&
            out_desc.Rotation != DXGI_MODE_ROTATION_UNSPECIFIED) {
          // Rotated monitor: fall back to 2-stage GDI which handles rotation natively.
          continue;
        }
        const RECT& r = out_desc.DesktopCoordinates;
        if (r.left != target_rect.left || r.top != target_rect.top ||
            r.right != target_rect.right || r.bottom != target_rect.bottom) {
          continue;
        }
        Microsoft::WRL::ComPtr<IDXGIOutput1> output1;
        if (FAILED(output.As(&output1)) || !output1) {
          continue;
        }
        D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
        const D3D_FEATURE_LEVEL levels[] = {
            D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0,
            D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0};
        HRESULT hr_dev = ::D3D11CreateDevice(
            adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 4, D3D11_SDK_VERSION,
            &device_, &fl, &context_);
        if (FAILED(hr_dev) || !device_ || !context_) {
          ResetLocked();
          continue;
        }
        if (FAILED(output1->DuplicateOutput(device_.Get(), &duplication_)) ||
            !duplication_) {
          ResetLocked();
          continue;
        }
        bound_rect_ = target_rect;
        return true;
      }
    }
    return false;
  }

  void ResetLocked() {
    duplication_.Reset();
    staging_tex_.Reset();
    context_.Reset();
    device_.Reset();
    cached_bgra_.clear();
    cached_w_ = 0;
    cached_h_ = 0;
    staging_w_ = 0;
    staging_h_ = 0;
    has_cached_frame_ = false;
    bound_rect_ = {0, 0, 0, 0};
  }

  std::mutex mutex_;
  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  Microsoft::WRL::ComPtr<IDXGIOutputDuplication> duplication_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> staging_tex_;
  RECT bound_rect_ = {0, 0, 0, 0};
  std::vector<uint8_t> cached_bgra_;
  int cached_w_ = 0;
  int cached_h_ = 0;
  int staging_w_ = 0;
  int staging_h_ = 0;
  bool has_cached_frame_ = false;
};

WinDxgiDesktopDuplicator& GetDxgiDuplicator() {
  static WinDxgiDesktopDuplicator instance;
  return instance;
}

bool CaptureWinDesktopJpegBytes(int max_width,
                                int quality,
                                int requested_display_index,
                                std::vector<uint8_t>* out_bytes,
                                int* out_w,
                                int* out_h,
                                double* out_cx,
                                double* out_cy,
                                int* out_display_count,
                                int* out_effective_display_index) {
  EnsureThreadPerMonitorDpiAware();
  EnsureGdiPlusInitialized();

  std::vector<WinMonitorEntry> monitors = EnumerateWinMonitors();
  const int display_count = max(1, static_cast<int>(monitors.size()));
  int effective_index = -1;
  RECT capture_rect = GetVirtualScreenRectFallback();

  if (!monitors.empty()) {
    if (requested_display_index >= 0 &&
        requested_display_index < static_cast<int>(monitors.size())) {
      effective_index = requested_display_index;
      capture_rect = monitors[static_cast<size_t>(effective_index)].rect;
    } else if (monitors.size() == 1) {
      effective_index = -1;
      capture_rect = monitors[0].rect;
    } else {
      effective_index = -1;
      RECT u = monitors[0].rect;
      for (size_t i = 1; i < monitors.size(); ++i) {
        u.left = min(u.left, monitors[i].rect.left);
        u.top = min(u.top, monitors[i].rect.top);
        u.right = max(u.right, monitors[i].rect.right);
        u.bottom = max(u.bottom, monitors[i].rect.bottom);
      }
      capture_rect = u;
    }
  }

  const int src_x = capture_rect.left;
  const int src_y = capture_rect.top;
  const int src_w = capture_rect.right - capture_rect.left;
  const int src_h = capture_rect.bottom - capture_rect.top;
  if (src_w <= 0 || src_h <= 0) {
    return false;
  }

  SetActiveWinCaptureRect(capture_rect);

  const int clamped_max_w = max(480, min(3840, max_width));
  const double scale = min(1.0, static_cast<double>(clamped_max_w) / src_w);
  const int dst_w = max(1, static_cast<int>(std::round(src_w * scale)));
  const int dst_h = max(1, static_cast<int>(std::round(src_h * scale)));

  // Destination 32-bpp top-down DIBSection so encoding works even when the app
  // window is minimized and never depends on a device-dependent HBITMAP.
  BITMAPINFO dst_bmi = {};
  dst_bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  dst_bmi.bmiHeader.biWidth = dst_w;
  dst_bmi.bmiHeader.biHeight = -dst_h;  // Top-down
  dst_bmi.bmiHeader.biPlanes = 1;
  dst_bmi.bmiHeader.biBitCount = 32;
  dst_bmi.bmiHeader.biCompression = BI_RGB;

  HDC dst_dc = ::CreateCompatibleDC(nullptr);
  if (!dst_dc) {
    return false;
  }
  void* dst_bits = nullptr;
  HBITMAP dst_dib = ::CreateDIBSection(dst_dc, &dst_bmi, DIB_RGB_COLORS,
                                       &dst_bits, nullptr, 0);
  if (!dst_dib || !dst_bits) {
    if (dst_dib) ::DeleteObject(dst_dib);
    ::DeleteDC(dst_dc);
    return false;
  }
  HGDIOBJ old_dst_obj = ::SelectObject(dst_dc, dst_dib);

  bool captured_pixels = false;

  // Engine A: DXGI Desktop Duplication when capturing a single monitor
  const bool single_monitor_target =
      (monitors.size() <= 1) || (effective_index >= 0);
  if (single_monitor_target) {
    std::vector<uint8_t> dxgi_bgra;
    int dxgi_w = 0;
    int dxgi_h = 0;
    if (GetDxgiDuplicator().CaptureMonitorBgra(capture_rect, &dxgi_bgra,
                                               &dxgi_w, &dxgi_h) &&
        dxgi_w > 0 && dxgi_h > 0 &&
        dxgi_bgra.size() >=
            static_cast<size_t>(dxgi_w) * static_cast<size_t>(dxgi_h) * 4) {
      if (dxgi_w == dst_w && dxgi_h == dst_h) {
        std::memcpy(dst_bits, dxgi_bgra.data(),
                    static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h) *
                        4);
        captured_pixels = true;
      } else {
        BITMAPINFO src_bmi = {};
        src_bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        src_bmi.bmiHeader.biWidth = dxgi_w;
        src_bmi.bmiHeader.biHeight = -dxgi_h;
        src_bmi.bmiHeader.biPlanes = 1;
        src_bmi.bmiHeader.biBitCount = 32;
        src_bmi.bmiHeader.biCompression = BI_RGB;
        if (quality >= 86) {
          ::SetStretchBltMode(dst_dc, HALFTONE);
          ::SetBrushOrgEx(dst_dc, 0, 0, nullptr);
        } else {
          ::SetStretchBltMode(dst_dc, COLORONCOLOR);
        }
        int lines = ::StretchDIBits(dst_dc, 0, 0, dst_w, dst_h, 0, 0, dxgi_w,
                                    dxgi_h, dxgi_bgra.data(), &src_bmi,
                                    DIB_RGB_COLORS, SRCCOPY);
        captured_pixels = (lines > 0 && lines != GDI_ERROR);
      }
    }
  }

  // Engine B: 2-Stage Virtual-Screen / Multi-Monitor GDI Engine.
  // NOTE: Never pass CAPTUREBLT to StretchBlt — Win10/11 WDDM rejects
  // CAPTUREBLT on StretchBlt when scaling! Always 1:1 BitBlt first, then
  // StretchBlt with SRCCOPY only.
  if (!captured_pixels) {
    HDC screen_dc = ::GetDC(nullptr);
    if (screen_dc) {
      if (dst_w == src_w && dst_h == src_h) {
        BOOL ok = ::BitBlt(dst_dc, 0, 0, src_w, src_h, screen_dc, src_x, src_y,
                           SRCCOPY | CAPTUREBLT);
        if (!ok) {
          ok = ::BitBlt(dst_dc, 0, 0, src_w, src_h, screen_dc, src_x, src_y,
                        SRCCOPY);
        }
        captured_pixels = (ok != FALSE);
      } else {
        HDC stage_dc = ::CreateCompatibleDC(screen_dc);
        if (stage_dc) {
          BITMAPINFO stage_bmi = {};
          stage_bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
          stage_bmi.bmiHeader.biWidth = src_w;
          stage_bmi.bmiHeader.biHeight = -src_h;
          stage_bmi.bmiHeader.biPlanes = 1;
          stage_bmi.bmiHeader.biBitCount = 32;
          stage_bmi.bmiHeader.biCompression = BI_RGB;
          void* stage_bits = nullptr;
          HBITMAP stage_dib = ::CreateDIBSection(
              stage_dc, &stage_bmi, DIB_RGB_COLORS, &stage_bits, nullptr, 0);
          if (stage_dib && stage_bits) {
            HGDIOBJ old_stage = ::SelectObject(stage_dc, stage_dib);
            BOOL bit_ok =
                ::BitBlt(stage_dc, 0, 0, src_w, src_h, screen_dc, src_x, src_y,
                         SRCCOPY | CAPTUREBLT);
            if (!bit_ok) {
              bit_ok = ::BitBlt(stage_dc, 0, 0, src_w, src_h, screen_dc, src_x,
                                src_y, SRCCOPY);
            }
            if (bit_ok) {
              if (quality >= 86) {
                ::SetStretchBltMode(dst_dc, HALFTONE);
                ::SetBrushOrgEx(dst_dc, 0, 0, nullptr);
              } else {
                ::SetStretchBltMode(dst_dc, COLORONCOLOR);
              }
              BOOL stretch_ok =
                  ::StretchBlt(dst_dc, 0, 0, dst_w, dst_h, stage_dc, 0, 0,
                               src_w, src_h, SRCCOPY);
              captured_pixels = (stretch_ok != FALSE);
            }
            ::SelectObject(stage_dc, old_stage);
          }
          if (stage_dib) ::DeleteObject(stage_dib);
          ::DeleteDC(stage_dc);
        }
      }
      ::ReleaseDC(nullptr, screen_dc);
    }
  }

  POINT cur_pt = {src_x + src_w / 2, src_y + src_h / 2};
  ::GetCursorPos(&cur_pt);
  const double norm_x = max(
      0.0,
      min(1.0, static_cast<double>(cur_pt.x - src_x) / max(1, src_w)));
  const double norm_y = max(
      0.0,
      min(1.0, static_cast<double>(cur_pt.y - src_y) / max(1, src_h)));

  // Draw native OS cursor accurately at its hotspot (no lagging cyan ring)
  if (captured_pixels) {
    CURSORINFO ci = {};
    ci.cbSize = sizeof(ci);
    if (::GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor) {
      int hot_x = 0;
      int hot_y = 0;
      ICONINFO ii = {};
      if (::GetIconInfo(ci.hCursor, &ii)) {
        hot_x = static_cast<int>(ii.xHotspot);
        hot_y = static_cast<int>(ii.yHotspot);
        if (ii.hbmMask) ::DeleteObject(ii.hbmMask);
        if (ii.hbmColor) ::DeleteObject(ii.hbmColor);
      }
      const int draw_x = static_cast<int>(
          std::round((ci.ptScreenPos.x - hot_x - src_x) * scale));
      const int draw_y = static_cast<int>(
          std::round((ci.ptScreenPos.y - hot_y - src_y) * scale));
      const int cur_w = max(
          12, static_cast<int>(std::round(::GetSystemMetrics(SM_CXCURSOR) *
                                          scale)));
      const int cur_h = max(
          12, static_cast<int>(std::round(::GetSystemMetrics(SM_CYCURSOR) *
                                          scale)));
      ::DrawIconEx(dst_dc, draw_x, draw_y, ci.hCursor, cur_w, cur_h, 0,
                   nullptr, DI_NORMAL);
    }
  }

  ::GdiFlush();

  bool encoded_ok = false;
  CLSID jpeg_clsid = {};
  if (captured_pixels && GetJpegEncoderClsid(&jpeg_clsid)) {
    Gdiplus::Bitmap gdi_bmp(dst_w, dst_h, dst_w * 4, PixelFormat32bppRGB,
                            static_cast<BYTE*>(dst_bits));
    IStream* stream = nullptr;
    if (SUCCEEDED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) && stream) {
      ULONG q = static_cast<ULONG>(max(25, min(96, quality)));
      Gdiplus::EncoderParameters ep = {};
      ep.Count = 1;
      ep.Parameter[0].Guid = Gdiplus::EncoderQuality;
      ep.Parameter[0].Type = Gdiplus::EncoderParameterValueTypeLong;
      ep.Parameter[0].NumberOfValues = 1;
      ep.Parameter[0].Value = &q;

      if (gdi_bmp.Save(stream, &jpeg_clsid, &ep) == Gdiplus::Ok) {
        HGLOBAL hmem = nullptr;
        if (SUCCEEDED(::GetHGlobalFromStream(stream, &hmem)) && hmem) {
          STATSTG stat = {};
          if (SUCCEEDED(stream->Stat(&stat, STATFLAG_NONAME)) &&
              stat.cbSize.QuadPart > 0) {
            const size_t len = static_cast<size_t>(stat.cbSize.QuadPart);
            void* ptr = ::GlobalLock(hmem);
            if (ptr) {
              out_bytes->resize(len);
              std::memcpy(out_bytes->data(), ptr, len);
              ::GlobalUnlock(hmem);
              encoded_ok = true;
            }
          }
        }
      }
      stream->Release();
    }
  }

  ::SelectObject(dst_dc, old_dst_obj);
  ::DeleteObject(dst_dib);
  ::DeleteDC(dst_dc);

  if (encoded_ok) {
    *out_w = dst_w;
    *out_h = dst_h;
    *out_cx = norm_x;
    *out_cy = norm_y;
    *out_display_count = display_count;
    *out_effective_display_index = effective_index;
  }
  return encoded_ok;
}

bool InjectWinDesktopMouse(const std::string& type,
                           double nx,
                           double ny,
                           int delta_x,
                           int delta_y) {
  EnsureThreadPerMonitorDpiAware();
  const RECT target_rect = GetActiveWinCaptureRect();
  const int tw = max(1, static_cast<int>(target_rect.right - target_rect.left));
  const int th = max(1, static_cast<int>(target_rect.bottom - target_rect.top));
  const double clamped_nx = max(0.0, min(1.0, nx));
  const double clamped_ny = max(0.0, min(1.0, ny));
  const int px =
      target_rect.left + static_cast<int>(std::round(clamped_nx * (tw - 1)));
  const int py =
      target_rect.top + static_cast<int>(std::round(clamped_ny * (th - 1)));

  const RECT virt = GetVirtualScreenRectFallback();
  const int vx = virt.left;
  const int vy = virt.top;
  const int vw = max(1, static_cast<int>(virt.right - virt.left));
  const int vh = max(1, static_cast<int>(virt.bottom - virt.top));

  const LONG abs_x = static_cast<LONG>(std::round(
      max(0.0, min(1.0, static_cast<double>(px - vx) / max(1, vw - 1))) *
      65535.0));
  const LONG abs_y = static_cast<LONG>(std::round(
      max(0.0, min(1.0, static_cast<double>(py - vy) / max(1, vh - 1))) *
      65535.0));

  ::SetCursorPos(px, py);

  auto send_mouse_flags = [&](DWORD flags, DWORD mouse_data = 0) {
    INPUT inp = {};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = abs_x;
    inp.mi.dy = abs_y;
    inp.mi.mouseData = mouse_data;
    inp.mi.dwFlags = flags | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    ::SendInput(1, &inp, sizeof(INPUT));
  };

  send_mouse_flags(MOUSEEVENTF_MOVE);

  if (type == "move" || type == "drag") {
    return true;
  }
  if (type == "down") {
    send_mouse_flags(MOUSEEVENTF_LEFTDOWN);
    return true;
  }
  if (type == "up") {
    send_mouse_flags(MOUSEEVENTF_LEFTUP);
    return true;
  }
  if (type == "tap") {
    send_mouse_flags(MOUSEEVENTF_LEFTDOWN);
    send_mouse_flags(MOUSEEVENTF_LEFTUP);
    return true;
  }
  if (type == "double_tap") {
    send_mouse_flags(MOUSEEVENTF_LEFTDOWN);
    send_mouse_flags(MOUSEEVENTF_LEFTUP);
    send_mouse_flags(MOUSEEVENTF_LEFTDOWN);
    send_mouse_flags(MOUSEEVENTF_LEFTUP);
    return true;
  }
  if (type == "right_click") {
    send_mouse_flags(MOUSEEVENTF_RIGHTDOWN);
    send_mouse_flags(MOUSEEVENTF_RIGHTUP);
    return true;
  }
  if (type == "right_down") {
    send_mouse_flags(MOUSEEVENTF_RIGHTDOWN);
    return true;
  }
  if (type == "right_up") {
    send_mouse_flags(MOUSEEVENTF_RIGHTUP);
    return true;
  }
  if (type == "middle_click") {
    send_mouse_flags(MOUSEEVENTF_MIDDLEDOWN);
    send_mouse_flags(MOUSEEVENTF_MIDDLEUP);
    return true;
  }
  if (type == "scroll") {
    if (delta_y != 0) {
      send_mouse_flags(MOUSEEVENTF_WHEEL,
                       static_cast<DWORD>(static_cast<int>(delta_y * 3)));
    }
    if (delta_x != 0) {
      send_mouse_flags(MOUSEEVENTF_HWHEEL,
                       static_cast<DWORD>(static_cast<int>(delta_x * 3)));
    }
    return true;
  }
  return true;
}

void SendWinVirtualKeyChord( const std::vector<WORD>& mods, WORD main_vk) {
  std::vector<INPUT> inputs;
  for (WORD m : mods) {
    INPUT inp = {};
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = m;
    inputs.push_back(inp);
  }
  if (main_vk != 0) {
    INPUT down = {};
    down.type = INPUT_KEYBOARD;
    down.ki.wVk = main_vk;
    inputs.push_back(down);

    INPUT up = {};
    up.type = INPUT_KEYBOARD;
    up.ki.wVk = main_vk;
    up.ki.dwFlags = KEYEVENTF_KEYUP;
    inputs.push_back(up);
  }
  for (auto it = mods.rbegin(); it != mods.rend(); ++it) {
    INPUT inp = {};
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = *it;
    inp.ki.dwFlags = KEYEVENTF_KEYUP;
    inputs.push_back(inp);
  }
  if (!inputs.empty()) {
    ::SendInput(static_cast<UINT>(inputs.size()), inputs.data(),
                sizeof(INPUT));
  }
}

bool InjectWinDesktopKey(const std::string& raw_key,
                         const std::string& text_utf8,
                         HWND app_hwnd) {
  if (!text_utf8.empty()) {
    int wlen =
        ::MultiByteToWideChar(CP_UTF8, 0, text_utf8.c_str(), -1, nullptr, 0);
    if (wlen <= 1) {
      return false;
    }
    std::wstring wstr(static_cast<size_t>(wlen) - 1, L'\0');
    ::MultiByteToWideChar(CP_UTF8, 0, text_utf8.c_str(), -1, wstr.data(),
                          wlen);
    std::vector<INPUT> inputs;
    inputs.reserve(wstr.size() * 2);
    for (wchar_t ch : wstr) {
      INPUT down = {};
      down.type = INPUT_KEYBOARD;
      down.ki.wScan = ch;
      down.ki.dwFlags = KEYEVENTF_UNICODE;
      inputs.push_back(down);

      INPUT up = {};
      up.type = INPUT_KEYBOARD;
      up.ki.wScan = ch;
      up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
      inputs.push_back(up);
    }
    ::SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
    return true;
  }

  std::string key;
  key.reserve(raw_key.size());
  for (unsigned char c : raw_key) {
    if (!std::isspace(c)) {
      key.push_back(static_cast<char>(std::tolower(c)));
    }
  }
  if (key.empty()) {
    return false;
  }

  if (key == "minimize_app" || key == "hide_app") {
    if (app_hwnd && ::IsWindow(app_hwnd)) {
      ::ShowWindow(app_hwnd, SW_MINIMIZE);
    }
    return true;
  }
  if (key == "show_desktop" || key == "win+d") {
    if (app_hwnd && ::IsWindow(app_hwnd)) {
      ::ShowWindow(app_hwnd, SW_MINIMIZE);
    }
    SendWinVirtualKeyChord({VK_LWIN}, 'D');
    return true;
  }
  if (key == "mission_control" || key == "win+tab") {
    SendWinVirtualKeyChord({VK_LWIN}, VK_TAB);
    return true;
  }

  std::vector<WORD> mods;
  std::string base_key = key;
  size_t plus_pos = 0;
  while ((plus_pos = base_key.find('+')) != std::string::npos) {
    std::string mod = base_key.substr(0, plus_pos);
    base_key.erase(0, plus_pos + 1);
    if (mod == "ctrl" || mod == "control" || mod == "cmd" || mod == "command") {
      mods.push_back(VK_CONTROL);
    } else if (mod == "alt" || mod == "option") {
      mods.push_back(VK_MENU);
    } else if (mod == "shift") {
      mods.push_back(VK_SHIFT);
    } else if (mod == "win" || mod == "meta") {
      mods.push_back(VK_LWIN);
    }
  }

  WORD vk = 0;
  if (base_key == "enter" || base_key == "ok" || base_key == "return") {
    vk = VK_RETURN;
  } else if (base_key == "back" || base_key == "escape" || base_key == "esc") {
    vk = VK_ESCAPE;
  } else if (base_key == "tab") {
    vk = VK_TAB;
  } else if (base_key == "space" || base_key == "play_pause") {
    vk = VK_SPACE;
  } else if (base_key == "backspace") {
    vk = VK_BACK;
  } else if (base_key == "delete" || base_key == "del") {
    vk = VK_DELETE;
  } else if (base_key == "up") {
    vk = VK_UP;
  } else if (base_key == "down") {
    vk = VK_DOWN;
  } else if (base_key == "left") {
    vk = VK_LEFT;
  } else if (base_key == "right") {
    vk = VK_RIGHT;
  } else if (base_key == "home") {
    vk = VK_HOME;
  } else if (base_key == "end") {
    vk = VK_END;
  } else if (base_key == "pageup") {
    vk = VK_PRIOR;
  } else if (base_key == "pagedown") {
    vk = VK_NEXT;
  } else if (base_key.size() == 1) {
    char ch = base_key[0];
    if (ch >= 'a' && ch <= 'z') {
      vk = static_cast<WORD>(ch - 'a' + 'A');
    } else if (ch >= '0' && ch <= '9') {
      vk = static_cast<WORD>(ch);
    }
  } else if (base_key.size() >= 2 && base_key[0] == 'f') {
    int fn = std::atoi(base_key.c_str() + 1);
    if (fn >= 1 && fn <= 12) {
      vk = static_cast<WORD>(VK_F1 + (fn - 1));
    }
  }

  if (vk != 0 || !mods.empty()) {
    SendWinVirtualKeyChord(mods, vk);
    return true;
  }
  return false;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project),
      window_alive_(std::make_shared<std::atomic<bool>>(true)) {}

FlutterWindow::~FlutterWindow() {
  if (window_alive_) {
    window_alive_->store(false);
  }
  if (g_active_flutter_window == this) {
    g_active_flutter_window = nullptr;
  }
}

void FlutterWindow::PostFileDragDelta(int delta) {
  HWND hwnd = GetHandle();
  if (hwnd) {
    ::PostMessageW(hwnd, kWmFileDragDelta, static_cast<WPARAM>(delta), 0);
  }
}

void FlutterWindow::PostFilesDropped(std::vector<std::wstring> paths) {
  if (paths.empty()) {
    return;
  }
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  auto* heap_paths = new std::vector<std::wstring>(std::move(paths));
  if (!::PostMessageW(hwnd, kWmFilesDropped, 0,
                      reinterpret_cast<LPARAM>(heap_paths))) {
    delete heap_paths;
  }
}

void FlutterWindow::NotifyFileDragUpdated(bool active) {
  if (!utils_channel_) {
    return;
  }
  flutter::EncodableMap args;
  args[flutter::EncodableValue("active")] = flutter::EncodableValue(active);
  utils_channel_->InvokeMethod(
      "onFileDragUpdated",
      std::make_unique<flutter::EncodableValue>(args));
}

void FlutterWindow::NotifyFilesDropped(
    const std::vector<std::wstring>& paths) {
  if (!utils_channel_ || paths.empty()) {
    return;
  }
  flutter::EncodableList items;
  for (const auto& path : paths) {
    if (items.size() >= 50) {
      break;
    }
    CollectPayloadFromPath(path, &items, 50);
  }
  if (!items.empty()) {
    utils_channel_->InvokeMethod(
        "onFilesDropped",
        std::make_unique<flutter::EncodableValue>(items));
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  ::OleInitialize(nullptr);
  g_active_flutter_window = this;

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  utils_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.linsion.m3u8_client/native_utils",
          &flutter::StandardMethodCodec::GetInstance());
  utils_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "pickFiles" ||
            call.method_name() == "pickDirectories") {
          bool media_only = false;
          bool pick_directories = (call.method_name() == "pickDirectories");
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = map->find(flutter::EncodableValue("mediaOnly"));
            if (it != map->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                media_only = *b;
              }
            }
            auto it_dir = map->find(flutter::EncodableValue("pickDirectories"));
            if (it_dir != map->end()) {
              if (const auto* b = std::get_if<bool>(&it_dir->second)) {
                if (*b) pick_directories = true;
              }
            }
          }

          if (is_picking_files_.exchange(true)) {
            result->Success(
                flutter::EncodableValue(flutter::EncodableList()));
            return;
          }

          ::AllowSetForegroundWindow(ASFW_ANY);
          HWND target_hwnd = GetHandle();
          auto alive_flag = window_alive_;
          auto* payload = new PickFilesResultPayload();
          payload->result = std::move(result);

          std::thread([this, target_hwnd, media_only, pick_directories,
                       alive_flag, payload]() {
            HRESULT hr_com =
                ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
            std::vector<std::wstring> paths =
                ShowWinFileOpenDialog(media_only, pick_directories, target_hwnd);
            for (const auto& p : paths) {
              if (payload->items.size() >= 30) {
                break;
              }
              CollectPayloadFromPath(p, &payload->items, 30);
            }
            if (SUCCEEDED(hr_com)) {
              ::CoUninitialize();
            }
            if (alive_flag && alive_flag->load() && target_hwnd &&
                ::IsWindow(target_hwnd)) {
              if (::PostMessageW(target_hwnd, kWmPickFilesDone, 0,
                                 reinterpret_cast<LPARAM>(payload))) {
                return;
              }
              is_picking_files_.store(false);
            }
            delete payload;
          }).detach();
          return;
        }
        if (call.method_name() == "revealFileInFinder") {
          std::string path_utf8;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = map->find(flutter::EncodableValue("path"));
            if (it != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it->second)) {
                path_utf8 = *s;
              }
            }
          }
          if (!path_utf8.empty()) {
            int wlen = ::MultiByteToWideChar(CP_UTF8, 0, path_utf8.c_str(), -1,
                                             nullptr, 0);
            if (wlen > 1) {
              std::wstring wpath(static_cast<size_t>(wlen) - 1, L'\0');
              ::MultiByteToWideChar(CP_UTF8, 0, path_utf8.c_str(), -1,
                                    wpath.data(), wlen);
              for (auto& ch : wpath) {
                if (ch == L'/') ch = L'\\';
              }
              DWORD attr = ::GetFileAttributesW(wpath.c_str());
              if (attr != INVALID_FILE_ATTRIBUTES &&
                  (attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                std::wstring param = L"/select,\"" + wpath + L"\"";
                ::ShellExecuteW(nullptr, L"open", L"explorer.exe",
                                param.c_str(), nullptr, SW_SHOWNORMAL);
              } else {
                ::ShellExecuteW(nullptr, L"open", L"explorer.exe",
                                wpath.c_str(), nullptr, SW_SHOWNORMAL);
              }
              result->Success(flutter::EncodableValue(true));
              return;
            }
          }
          result->Success(flutter::EncodableValue(false));
          return;
        }
        if (call.method_name() == "getDiskUsage") {
          if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("path"));
            const auto* path = it == args->end() ? nullptr : std::get_if<std::string>(&it->second);
            if (path && !path->empty()) {
              const int len = ::MultiByteToWideChar(CP_UTF8, 0, path->c_str(), -1, nullptr, 0);
              std::wstring dir(len, L'\0');
              ULARGE_INTEGER available{}, total{};
              if (len > 1 && ::MultiByteToWideChar(CP_UTF8, 0, path->c_str(), -1, dir.data(), len) &&
                  ::GetDiskFreeSpaceExW(dir.c_str(), &available, &total, nullptr)) {
                const int64_t size = static_cast<int64_t>(total.QuadPart);
                const int64_t free = static_cast<int64_t>(available.QuadPart);
                result->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("total_bytes"), flutter::EncodableValue(size)},
                    {flutter::EncodableValue("used_bytes"), flutter::EncodableValue(size - free)},
                    {flutter::EncodableValue("available_bytes"), flutter::EncodableValue(free)}}));
                return;
              }
            }
          }
          result->Success();
          return;
        }
        if (call.method_name() == "openLocalFile") {
          std::string path_utf8;
          bool show_chooser = false;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_p = map->find(flutter::EncodableValue("path"));
            if (it_p != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it_p->second)) {
                path_utf8 = *s;
              }
            }
            auto it_c = map->find(flutter::EncodableValue("showChooser"));
            if (it_c != map->end()) {
              if (const auto* b = std::get_if<bool>(&it_c->second)) {
                show_chooser = *b;
              }
            }
          }
          if (!path_utf8.empty()) {
            int wlen = ::MultiByteToWideChar(CP_UTF8, 0, path_utf8.c_str(), -1,
                                             nullptr, 0);
            if (wlen > 1) {
              std::wstring wpath(static_cast<size_t>(wlen) - 1, L'\0');
              ::MultiByteToWideChar(CP_UTF8, 0, path_utf8.c_str(), -1,
                                    wpath.data(), wlen);
              for (auto& ch : wpath) {
                if (ch == L'/') ch = L'\\';
              }
              DWORD attr = ::GetFileAttributesW(wpath.c_str());
              if (attr != INVALID_FILE_ATTRIBUTES) {
                HINSTANCE h_res = nullptr;
                if (show_chooser && (attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                  std::wstring params = L"shell32.dll,OpenAs_RunDLL " + wpath;
                  h_res = ::ShellExecuteW(nullptr, L"open", L"rundll32.exe",
                                          params.c_str(), nullptr,
                                          SW_SHOWNORMAL);
                } else {
                  h_res = ::ShellExecuteW(nullptr, L"open", wpath.c_str(),
                                          nullptr, nullptr, SW_SHOWNORMAL);
                }
                const bool launched =
                    reinterpret_cast<intptr_t>(h_res) > 32;
                result->Success(flutter::EncodableValue(launched));
                return;
              }
            }
          }
          result->Success(flutter::EncodableValue(false));
          return;
        }
        if (call.method_name() == "captureDesktopScreenJpeg") {
          int max_width = 1280;
          int quality = 72;
          int display_index = -1;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_w = map->find(flutter::EncodableValue("maxWidth"));
            if (it_w != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_w->second)) {
                max_width = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_w->second)) {
                max_width = static_cast<int>(*v64);
              }
            }
            auto it_q = map->find(flutter::EncodableValue("quality"));
            if (it_q != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_q->second)) {
                quality = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_q->second)) {
                quality = static_cast<int>(*v64);
              }
            }
            auto it_d = map->find(flutter::EncodableValue("displayIndex"));
            if (it_d != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_d->second)) {
                display_index = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_d->second)) {
                display_index = static_cast<int>(*v64);
              }
            }
          }
          HWND target_hwnd = GetHandle();
          auto alive_flag = window_alive_;
          auto* payload = new DesktopCaptureResultPayload();
          payload->result = std::move(result);
          std::thread([target_hwnd, alive_flag, max_width, quality,
                       display_index, payload]() {
            payload->ok =
                CaptureWinDesktopJpegBytes(
                    max_width, quality, display_index, &payload->jpeg_bytes,
                    &payload->width, &payload->height, &payload->cursor_x,
                    &payload->cursor_y, &payload->display_count,
                    &payload->display_index) &&
                !payload->jpeg_bytes.empty();
            if (alive_flag && alive_flag->load() && target_hwnd &&
                ::IsWindow(target_hwnd)) {
              if (::PostMessageW(target_hwnd, kWmDesktopCaptureDone, 0,
                                 reinterpret_cast<LPARAM>(payload))) {
                return;
              }
            }
            delete payload;
          }).detach();
          return;
        }
        if (call.method_name() == "injectDesktopMouseEvent") {
          std::string type = "tap";
          double nx = 0.5;
          double ny = 0.5;
          int delta_x = 0;
          int delta_y = 0;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_t = map->find(flutter::EncodableValue("type"));
            if (it_t != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it_t->second)) {
                type = *s;
              }
            }
            auto read_double = [&](const char* k, double def_val) -> double {
              auto it = map->find(flutter::EncodableValue(k));
              if (it == map->end()) return def_val;
              if (const auto* d = std::get_if<double>(&it->second)) return *d;
              if (const auto* i = std::get_if<int32_t>(&it->second))
                return static_cast<double>(*i);
              if (const auto* i64 = std::get_if<int64_t>(&it->second))
                return static_cast<double>(*i64);
              return def_val;
            };
            nx = read_double("nx", 0.5);
            ny = read_double("ny", 0.5);
            delta_x = static_cast<int>(std::round(read_double("deltaX", 0.0)));
            delta_y = static_cast<int>(std::round(read_double("deltaY", 0.0)));
          }
          bool ok = InjectWinDesktopMouse(type, nx, ny, delta_x, delta_y);
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (call.method_name() == "injectDesktopKeyEvent") {
          std::string key;
          std::string text;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_k = map->find(flutter::EncodableValue("key"));
            if (it_k != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it_k->second)) {
                key = *s;
              }
            }
            auto it_t = map->find(flutter::EncodableValue("text"));
            if (it_t != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it_t->second)) {
                text = *s;
              }
            }
          }
          bool ok = InjectWinDesktopKey(key, text, GetHandle());
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (call.method_name() == "minimizeAppWindow") {
          HWND hwnd = GetHandle();
          if (hwnd && ::IsWindow(hwnd)) {
            ::ShowWindow(hwnd, SW_MINIMIZE);
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Success(flutter::EncodableValue(false));
          }
          return;
        }
        if (call.method_name() == "checkDesktopPermissions" ||
            call.method_name() == "requestDesktopPermissions") {
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("screenCapture")] =
              flutter::EncodableValue(true);
          resp[flutter::EncodableValue("accessibility")] =
              flutter::EncodableValue(true);
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "startVoiceRecording") {
          ::mciSendStringW(L"close lg_tg_voice", nullptr, 0, nullptr);
          MCIERROR err = ::mciSendStringW(
              L"open new Type waveaudio Alias lg_tg_voice", nullptr, 0,
              nullptr);
          if (err == 0) {
            ::mciSendStringW(
                L"set lg_tg_voice time format ms bitspersample 16 channels 1 "
                L"samplespersec 16000",
                nullptr, 0, nullptr);
            err = ::mciSendStringW(L"record lg_tg_voice", nullptr, 0, nullptr);
          }
          flutter::EncodableMap resp;
          if (err == 0) {
            resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(true);
            resp[flutter::EncodableValue("mimeType")] =
                flutter::EncodableValue("audio/wav");
          } else {
            resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            resp[flutter::EncodableValue("error")] =
                flutter::EncodableValue("无法开启麦克风录音设备");
          }
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "stopVoiceRecording") {
          ::mciSendStringW(L"stop lg_tg_voice", nullptr, 0, nullptr);
          wchar_t temp_dir[MAX_PATH] = {};
          ::GetTempPathW(MAX_PATH, temp_dir);
          std::wstring file_name =
              L"voice_" + std::to_wstring(::GetTickCount64()) + L".wav";
          std::wstring full_path = std::wstring(temp_dir) + file_name;
          std::wstring save_cmd =
              L"save lg_tg_voice \"" + full_path + L"\"";
          MCIERROR err =
              ::mciSendStringW(save_cmd.c_str(), nullptr, 0, nullptr);
          ::mciSendStringW(L"close lg_tg_voice", nullptr, 0, nullptr);
          if (err == 0) {
            std::ifstream ifs(full_path, std::ios::binary | std::ios::ate);
            if (ifs.is_open()) {
              auto sz = ifs.tellg();
              if (sz > 0) {
                std::vector<uint8_t> bytes(static_cast<size_t>(sz));
                ifs.seekg(0, std::ios::beg);
                ifs.read(reinterpret_cast<char*>(bytes.data()), sz);
                ifs.close();
                flutter::EncodableMap resp;
                resp[flutter::EncodableValue("ok")] =
                    flutter::EncodableValue(true);
                resp[flutter::EncodableValue("path")] =
                    flutter::EncodableValue(Utf8FromUtf16(full_path.c_str()));
                resp[flutter::EncodableValue("name")] =
                    flutter::EncodableValue(Utf8FromUtf16(file_name.c_str()));
                resp[flutter::EncodableValue("mimeType")] =
                    flutter::EncodableValue("audio/wav");
                resp[flutter::EncodableValue("size")] =
                    flutter::EncodableValue(static_cast<int64_t>(sz));
                resp[flutter::EncodableValue("bytes")] =
                    flutter::EncodableValue(std::move(bytes));
                result->Success(flutter::EncodableValue(resp));
                return;
              }
            }
          }
          result->Success(flutter::EncodableValue());
          return;
        }
        if (call.method_name() == "cancelVoiceRecording") {
          ::mciSendStringW(L"stop lg_tg_voice", nullptr, 0, nullptr);
          ::mciSendStringW(L"close lg_tg_voice", nullptr, 0, nullptr);
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (call.method_name() == "recognizeVoiceToText") {
          // Trigger Windows native Voice Typing (Win + H) if no wave file or alongside wave file
          SendWinVirtualKeyChord({VK_LWIN}, 'H');
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
          resp[flutter::EncodableValue("text")] = flutter::EncodableValue("");
          resp[flutter::EncodableValue("dictationTriggered")] =
              flutter::EncodableValue(true);
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "reportIncomingSystemCall") {
          HWND hwnd = GetHandle();
          if (hwnd && ::IsWindow(hwnd)) {
            FLASHWINFO fwi = {};
            fwi.cbSize = sizeof(FLASHWINFO);
            fwi.hwnd = hwnd;
            fwi.dwFlags = FLASHW_ALL | FLASHW_TIMERNOFG;
            fwi.uCount = 6;
            fwi.dwTimeout = 0;
            ::FlashWindowEx(&fwi);
          }
          ::MessageBeep(MB_ICONINFORMATION);
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
          resp[flutter::EncodableValue("callKit")] =
              flutter::EncodableValue(false);
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "startOutgoingSystemCall") {
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
          resp[flutter::EncodableValue("callKit")] =
              flutter::EncodableValue(false);
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "endSystemCall") {
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (call.method_name() == "startLocalPty") {
          int session_id = 0;
          int cols = 120;
          int rows = 36;
          std::string cwd_utf8;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_id = map->find(flutter::EncodableValue("sessionId"));
            if (it_id != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_id->second)) {
                session_id = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_id->second)) {
                session_id = static_cast<int>(*v64);
              }
            }
            auto it_cols = map->find(flutter::EncodableValue("cols"));
            if (it_cols != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_cols->second)) {
                cols = *v;
              }
            }
            auto it_rows = map->find(flutter::EncodableValue("rows"));
            if (it_rows != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_rows->second)) {
                rows = *v;
              }
            }
            auto it_cwd =
                map->find(flutter::EncodableValue("workingDirectory"));
            if (it_cwd != map->end()) {
              if (const auto* s = std::get_if<std::string>(&it_cwd->second)) {
                cwd_utf8 = *s;
              }
            }
          }

          HMODULE kernel32 = ::GetModuleHandleW(L"kernel32.dll");
          auto create_pcon = kernel32
              ? reinterpret_cast<PFN_CreatePseudoConsole>(
                    reinterpret_cast<void*>(
                        ::GetProcAddress(kernel32, "CreatePseudoConsole")))
              : nullptr;
          auto resize_pcon = kernel32
              ? reinterpret_cast<PFN_ResizePseudoConsole>(
                    reinterpret_cast<void*>(
                        ::GetProcAddress(kernel32, "ResizePseudoConsole")))
              : nullptr;
          auto close_pcon = kernel32
              ? reinterpret_cast<PFN_ClosePseudoConsole>(
                    reinterpret_cast<void*>(
                        ::GetProcAddress(kernel32, "ClosePseudoConsole")))
              : nullptr;

          if (!create_pcon || !resize_pcon || !close_pcon || session_id <= 0) {
            flutter::EncodableMap err_resp;
            err_resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            result->Success(flutter::EncodableValue(err_resp));
            return;
          }

          HANDLE pipe_pty_in = INVALID_HANDLE_VALUE;
          HANDLE pipe_app_write = INVALID_HANDLE_VALUE;
          HANDLE pipe_app_read = INVALID_HANDLE_VALUE;
          HANDLE pipe_pty_out = INVALID_HANDLE_VALUE;

          if (!::CreatePipe(&pipe_pty_in, &pipe_app_write, nullptr, 0) ||
              !::CreatePipe(&pipe_app_read, &pipe_pty_out, nullptr, 0)) {
            if (pipe_pty_in != INVALID_HANDLE_VALUE) ::CloseHandle(pipe_pty_in);
            if (pipe_app_write != INVALID_HANDLE_VALUE)
              ::CloseHandle(pipe_app_write);
            if (pipe_app_read != INVALID_HANDLE_VALUE)
              ::CloseHandle(pipe_app_read);
            if (pipe_pty_out != INVALID_HANDLE_VALUE)
              ::CloseHandle(pipe_pty_out);
            flutter::EncodableMap err_resp;
            err_resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            result->Success(flutter::EncodableValue(err_resp));
            return;
          }

          short safe_cols =
              static_cast<short>(cols < 20 ? 20 : (cols > 500 ? 500 : cols));
          short safe_rows =
              static_cast<short>(rows < 8 ? 8 : (rows > 200 ? 200 : rows));
          COORD pty_size = {safe_cols, safe_rows};
          WinPtyHandle hpc = nullptr;
          HRESULT hr =
              create_pcon(pty_size, pipe_pty_in, pipe_pty_out, 0, &hpc);
          if (FAILED(hr) || hpc == nullptr) {
            ::CloseHandle(pipe_pty_in);
            ::CloseHandle(pipe_app_write);
            ::CloseHandle(pipe_app_read);
            ::CloseHandle(pipe_pty_out);
            flutter::EncodableMap err_resp;
            err_resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            result->Success(flutter::EncodableValue(err_resp));
            return;
          }

          SIZE_T attr_size = 0;
          ::InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
          std::vector<uint8_t> attr_buf(attr_size > 0 ? attr_size : 64, 0);
          auto* attr_list =
              reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_buf.data());
          if (!::InitializeProcThreadAttributeList(attr_list, 1, 0,
                                                   &attr_size) ||
              !::UpdateProcThreadAttribute(
                  attr_list, 0, kWinProcThreadAttrPseudoConsole, hpc,
                  sizeof(WinPtyHandle), nullptr, nullptr)) {
            close_pcon(hpc);
            ::CloseHandle(pipe_pty_in);
            ::CloseHandle(pipe_app_write);
            ::CloseHandle(pipe_app_read);
            ::CloseHandle(pipe_pty_out);
            flutter::EncodableMap err_resp;
            err_resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            result->Success(flutter::EncodableValue(err_resp));
            return;
          }

          ::SetEnvironmentVariableW(L"TERM", L"xterm-256color");
          ::SetEnvironmentVariableW(L"COLORTERM", L"truecolor");

          std::wstring cwd_wide = WideFromUtf8String(cwd_utf8);
          const wchar_t* cwd_ptr = nullptr;
          if (!cwd_wide.empty()) {
            DWORD cwd_attr = ::GetFileAttributesW(cwd_wide.c_str());
            if (cwd_attr != INVALID_FILE_ATTRIBUTES &&
                (cwd_attr & FILE_ATTRIBUTE_DIRECTORY) != 0) {
              cwd_ptr = cwd_wide.c_str();
            }
          }

          STARTUPINFOEXW si_ex = {};
          si_ex.StartupInfo.cb = sizeof(STARTUPINFOEXW);
          si_ex.lpAttributeList = attr_list;
          PROCESS_INFORMATION pi = {};

          std::string shell_label = "powershell.exe";
          std::wstring cmd_ps = L"powershell.exe -NoLogo";
          BOOL spawned = ::CreateProcessW(
              nullptr, cmd_ps.data(), nullptr, nullptr, FALSE,
              EXTENDED_STARTUPINFO_PRESENT, nullptr, cwd_ptr,
              &si_ex.StartupInfo, &pi);
          if (!spawned) {
            shell_label = "cmd.exe";
            std::wstring cmd_fallback = L"cmd.exe";
            spawned = ::CreateProcessW(
                nullptr, cmd_fallback.data(), nullptr, nullptr, FALSE,
                EXTENDED_STARTUPINFO_PRESENT, nullptr, cwd_ptr,
                &si_ex.StartupInfo, &pi);
          }

          ::DeleteProcThreadAttributeList(attr_list);
          ::CloseHandle(pipe_pty_in);
          ::CloseHandle(pipe_pty_out);

          if (!spawned) {
            close_pcon(hpc);
            ::CloseHandle(pipe_app_write);
            ::CloseHandle(pipe_app_read);
            flutter::EncodableMap err_resp;
            err_resp[flutter::EncodableValue("ok")] =
                flutter::EncodableValue(false);
            result->Success(flutter::EncodableValue(err_resp));
            return;
          }

          ::CloseHandle(pi.hThread);

          auto session = std::make_shared<WinLocalPtySession>();
          session->session_id = session_id;
          session->hpc = hpc;
          session->resize_fn = resize_pcon;
          session->close_fn = close_pcon;
          session->app_write_pipe = pipe_app_write;
          session->app_read_pipe = pipe_app_read;
          session->process_handle = pi.hProcess;

          {
            std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
            auto prev = g_pty_sessions.find(session_id);
            if (prev != g_pty_sessions.end()) {
              ShutdownWinLocalPtySession(prev->second, true);
            }
            g_pty_sessions[session_id] = session;
          }

          HWND target_hwnd = GetHandle();
          auto alive_flag = window_alive_;
          HANDLE read_handle = pipe_app_read;
          HANDLE proc_handle = pi.hProcess;

          std::thread([session, read_handle, target_hwnd, alive_flag]() {
            uint8_t buf[8192];
            while (!session->closed.load()) {
              DWORD n_read = 0;
              BOOL ok =
                  ::ReadFile(read_handle, buf, sizeof(buf), &n_read, nullptr);
              if (!ok || n_read == 0) {
                break;
              }
              if (alive_flag && alive_flag->load() && target_hwnd &&
                  ::IsWindow(target_hwnd)) {
                auto* payload = new LocalPtyOutputPayload();
                payload->session_id = session->session_id;
                payload->bytes.assign(buf, buf + n_read);
                if (!::PostMessageW(target_hwnd, kWmLocalPtyOutput, 0,
                                    reinterpret_cast<LPARAM>(payload))) {
                  delete payload;
                  break;
                }
              } else {
                break;
              }
            }
          }).detach();

          std::thread([session, proc_handle, target_hwnd, alive_flag]() {
            ::WaitForSingleObject(proc_handle, INFINITE);
            DWORD exit_code = 0;
            if (!session->closed.load()) {
              ::GetExitCodeProcess(proc_handle, &exit_code);
            }
            bool already_closed = session->closed.load();
            {
              std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
              auto it = g_pty_sessions.find(session->session_id);
              if (it != g_pty_sessions.end() && it->second == session) {
                g_pty_sessions.erase(it);
              }
            }
            ShutdownWinLocalPtySession(session, false);
            if (!already_closed && alive_flag && alive_flag->load() &&
                target_hwnd && ::IsWindow(target_hwnd)) {
              ::PostMessageW(target_hwnd, kWmLocalPtyExit,
                             static_cast<WPARAM>(session->session_id),
                             static_cast<LPARAM>(exit_code));
            }
          }).detach();

          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
          resp[flutter::EncodableValue("shell")] =
              flutter::EncodableValue(shell_label);
          result->Success(flutter::EncodableValue(resp));
          return;
        }
        if (call.method_name() == "writeLocalPty") {
          int session_id = 0;
          std::vector<uint8_t> data_bytes;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_id = map->find(flutter::EncodableValue("sessionId"));
            if (it_id != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_id->second)) {
                session_id = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_id->second)) {
                session_id = static_cast<int>(*v64);
              }
            }
            auto it_data = map->find(flutter::EncodableValue("data"));
            if (it_data != map->end()) {
              if (const auto* vec =
                      std::get_if<std::vector<uint8_t>>(&it_data->second)) {
                data_bytes = *vec;
              } else if (const auto* s =
                             std::get_if<std::string>(&it_data->second)) {
                data_bytes.assign(s->begin(), s->end());
              }
            }
          }
          std::shared_ptr<WinLocalPtySession> session;
          {
            std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
            auto it = g_pty_sessions.find(session_id);
            if (it != g_pty_sessions.end()) {
              session = it->second;
            }
          }
          bool ok = false;
          if (session && !session->closed.load() && !data_bytes.empty()) {
            std::lock_guard<std::mutex> io_lock(session->io_mutex);
            if (session->app_write_pipe != INVALID_HANDLE_VALUE) {
              DWORD total_written = 0;
              const DWORD total_len = static_cast<DWORD>(data_bytes.size());
              ok = true;
              while (total_written < total_len) {
                DWORD written = 0;
                if (!::WriteFile(session->app_write_pipe,
                                 data_bytes.data() + total_written,
                                 total_len - total_written, &written,
                                 nullptr) ||
                    written == 0) {
                  ok = false;
                  break;
                }
                total_written += written;
              }
            }
          }
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (call.method_name() == "resizeLocalPty") {
          int session_id = 0;
          int cols = 120;
          int rows = 36;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_id = map->find(flutter::EncodableValue("sessionId"));
            if (it_id != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_id->second)) {
                session_id = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_id->second)) {
                session_id = static_cast<int>(*v64);
              }
            }
            auto it_c = map->find(flutter::EncodableValue("cols"));
            if (it_c != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_c->second)) {
                cols = *v;
              }
            }
            auto it_r = map->find(flutter::EncodableValue("rows"));
            if (it_r != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_r->second)) {
                rows = *v;
              }
            }
          }
          std::shared_ptr<WinLocalPtySession> session;
          {
            std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
            auto it = g_pty_sessions.find(session_id);
            if (it != g_pty_sessions.end()) {
              session = it->second;
            }
          }
          if (session && !session->closed.load()) {
            std::lock_guard<std::mutex> io_lock(session->io_mutex);
            if (session->hpc != nullptr && session->resize_fn != nullptr) {
              short sc = static_cast<short>(
                  cols < 2 ? 2 : (cols > 500 ? 500 : cols));
              short sr = static_cast<short>(
                  rows < 2 ? 2 : (rows > 200 ? 200 : rows));
              COORD sz = {sc, sr};
              session->resize_fn(session->hpc, sz);
            }
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (call.method_name() == "getClipboardChangeToken") {
          result->Success(flutter::EncodableValue(
              static_cast<int64_t>(::GetClipboardSequenceNumber())));
          return;
        }
        if (call.method_name() == "readClipboardFiles") {
          flutter::EncodableList items;
          ReadWinClipboardFiles(GetHandle(), &items);
          result->Success(flutter::EncodableValue(std::move(items)));
          return;
        }
        if (call.method_name() == "writeClipboardFiles") {
          std::vector<std::wstring> wpaths;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_p = map->find(flutter::EncodableValue("paths"));
            if (it_p != map->end()) {
              if (const auto* list =
                      std::get_if<flutter::EncodableList>(&it_p->second)) {
                for (const auto& elem : *list) {
                  if (const auto* s = std::get_if<std::string>(&elem)) {
                    std::wstring wp = WideFromUtf8String(*s);
                    if (!wp.empty()) wpaths.push_back(std::move(wp));
                  }
                }
              }
            }
          }
          bool ok = WriteWinClipboardFiles(GetHandle(), wpaths);
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (call.method_name() == "startFileDrag") {
          std::vector<std::wstring> wpaths;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_p = map->find(flutter::EncodableValue("paths"));
            if (it_p != map->end()) {
              if (const auto* list =
                      std::get_if<flutter::EncodableList>(&it_p->second)) {
                for (const auto& elem : *list) {
                  if (const auto* s = std::get_if<std::string>(&elem)) {
                    std::wstring wp = WideFromUtf8String(*s);
                    if (!wp.empty()) wpaths.push_back(std::move(wp));
                  }
                }
              }
            }
          }
          HWND hwnd = GetHandle();
          bool posted = false;
          if (!wpaths.empty() && hwnd && ::IsWindow(hwnd)) {
            auto* heap_paths = new std::vector<std::wstring>(std::move(wpaths));
            if (::PostMessageW(hwnd, kWmStartOutboundFileDrag, 0,
                               reinterpret_cast<LPARAM>(heap_paths))) {
              posted = true;
            } else {
              delete heap_paths;
            }
          }
          result->Success(flutter::EncodableValue(posted));
          return;
        }
        if (call.method_name() == "readClipboardImage") {
          std::vector<uint8_t> png_bytes;
          int w = 0;
          int h = 0;
          if (ReadWinClipboardPngBytes(GetHandle(), &png_bytes, &w, &h)) {
            flutter::EncodableMap resp;
            resp[flutter::EncodableValue("name")] =
                flutter::EncodableValue("clipboard_image.png");
            resp[flutter::EncodableValue("bytes")] =
                flutter::EncodableValue(std::move(png_bytes));
            resp[flutter::EncodableValue("width")] = flutter::EncodableValue(w);
            resp[flutter::EncodableValue("height")] = flutter::EncodableValue(h);
            result->Success(flutter::EncodableValue(resp));
          } else {
            result->Success(flutter::EncodableValue());
          }
          return;
        }
        if (call.method_name() == "writeClipboardImage") {
          bool ok = false;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_b = map->find(flutter::EncodableValue("bytes"));
            if (it_b != map->end()) {
              if (const auto* bytes =
                      std::get_if<std::vector<uint8_t>>(&it_b->second)) {
                ok = WriteWinClipboardImageBytes(GetHandle(), *bytes);
              }
            }
          }
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (call.method_name() == "closeLocalPty") {
          int session_id = 0;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_id = map->find(flutter::EncodableValue("sessionId"));
            if (it_id != map->end()) {
              if (const auto* v = std::get_if<int32_t>(&it_id->second)) {
                session_id = *v;
              } else if (const auto* v64 =
                             std::get_if<int64_t>(&it_id->second)) {
                session_id = static_cast<int>(*v64);
              }
            }
          }
          std::shared_ptr<WinLocalPtySession> session;
          {
            std::lock_guard<std::mutex> lock(g_pty_sessions_mutex);
            auto it = g_pty_sessions.find(session_id);
            if (it != g_pty_sessions.end()) {
              session = it->second;
              g_pty_sessions.erase(it);
            }
          }
          if (session) {
            ShutdownWinLocalPtySession(session, true);
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }
        result->NotImplemented();
      });

  HWND child_hwnd = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(child_hwnd);

  HWND top_hwnd = GetHandle();
  if (top_hwnd) {
    EnableWindowDragMessages(top_hwnd);
    top_drop_target_ = new WinFileDropTarget(this);
    ::RevokeDragDrop(top_hwnd);
    ::RegisterDragDrop(top_hwnd, top_drop_target_);
  }
  if (child_hwnd && child_hwnd != top_hwnd) {
    EnableWindowDragMessages(child_hwnd);
    child_drop_target_ = new WinFileDropTarget(this);
    ::RevokeDragDrop(child_hwnd);
    ::RegisterDragDrop(child_hwnd, child_drop_target_);

    g_hooked_child_hwnd = child_hwnd;
    g_prev_child_wndproc = reinterpret_cast<WNDPROC>(::SetWindowLongPtrW(
        child_hwnd, GWLP_WNDPROC,
        reinterpret_cast<LONG_PTR>(ChildDropSubclassProc)));
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (window_alive_) {
    window_alive_->store(false);
  }
  CloseAllWinLocalPtySessions();
  if (g_active_flutter_window == this) {
    g_active_flutter_window = nullptr;
  }
  if (g_hooked_child_hwnd && g_prev_child_wndproc) {
    ::SetWindowLongPtrW(g_hooked_child_hwnd, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(g_prev_child_wndproc));
    g_hooked_child_hwnd = nullptr;
    g_prev_child_wndproc = nullptr;
  }
  if (flutter_controller_ && flutter_controller_->view()) {
    HWND child_hwnd = flutter_controller_->view()->GetNativeWindow();
    if (child_hwnd) {
      ::RevokeDragDrop(child_hwnd);
    }
  }
  if (GetHandle()) {
    ::RevokeDragDrop(GetHandle());
  }
  if (child_drop_target_) {
    static_cast<WinFileDropTarget*>(child_drop_target_)->DetachOwner();
    child_drop_target_->Release();
    child_drop_target_ = nullptr;
  }
  if (top_drop_target_) {
    static_cast<WinFileDropTarget*>(top_drop_target_)->DetachOwner();
    top_drop_target_->Release();
    top_drop_target_ = nullptr;
  }
  utils_channel_ = nullptr;

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  ::OleUninitialize();

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_DROPFILES) {
    HDROP hdrop = reinterpret_cast<HDROP>(wparam);
    std::vector<std::wstring> paths = ExtractPathsFromHdrop(hdrop);
    ::DragFinish(hdrop);
    active_drag_targets_ = 0;
    NotifyFileDragUpdated(false);
    if (!paths.empty()) {
      NotifyFilesDropped(paths);
    }
    return 0;
  }

  if (message == kWmFileDragDelta) {
    int delta = static_cast<int>(wparam);
    bool was_active = active_drag_targets_ > 0;
    active_drag_targets_ += delta;
    if (active_drag_targets_ < 0) {
      active_drag_targets_ = 0;
    }
    bool now_active = active_drag_targets_ > 0;
    if (was_active != now_active) {
      NotifyFileDragUpdated(now_active);
    }
    return 0;
  }

  if (message == kWmFilesDropped) {
    auto* heap_paths = reinterpret_cast<std::vector<std::wstring>*>(lparam);
    active_drag_targets_ = 0;
    NotifyFileDragUpdated(false);
    if (heap_paths) {
      if (!heap_paths->empty()) {
        NotifyFilesDropped(*heap_paths);
      }
      delete heap_paths;
    }
    return 0;
  }

  if (message == kWmStartOutboundFileDrag) {
    auto* heap_paths = reinterpret_cast<std::vector<std::wstring>*>(lparam);
    if (heap_paths) {
      if (!heap_paths->empty()) {
        ExecuteWinNativeOutboundFileDrag(*heap_paths);
      }
      delete heap_paths;
    }
    return 0;
  }

  if (message == kWmPickFilesDone) {
    is_picking_files_.store(false);
    auto* payload = reinterpret_cast<PickFilesResultPayload*>(lparam);
    if (payload) {
      if (payload->result) {
        payload->result->Success(flutter::EncodableValue(payload->items));
      }
      delete payload;
    }
    return 0;
  }

  if (message == kWmDesktopCaptureDone) {
    auto* payload = reinterpret_cast<DesktopCaptureResultPayload*>(lparam);
    if (payload) {
      if (payload->result) {
        if (payload->ok && !payload->jpeg_bytes.empty()) {
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("bytes")] =
              flutter::EncodableValue(std::move(payload->jpeg_bytes));
          resp[flutter::EncodableValue("width")] =
              flutter::EncodableValue(payload->width);
          resp[flutter::EncodableValue("height")] =
              flutter::EncodableValue(payload->height);
          resp[flutter::EncodableValue("cursorX")] =
              flutter::EncodableValue(payload->cursor_x);
          resp[flutter::EncodableValue("cursorY")] =
              flutter::EncodableValue(payload->cursor_y);
          resp[flutter::EncodableValue("displayCount")] =
              flutter::EncodableValue(payload->display_count);
          resp[flutter::EncodableValue("displayIndex")] =
              flutter::EncodableValue(payload->display_index);
          payload->result->Success(flutter::EncodableValue(resp));
        } else {
          payload->result->Success(flutter::EncodableValue());
        }
      }
      delete payload;
    }
    return 0;
  }

  if (message == kWmLocalPtyOutput) {
    auto* payload = reinterpret_cast<LocalPtyOutputPayload*>(lparam);
    if (payload) {
      if (utils_channel_ && !payload->bytes.empty()) {
        flutter::EncodableMap args;
        args[flutter::EncodableValue("sessionId")] =
            flutter::EncodableValue(payload->session_id);
        args[flutter::EncodableValue("data")] =
            flutter::EncodableValue(payload->bytes);
        utils_channel_->InvokeMethod(
            "onLocalPtyData",
            std::make_unique<flutter::EncodableValue>(args));
      }
      delete payload;
    }
    return 0;
  }

  if (message == kWmLocalPtyExit) {
    if (utils_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(static_cast<int>(wparam));
      args[flutter::EncodableValue("exitCode")] =
          flutter::EncodableValue(static_cast<int>(lparam));
      utils_channel_->InvokeMethod(
          "onLocalPtyExit",
          std::make_unique<flutter::EncodableValue>(args));
    }
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
