#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

// Guarantees Per-Monitor V2 High-DPI awareness at process startup before any
// window or Direct3D surface is created, preventing Windows DWM bitmap scaling
// from blurring Flutter UI text on 125% / 150% / 175% / 200% displays.
void EnsureProcessPerMonitorV2DpiAware() {
  using PFN_SetProcessDpiAwarenessContext = BOOL(WINAPI *)(HANDLE);
  using PFN_SetProcessDpiAwareness = HRESULT(WINAPI *)(int);
  if (HMODULE user32 = ::GetModuleHandleW(L"user32.dll")) {
    auto set_ctx = reinterpret_cast<PFN_SetProcessDpiAwarenessContext>(
        ::GetProcAddress(user32, "SetProcessDpiAwarenessContext"));
    if (set_ctx != nullptr) {
      // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4, PER_MONITOR_AWARE = -3
      if (set_ctx(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-4))) ||
          set_ctx(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-3)))) {
        return;
      }
    }
  }
  if (HMODULE shcore = ::LoadLibraryW(L"shcore.dll")) {
    auto set_awareness = reinterpret_cast<PFN_SetProcessDpiAwareness>(
        ::GetProcAddress(shcore, "SetProcessDpiAwareness"));
    if (set_awareness != nullptr) {
      // PROCESS_PER_MONITOR_DPI_AWARE = 2
      if (SUCCEEDED(set_awareness(2))) {
        return;
      }
    }
  }
  ::SetProcessDPIAware();
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  EnsureProcessPerMonitorV2DpiAware();
  // If an instance of Liuguang Video is already running (e.g. minimized or in
  // the Windows system tray), wake and focus the existing window instead of
  // spawning a duplicate instance.
  HWND existing_window = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", nullptr);
  if (existing_window != nullptr) {
    ::PostMessageW(existing_window, WM_APP + 2, 0, 0);
    ::ShowWindow(existing_window, SW_SHOW);
    if (::IsIconic(existing_window)) {
      ::ShowWindow(existing_window, SW_RESTORE);
    }
    ::SetForegroundWindow(existing_window);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize OLE/COM (apartment-threaded) for Drag-and-Drop, Clipboard, and
  // plugins.
  ::OleInitialize(nullptr);
  // Prevent system sleep and display screensaver while the application is running.
  ::SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(60, 40);
  Win32Window::Size size(1360, 860);
  if (!window.Create(L"\u6D41\u5149\u89C6\u9891", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::OleUninitialize();
  return EXIT_SUCCESS;
}
