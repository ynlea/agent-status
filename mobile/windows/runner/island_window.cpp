#include "island_window.h"

#include <flutter_windows.h>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace {

constexpr wchar_t kIslandWindowClassName[] = L"QINGYA_NATIVE_ISLAND_WINDOW";
constexpr UINT_PTR kAnimTimerId = 1;
constexpr UINT_PTR kCollapseTimerId = 2;
constexpr UINT kAnimIntervalMs = 15;  // ~60fps+ smooth layered compositing

// Fixed logical canvas large enough to contain the tallest expanded card plus
// soft shadows without ever resizing the Win32 HWND during morph animations.
constexpr float kCanvasLogicalW = 412.0f;
constexpr float kCanvasLogicalH = 348.0f;

// Exact visual dimensions matching Qingya desktop design tokens.
constexpr float kStripW = 96.0f;
constexpr float kStripH = 10.0f;
constexpr float kStripTop = 3.0f;

constexpr float kHoverW = 336.0f;
constexpr float kHoverH = 40.0f;
constexpr float kHoverTop = 4.0f;

constexpr float kAnnounceW = 372.0f;
constexpr float kAnnounceH = 56.0f;
constexpr float kAnnounceTop = 4.0f;

constexpr float kCardW = 380.0f;
constexpr float kCardEmptyH = 176.0f;
constexpr float kCardListH = 316.0f;
constexpr float kCardTop = 4.0f;

constexpr float kPi = 3.14159265358979323846f;

D2D1_COLOR_F ArgbColor(uint32_t argb, float alpha_mul = 1.0f) {
  const float a = static_cast<float>((argb >> 24) & 0xFFU) / 255.0f;
  const float r = static_cast<float>((argb >> 16) & 0xFFU) / 255.0f;
  const float g = static_cast<float>((argb >> 8) & 0xFFU) / 255.0f;
  const float b = static_cast<float>(argb & 0xFFU) / 255.0f;
  return D2D1::ColorF(r, g, b, std::clamp(a * alpha_mul, 0.0f, 1.0f));
}

D2D1_COLOR_F LerpColor(const D2D1_COLOR_F& a, const D2D1_COLOR_F& b, float t) {
  const float k = std::clamp(t, 0.0f, 1.0f);
  return D2D1::ColorF(a.r + (b.r - a.r) * k, a.g + (b.g - a.g) * k,
                      a.b + (b.b - a.b) * k, a.a + (b.a - a.a) * k);
}

D2D1_COLOR_F WithAlpha(const D2D1_COLOR_F& c, float a) {
  return D2D1::ColorF(c.r, c.g, c.b, std::clamp(a, 0.0f, 1.0f));
}

// Qingya dark obsidian palette (matches island_bar.dart & qingya_theme.dart).
D2D1_COLOR_F IslandBgColor(float mul = 1.0f) {
  return ArgbColor(0xF50B0C0FU, mul);
}
D2D1_COLOR_F IslandElevatedColor(float mul = 1.0f) {
  return ArgbColor(0xFF15171DU, mul);
}
D2D1_COLOR_F IslandHighlightColor(float mul = 1.0f) {
  return ArgbColor(0xFF1E222BU, mul);
}
D2D1_COLOR_F IslandDividerColor(float mul = 1.0f) {
  return ArgbColor(0x14FFFFFFU, mul);
}
D2D1_COLOR_F IslandFgColor(float mul = 1.0f) {
  return ArgbColor(0xFFF3F4F6U, mul);
}
D2D1_COLOR_F IslandSecondaryColor(float mul = 1.0f) {
  return ArgbColor(0xFFB4BAC8U, mul);
}
D2D1_COLOR_F IslandMutedColor(float mul = 1.0f) {
  return ArgbColor(0xFF7B8292U, mul);
}
D2D1_COLOR_F StateColor(const std::string& state, float mul = 1.0f) {
  if (state == "confirm") return ArgbColor(0xFFEF5F6BU, mul);
  if (state == "working") return ArgbColor(0xFFE8A23CU, mul);
  if (state == "done") return ArgbColor(0xFF22BE8AU, mul);
  return IslandMutedColor(mul);
}
D2D1_COLOR_F OnlineColor(bool connected, float mul = 1.0f) {
  return connected ? ArgbColor(0xFF22BE8AU, mul) : ArgbColor(0xFF56565AU, mul);
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return L"";
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        wide.data(), needed);
  return wide;
}

std::wstring ResolveExeDir() {
  wchar_t buf[MAX_PATH]{};
  const DWORD len = ::GetModuleFileNameW(nullptr, buf, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return L"";
  std::wstring path(buf, len);
  const size_t slash = path.find_last_of(L"\\/");
  if (slash == std::wstring::npos) return L"";
  return path.substr(0, slash);
}

struct MonitorDeviceSearch {
  const std::wstring* target = nullptr;
  HMONITOR found = nullptr;
};

BOOL CALLBACK FindMonitorByDeviceProc(HMONITOR hmon, HDC, LPRECT,
                                      LPARAM lparam) {
  auto* ctx = reinterpret_cast<MonitorDeviceSearch*>(lparam);
  if (!ctx || !ctx->target || ctx->target->empty()) return FALSE;
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (::GetMonitorInfoW(hmon, &mi) && *ctx->target == mi.szDevice) {
    ctx->found = hmon;
    return FALSE;
  }
  return TRUE;
}

HMONITOR FindMonitorByDevice(const std::wstring& device) {
  if (device.empty()) return nullptr;
  MonitorDeviceSearch ctx{&device, nullptr};
  ::EnumDisplayMonitors(nullptr, nullptr, FindMonitorByDeviceProc,
                        reinterpret_cast<LPARAM>(&ctx));
  return ctx.found;
}

double GetMonitorScaleFactor(HMONITOR monitor) {
  UINT dpi = monitor ? FlutterDesktopGetDpiForMonitor(monitor) : 96U;
  if (dpi == 0U) dpi = 96U;
  return static_cast<double>(dpi) / 96.0;
}

void StepSpring(float target, float dt, float stiffness, float damping,
                float* value, float* velocity) {
  const float force = (target - *value) * stiffness;
  const float accel = force - (*velocity) * damping;
  *velocity += accel * dt;
  *value += (*velocity) * dt;
  if (std::fabs(target - *value) < 0.25f && std::fabs(*velocity) < 0.8f) {
    *value = target;
    *velocity = 0.0f;
  }
}

float EaseOutCubic(float t) {
  const float u = 1.0f - std::clamp(t, 0.0f, 1.0f);
  return 1.0f - u * u * u;
}

void ConfigureEllipsisFormat(IDWriteFactory* factory, IDWriteTextFormat* fmt) {
  if (!factory || !fmt) return;
  fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
  fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
  Microsoft::WRL::ComPtr<IDWriteInlineObject> ellipsis;
  if (SUCCEEDED(factory->CreateEllipsisTrimmingSign(fmt, &ellipsis))) {
    DWRITE_TRIMMING trimming{};
    trimming.granularity = DWRITE_TRIMMING_GRANULARITY_CHARACTER;
    fmt->SetTrimming(&trimming, ellipsis.Get());
  }
}

void PotBackdropColors(const std::string& pot, D2D1_COLOR_F* top_out,
                       D2D1_COLOR_F* bottom_out) {
  if (pot == "wicker") {
    *top_out = ArgbColor(0xFF28231DU);
    *bottom_out = ArgbColor(0xFF16130FU);
  } else if (pot == "obsidian") {
    *top_out = ArgbColor(0xFF181B22U);
    *bottom_out = ArgbColor(0xFF0A0B0FU);
  } else if (pot == "porcelain") {
    *top_out = ArgbColor(0xFF25282EU);
    *bottom_out = ArgbColor(0xFF14161AU);
  } else if (pot == "celadon") {
    *top_out = ArgbColor(0xFF1B2B2AU);
    *bottom_out = ArgbColor(0xFF101919U);
  } else if (pot == "glass") {
    *top_out = ArgbColor(0xFF1B2A30U);
    *bottom_out = ArgbColor(0xFF0F181CU);
  } else if (pot == "astral") {
    *top_out = ArgbColor(0xFF1F2238U);
    *bottom_out = ArgbColor(0xFF101220U);
  } else if (pot == "mossStone") {
    *top_out = ArgbColor(0xFF212622U);
    *bottom_out = ArgbColor(0xFF121513U);
  } else {
    *top_out = ArgbColor(0xFF23252CU);
    *bottom_out = ArgbColor(0xFF121419U);
  }
}

std::string AgentPngAssetIfAny(const std::string& agent_slug) {
  if (agent_slug == "antigravity") {
    return "assets/icons/agents/antigravity.png";
  }
  if (agent_slug == "workbuddy") {
    return "assets/icons/agents/workbuddy.png";
  }
  return "";
}

}  // namespace

IslandWindow::IslandWindow() {
  ::QueryPerformanceFrequency(&qpc_freq_);
  exe_dir_ = ResolveExeDir();
  last_tick_sec_ = NowSeconds();
  pulse_origin_sec_ = last_tick_sec_;
}

IslandWindow::~IslandWindow() { Destroy(); }

double IslandWindow::NowSeconds() const {
  if (qpc_freq_.QuadPart <= 0) return 0.0;
  LARGE_INTEGER now{};
  ::QueryPerformanceCounter(&now);
  return static_cast<double>(now.QuadPart) /
         static_cast<double>(qpc_freq_.QuadPart);
}

bool IslandWindow::Create(const IslandCallbacks& callbacks) {
  callbacks_ = callbacks;
  if (hwnd_ && ::IsWindow(hwnd_)) {
    return true;
  }

  HINSTANCE instance = ::GetModuleHandleW(nullptr);
  if (!class_registered_) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = IslandWindow::WndProc;
    wc.hInstance = instance;
    wc.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kIslandWindowClassName;
    if (::RegisterClassExW(&wc) == 0 &&
        ::GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
      return false;
    }
    class_registered_ = true;
  }

  const DWORD ex_style = static_cast<DWORD>(
      WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE);
  const DWORD style = static_cast<DWORD>(WS_POPUP);

  hwnd_ = ::CreateWindowExW(ex_style, kIslandWindowClassName, L"QingyaIsland",
                            style, 0, 0, 1, 1, nullptr, nullptr, instance,
                            this);
  if (!hwnd_) {
    return false;
  }

  AnchorToMonitor(nullptr);
  EnsureGraphicsResources();
  UpdatePhaseTargets(/*snap_immediately=*/true);
  return true;
}

void IslandWindow::Destroy() {
  CancelCollapseTimer();
  if (hwnd_ && anim_timer_active_) {
    ::KillTimer(hwnd_, kAnimTimerId);
    anim_timer_active_ = false;
  }
  ReleaseTargetResources();
  ReleaseBackbuffer();
  d2d_factory_.Reset();
  dwrite_factory_.Reset();
  wic_factory_.Reset();
  fmt_title_.Reset();
  fmt_body_.Reset();
  fmt_body_bold_.Reset();
  fmt_small_.Reset();
  fmt_small_bold_.Reset();
  fmt_tiny_bold_.Reset();

  if (hwnd_) {
    HWND h = hwnd_;
    hwnd_ = nullptr;
    if (::IsWindow(h)) {
      ::DestroyWindow(h);
    }
  }
  if (class_registered_) {
    ::UnregisterClassW(kIslandWindowClassName, ::GetModuleHandleW(nullptr));
    class_registered_ = false;
  }
  window_shown_ = false;
  target_visible_ = false;
}

bool IslandWindow::EnsureGraphicsResources() {
  if (!d2d_factory_) {
    if (FAILED(::D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,
                                   d2d_factory_.GetAddressOf()))) {
      return false;
    }
  }
  if (!dwrite_factory_) {
    if (FAILED(::DWriteCreateFactory(
            DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
            reinterpret_cast<IUnknown**>(dwrite_factory_.GetAddressOf())))) {
      return false;
    }
  }
  if (!wic_factory_) {
    ::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                       IID_PPV_ARGS(wic_factory_.GetAddressOf()));
  }

  if (!fmt_title_ && dwrite_factory_) {
    const wchar_t* font_family = L"Microsoft YaHei UI";
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 12.5f, L"zh-CN",
        fmt_title_.GetAddressOf());
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_REGULAR,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 11.5f, L"zh-CN",
        fmt_body_.GetAddressOf());
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 11.5f, L"zh-CN",
        fmt_body_bold_.GetAddressOf());
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_REGULAR,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 10.5f, L"zh-CN",
        fmt_small_.GetAddressOf());
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 10.5f, L"zh-CN",
        fmt_small_bold_.GetAddressOf());
    dwrite_factory_->CreateTextFormat(
        font_family, nullptr, DWRITE_FONT_WEIGHT_BOLD,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 9.5f, L"zh-CN",
        fmt_tiny_bold_.GetAddressOf());

    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_title_.Get());
    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_body_.Get());
    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_body_bold_.Get());
    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_small_.Get());
    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_small_bold_.Get());
    ConfigureEllipsisFormat(dwrite_factory_.Get(), fmt_tiny_bold_.Get());
  }

  if (!render_target_ && d2d_factory_) {
    const float dpi = static_cast<float>(96.0 * scale_);
    const D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
        D2D1_RENDER_TARGET_TYPE_DEFAULT,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                          D2D1_ALPHA_MODE_PREMULTIPLIED),
        dpi, dpi, D2D1_RENDER_TARGET_USAGE_NONE, D2D1_FEATURE_LEVEL_DEFAULT);
    if (FAILED(d2d_factory_->CreateDCRenderTarget(
            &props, render_target_.GetAddressOf()))) {
      return false;
    }
    render_target_->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    render_target_->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
    render_target_->CreateSolidColorBrush(D2D1::ColorF(1.0f, 1.0f, 1.0f, 1.0f),
                                          brush_.GetAddressOf());
    render_target_->CreateLayer(static_cast<const D2D1_SIZE_F*>(nullptr),
                                clip_layer_.GetAddressOf());
  }
  return render_target_ != nullptr && brush_ != nullptr;
}

void IslandWindow::ReleaseTargetResources() {
  bitmap_cache_.clear();
  clip_layer_.Reset();
  brush_.Reset();
  render_target_.Reset();
}

bool IslandWindow::EnsureBackbuffer(int phys_w, int phys_h) {
  if (phys_w <= 0 || phys_h <= 0) return false;
  if (mem_dc_ && dib_bitmap_ && dib_w_ == phys_w && dib_h_ == phys_h) {
    return true;
  }
  ReleaseBackbuffer();

  HDC screen_dc = ::GetDC(nullptr);
  mem_dc_ = ::CreateCompatibleDC(screen_dc);
  if (screen_dc) {
    ::ReleaseDC(nullptr, screen_dc);
  }
  if (!mem_dc_) return false;

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = phys_w;
  bmi.bmiHeader.biHeight = -phys_h;  // top-down 32-bit BGRA DIB
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  dib_bitmap_ = ::CreateDIBSection(mem_dc_, &bmi, DIB_RGB_COLORS, &dib_bits_,
                                   nullptr, 0);
  if (!dib_bitmap_ || !dib_bits_) {
    ReleaseBackbuffer();
    return false;
  }
  old_bitmap_ = static_cast<HBITMAP>(::SelectObject(mem_dc_, dib_bitmap_));
  dib_w_ = phys_w;
  dib_h_ = phys_h;
  return true;
}

void IslandWindow::ReleaseBackbuffer() {
  if (mem_dc_ && old_bitmap_) {
    ::SelectObject(mem_dc_, old_bitmap_);
    old_bitmap_ = nullptr;
  }
  if (dib_bitmap_) {
    ::DeleteObject(dib_bitmap_);
    dib_bitmap_ = nullptr;
  }
  if (mem_dc_) {
    ::DeleteDC(mem_dc_);
    mem_dc_ = nullptr;
  }
  dib_bits_ = nullptr;
  dib_w_ = 0;
  dib_h_ = 0;
}

void IslandWindow::AnchorToMonitor(HMONITOR preferred_monitor) {
  HMONITOR mon = preferred_monitor;
  if (!mon && !monitor_device_.empty()) {
    mon = FindMonitorByDevice(monitor_device_);
  }
  if (!mon) {
    POINT cursor{};
    if (::GetCursorPos(&cursor)) {
      mon = ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
    }
  }
  if (!mon) {
    const POINT origin{0, 0};
    mon = ::MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
  }
  if (!mon) return;

  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!::GetMonitorInfoW(mon, &mi)) return;

  monitor_device_ = mi.szDevice;
  monitor_work_ = mi.rcWork;
  const double next_scale = GetMonitorScaleFactor(mon);
  const bool dpi_changed = std::fabs(next_scale - scale_) > 0.001;
  scale_ = next_scale;

  const int work_w = std::max<int>(1, static_cast<int>(mi.rcWork.right - mi.rcWork.left));
  const int work_h = std::max<int>(1, static_cast<int>(mi.rcWork.bottom - mi.rcWork.top));
  phys_w_ = std::min<int>(
      std::max<int>(1, static_cast<int>(std::lround(kCanvasLogicalW * scale_))),
      work_w);
  phys_h_ = std::min<int>(
      std::max<int>(1, static_cast<int>(std::lround(kCanvasLogicalH * scale_))),
      work_h);
  phys_x_ = static_cast<int>(mi.rcWork.left) + (work_w - phys_w_) / 2;
  phys_y_ = static_cast<int>(mi.rcWork.top);

  if (dpi_changed && render_target_) {
    const float dpi = static_cast<float>(96.0 * scale_);
    render_target_->SetDpi(dpi, dpi);
  }
  EnsureBackbuffer(phys_w_, phys_h_);
}

void IslandWindow::HandleDisplayEnvironmentChanged() {
  if (!hwnd_) return;
  AnchorToMonitor(nullptr);
  if (window_shown_ || target_visible_) {
    RenderFrame();
  }
}

void IslandWindow::UpdateSnapshot(const IslandSnapshot& snapshot) {
  const bool had_announcement = snapshot_.has_announcement;
  snapshot_ = snapshot;

  // Detect new announcement arrivals while island is enabled/visible.
  if (snapshot_.has_announcement && !snapshot_.announcement.id.empty()) {
    if (snapshot_.announcement.id != active_announcement_id_) {
      active_announcement_id_ = snapshot_.announcement.id;
      announce_start_sec_ = NowSeconds();
      announce_duration_sec_ =
          static_cast<double>(std::max(3, snapshot_.announcement.duration_seconds));
      announcement_finished_notified_ = false;
      CancelCollapseTimer();
      SetPhase(Phase::kAnnounce, /*snap_immediately=*/snapshot_.reduced_motion);
    }
  } else if (had_announcement && !snapshot_.has_announcement) {
    active_announcement_id_.clear();
    if (phase_ == Phase::kAnnounce) {
      SetPhase(mouse_inside_ ? Phase::kHover : Phase::kStrip,
               /*snap_immediately=*/snapshot_.reduced_motion);
    }
  }

  // Recompute card height target if sessions became empty/non-empty while open.
  if (phase_ == Phase::kCard) {
    UpdatePhaseTargets(/*snap_immediately=*/snapshot_.reduced_motion);
  }

  if (window_shown_ || target_visible_) {
    RenderFrame();
    if (NeedsContinuousAnimation()) {
      StartAnimationTimer();
    } else {
      StopAnimationTimerIfIdle();
    }
  }
}

void IslandWindow::SetVisible(bool visible, HMONITOR preferred_monitor) {
  if (!hwnd_) return;
  const bool want_visible = visible && snapshot_.enabled;
  if (want_visible) {
    AnchorToMonitor(preferred_monitor);
  }

  if (target_visible_ == want_visible &&
      ((want_visible && window_shown_ && visibility_alpha_ >= 0.999f) ||
       (!want_visible && !window_shown_))) {
    return;
  }

  target_visible_ = want_visible;
  last_tick_sec_ = NowSeconds();

  if (want_visible) {
    if (!window_shown_) {
      window_shown_ = true;
      if (snapshot_.reduced_motion) {
        visibility_alpha_ = 1.0f;
        visibility_slide_y_ = 0.0f;
      } else {
        visibility_alpha_ = 0.01f;
        visibility_slide_y_ = -10.0f;
      }
      RenderFrame();
      ::SetWindowPos(hwnd_, HWND_TOPMOST, phys_x_, phys_y_, phys_w_, phys_h_,
                     SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
    StartAnimationTimer();
  } else {
    CancelCollapseTimer();
    mouse_inside_ = false;
    tracking_mouse_ = false;
    if (snapshot_.reduced_motion || !window_shown_) {
      visibility_alpha_ = 0.0f;
      visibility_slide_y_ = -8.0f;
      if (window_shown_) {
        ::ShowWindow(hwnd_, SW_HIDE);
        window_shown_ = false;
      }
      ResetPresentation();
      StopAnimationTimerIfIdle();
    } else {
      StartAnimationTimer();
    }
  }
}

void IslandWindow::ResetPresentation() {
  CancelCollapseTimer();
  mouse_inside_ = false;
  hover_open_main_ = false;
  hover_collapse_ = false;
  hover_filter_tab_ = -1;
  hover_session_idx_ = -1;
  filter_tab_ = FilterTab::kAll;
  list_scroll_y_ = 0.0f;
  active_announcement_id_.clear();
  announcement_finished_notified_ = false;
  SetPhase(Phase::kStrip, /*snap_immediately=*/true);
  if (window_shown_) {
    RenderFrame();
  }
}

void IslandWindow::TargetGeometryForPhase(Phase phase, float* out_w,
                                          float* out_h, float* out_top,
                                          float* out_radius) const {
  switch (phase) {
    case Phase::kStrip:
      *out_w = kStripW;
      *out_h = kStripH;
      *out_top = kStripTop;
      *out_radius = kStripH * 0.5f;
      break;
    case Phase::kHover:
      *out_w = kHoverW;
      *out_h = kHoverH;
      *out_top = kHoverTop;
      *out_radius = kHoverH * 0.5f;
      break;
    case Phase::kAnnounce:
      *out_w = kAnnounceW;
      *out_h = kAnnounceH;
      *out_top = kAnnounceTop;
      *out_radius = 18.0f;
      break;
    case Phase::kCard:
      *out_w = kCardW;
      *out_h = snapshot_.sessions.empty() ? kCardEmptyH : kCardListH;
      *out_top = kCardTop;
      *out_radius = 18.0f;
      break;
  }
}

void IslandWindow::UpdatePhaseTargets(bool snap_immediately) {
  TargetGeometryForPhase(phase_, &target_w_, &target_h_, &target_top_,
                         &target_radius_);
  if (snap_immediately || snapshot_.reduced_motion) {
    cur_w_ = target_w_;
    cur_h_ = target_h_;
    cur_top_ = target_top_;
    cur_radius_ = target_radius_;
    vel_w_ = 0.0f;
    vel_h_ = 0.0f;
    vel_top_ = 0.0f;
    vel_radius_ = 0.0f;
    visual_content_phase_ = phase_;
    content_alpha_ = 1.0f;
  }
}

void IslandWindow::SetPhase(Phase next_phase, bool snap_immediately) {
  const bool changed = (phase_ != next_phase);
  phase_ = next_phase;
  if (changed) {
    if (next_phase != Phase::kCard) {
      hover_open_main_ = false;
      hover_collapse_ = false;
      hover_filter_tab_ = -1;
      hover_session_idx_ = -1;
      list_scroll_y_ = 0.0f;
    }
    visual_content_phase_ = next_phase;
    content_alpha_ = (snap_immediately || snapshot_.reduced_motion) ? 1.0f : 0.0f;
  }
  UpdatePhaseTargets(snap_immediately);
  last_tick_sec_ = NowSeconds();
  if (window_shown_ || target_visible_) {
    if (snap_immediately || snapshot_.reduced_motion) {
      RenderFrame();
    } else {
      StartAnimationTimer();
    }
  }
}

void IslandWindow::StartAnimationTimer() {
  if (!hwnd_ || anim_timer_active_) return;
  last_tick_sec_ = NowSeconds();
  ::SetTimer(hwnd_, kAnimTimerId, kAnimIntervalMs, nullptr);
  anim_timer_active_ = true;
}

void IslandWindow::StopAnimationTimerIfIdle() {
  if (!hwnd_ || !anim_timer_active_) return;
  if (!NeedsContinuousAnimation()) {
    ::KillTimer(hwnd_, kAnimTimerId);
    anim_timer_active_ = false;
  }
}

bool IslandWindow::NeedsContinuousAnimation() const {
  if (!window_shown_ && !target_visible_) return false;
  if (target_visible_ && visibility_alpha_ < 0.999f) return true;
  if (!target_visible_ && visibility_alpha_ > 0.001f) return true;

  const bool geometry_moving =
      std::fabs(cur_w_ - target_w_) > 0.25f ||
      std::fabs(cur_h_ - target_h_) > 0.25f ||
      std::fabs(cur_top_ - target_top_) > 0.15f ||
      std::fabs(cur_radius_ - target_radius_) > 0.15f ||
      std::fabs(vel_w_) > 0.5f || std::fabs(vel_h_) > 0.5f;
  if (geometry_moving) return true;
  if (content_alpha_ < 0.995f) return true;
  if (phase_ == Phase::kAnnounce && snapshot_.has_announcement) return true;

  if (!snapshot_.reduced_motion && snapshot_.connected) {
    if (phase_ == Phase::kStrip &&
        (snapshot_.confirm_count > 0 || snapshot_.working_count > 0)) {
      return true;
    }
    if (phase_ == Phase::kHover &&
        (snapshot_.confirm_count > 0 || snapshot_.working_sessions > 0)) {
      return true;
    }
  }
  return false;
}

void IslandWindow::StepAnimation() {
  const double now = NowSeconds();
  float dt = static_cast<float>(now - last_tick_sec_);
  last_tick_sec_ = now;
  dt = std::clamp(dt, 0.001f, 0.05f);

  // 1. Enter / exit visibility opacity & vertical slide.
  if (target_visible_) {
    if (snapshot_.reduced_motion) {
      visibility_alpha_ = 1.0f;
      visibility_slide_y_ = 0.0f;
    } else {
      visibility_alpha_ = std::min(1.0f, visibility_alpha_ + dt / 0.19f);
      visibility_slide_y_ = (1.0f - EaseOutCubic(visibility_alpha_)) * -10.0f;
    }
  } else {
    if (snapshot_.reduced_motion) {
      visibility_alpha_ = 0.0f;
      visibility_slide_y_ = -8.0f;
    } else {
      visibility_alpha_ = std::max(0.0f, visibility_alpha_ - dt / 0.14f);
      visibility_slide_y_ = (1.0f - visibility_alpha_) * -8.0f;
    }
    if (visibility_alpha_ <= 0.001f) {
      if (window_shown_) {
        ::ShowWindow(hwnd_, SW_HIDE);
        window_shown_ = false;
      }
      ResetPresentation();
      StopAnimationTimerIfIdle();
      return;
    }
  }

  // 2. Critically-damped spring physics for smooth Dynamic Island morphing.
  const bool expanding = (target_w_ * target_h_) >= (cur_w_ * cur_h_);
  const float stiffness = expanding ? 340.0f : 430.0f;
  const float damping = expanding ? 36.8f : 41.5f;

  StepSpring(target_w_, dt, stiffness, damping, &cur_w_, &vel_w_);
  StepSpring(target_h_, dt, stiffness, damping, &cur_h_, &vel_h_);
  StepSpring(target_top_, dt, stiffness, damping, &cur_top_, &vel_top_);
  StepSpring(target_radius_, dt, stiffness, damping, &cur_radius_, &vel_radius_);

  // 3. Smooth content fade-in after phase transition.
  if (content_alpha_ < 1.0f) {
    content_alpha_ = std::min(1.0f, content_alpha_ + dt / 0.14f);
  }

  // 4. Announcement countdown completion check.
  if (phase_ == Phase::kAnnounce && snapshot_.has_announcement &&
      !announcement_finished_notified_) {
    if ((now - announce_start_sec_) >= announce_duration_sec_) {
      FinishAnnouncement(/*dismissed=*/false);
    }
  }

  RenderFrame();
  StopAnimationTimerIfIdle();
}

IslandWindow::LogicalRect IslandWindow::CurrentPillRect() const {
  const float canvas_w = static_cast<float>(phys_w_) / static_cast<float>(scale_);
  const float w = std::clamp(cur_w_, kStripW, canvas_w - 4.0f);
  const float h = std::max(kStripH, cur_h_);
  const float left = (canvas_w - w) * 0.5f;
  const float top = cur_top_ + visibility_slide_y_;
  return LogicalRect{left, top, left + w, top + h};
}

void IslandWindow::RenderFrame() {
  if (!hwnd_ || phys_w_ <= 0 || phys_h_ <= 0) return;
  if (!EnsureBackbuffer(phys_w_, phys_h_)) return;
  if (!EnsureGraphicsResources()) return;

  const RECT bind_rect{0, 0, phys_w_, phys_h_};
  if (FAILED(render_target_->BindDC(mem_dc_, &bind_rect))) {
    return;
  }

  const float now_s = static_cast<float>(NowSeconds() - pulse_origin_sec_);
  const float pulse_t =
      snapshot_.reduced_motion ? 0.5f : (0.5f - 0.5f * std::cos(now_s * kPi * 1.25f));

  const LogicalRect pill = CurrentPillRect();
  const float radius =
      std::min(cur_radius_, std::min(pill.Width(), pill.Height()) * 0.5f);

  const bool is_compact_strip =
      (phase_ == Phase::kStrip && cur_h_ < 16.0f && cur_w_ < 118.0f);

  // Determine accent color for shell border glow.
  bool has_accent = false;
  bool pulse_border = false;
  D2D1_COLOR_F accent = IslandMutedColor();
  if (snapshot_.connected) {
    if (phase_ == Phase::kAnnounce && snapshot_.has_announcement) {
      has_accent = true;
      pulse_border = true;
      accent = StateColor(snapshot_.announcement.state);
    } else if (phase_ == Phase::kStrip) {
      if (snapshot_.confirm_count > 0) {
        has_accent = true;
        pulse_border = true;
        accent = StateColor("confirm");
      } else if (snapshot_.working_count > 0) {
        has_accent = true;
        pulse_border = true;
        accent = StateColor("working");
      } else if (snapshot_.done_count > 0) {
        has_accent = true;
        accent = StateColor("done");
      }
    } else if (snapshot_.confirm_count > 0) {
      has_accent = true;
      pulse_border = (phase_ == Phase::kHover);
      accent = StateColor("confirm");
    }
  }

  render_target_->BeginDraw();
  render_target_->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));

  // Soft layered drop shadow (tight on strip so zero overlap with browser tabs).
  if (is_compact_strip) {
    brush_->SetColor(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.30f));
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(
            D2D1::RectF(pill.left - 0.5f, pill.top + 0.8f, pill.right + 0.5f,
                        pill.bottom + 1.2f),
            radius + 0.5f, radius + 0.5f),
        brush_.Get());
  } else {
    for (int i = 3; i >= 1; --i) {
      const float spread = static_cast<float>(i) * 2.2f;
      const float y_off = static_cast<float>(i) * 1.4f;
      const float shadow_a = 0.08f * static_cast<float>(4 - i);
      brush_->SetColor(D2D1::ColorF(0.0f, 0.0f, 0.0f, shadow_a));
      render_target_->FillRoundedRectangle(
          D2D1::RoundedRect(
              D2D1::RectF(pill.left - spread * 0.6f, pill.top + y_off * 0.4f,
                          pill.right + spread * 0.6f, pill.bottom + y_off + spread * 0.45f),
              radius + spread * 0.4f, radius + spread * 0.4f),
          brush_.Get());
    }
  }

  // Main obsidian shell background gradient.
  const D2D1_ROUNDED_RECT pill_rrect = D2D1::RoundedRect(
      D2D1::RectF(pill.left, pill.top, pill.right, pill.bottom), radius,
      radius);

  Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> bg_grad;
  Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stops;
  if (is_compact_strip && has_accent) {
    const D2D1_COLOR_F mid = LerpColor(IslandBgColor(), accent, 0.24f);
    D2D1_GRADIENT_STOP gs[3] = {
        {0.0f, IslandBgColor()},
        {0.5f, mid},
        {1.0f, IslandBgColor()},
    };
    if (SUCCEEDED(render_target_->CreateGradientStopCollection(
            gs, 3, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops))) {
      render_target_->CreateLinearGradientBrush(
          D2D1::LinearGradientBrushProperties(
              D2D1::Point2F(pill.left, pill.top),
              D2D1::Point2F(pill.right, pill.top)),
          stops.Get(), &bg_grad);
    }
  } else {
    D2D1_GRADIENT_STOP gs[3] = {
        {0.0f, ArgbColor(0xF7181B22U)},
        {0.35f, ArgbColor(0xF70D0F14U)},
        {1.0f, ArgbColor(0xF70A0B0FU)},
    };
    if (SUCCEEDED(render_target_->CreateGradientStopCollection(
            gs, 3, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops))) {
      render_target_->CreateLinearGradientBrush(
          D2D1::LinearGradientBrushProperties(
              D2D1::Point2F(pill.left, pill.top),
              D2D1::Point2F(pill.left, pill.bottom)),
          stops.Get(), &bg_grad);
    }
  }

  if (bg_grad) {
    render_target_->FillRoundedRectangle(pill_rrect, bg_grad.Get());
  } else {
    brush_->SetColor(IslandBgColor());
    render_target_->FillRoundedRectangle(pill_rrect, brush_.Get());
  }

  // Clipped inner content with smooth opacity ramp during phase morph.
  Microsoft::WRL::ComPtr<ID2D1RoundedRectangleGeometry> clip_geo;
  const bool pushed_layer =
      clip_layer_ &&
      SUCCEEDED(d2d_factory_->CreateRoundedRectangleGeometry(pill_rrect,
                                                             &clip_geo));
  if (pushed_layer) {
    render_target_->PushLayer(
        D2D1::LayerParameters(D2D1::InfiniteRect(), clip_geo.Get(),
                              D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
                              D2D1::IdentityMatrix(), content_alpha_),
        clip_layer_.Get());
  }

  switch (visual_content_phase_) {
    case Phase::kStrip:
      DrawStripContent(pill, content_alpha_, pulse_t);
      break;
    case Phase::kHover:
      DrawHoverContent(pill, content_alpha_, pulse_t);
      break;
    case Phase::kAnnounce:
      DrawAnnounceContent(pill, content_alpha_, pulse_t);
      break;
    case Phase::kCard:
      DrawCardContent(pill, content_alpha_);
      break;
  }

  if (pushed_layer) {
    render_target_->PopLayer();
  }

  // Crisp 0.9px highlight border around the pill.
  D2D1_COLOR_F border_color = ArgbColor(0x24FFFFFFU);
  if (has_accent && pulse_border) {
    border_color = WithAlpha(accent, 0.28f + 0.28f * pulse_t);
  } else if (has_accent) {
    border_color = LerpColor(ArgbColor(0x24FFFFFFU), WithAlpha(accent, 0.34f),
                             0.45f);
  }
  brush_->SetColor(border_color);
  render_target_->DrawRoundedRectangle(
      D2D1::RoundedRect(
          D2D1::RectF(pill.left + 0.45f, pill.top + 0.45f, pill.right - 0.45f,
                      pill.bottom - 0.45f),
          std::max(0.0f, radius - 0.45f), std::max(0.0f, radius - 0.45f)),
      brush_.Get(), 0.9f);

  const HRESULT end_hr = render_target_->EndDraw();
  if (end_hr == D2DERR_RECREATE_TARGET) {
    ReleaseTargetResources();
    return;
  }
  if (FAILED(end_hr)) {
    return;
  }

  // Strict hit-area hygiene on compact slim strip: guarantee zero stray alpha
  // pixels outside the tiny strip pill + 1.5 DIP margin so adjacent browser
  // tabs or window titlebars always receive clicks unobstructed.
  if (is_compact_strip && dib_bits_) {
    const int margin = std::max(2, static_cast<int>(std::lround(1.5 * scale_)));
    const int keep_l = std::clamp(
        static_cast<int>(std::floor(pill.left * scale_)) - margin, 0, dib_w_);
    const int keep_t = std::clamp(
        static_cast<int>(std::floor(pill.top * scale_)) - margin, 0, dib_h_);
    const int keep_r = std::clamp(
        static_cast<int>(std::ceil(pill.right * scale_)) + margin, 0, dib_w_);
    const int keep_b = std::clamp(
        static_cast<int>(std::ceil(pill.bottom * scale_)) + margin, 0, dib_h_);

    auto* pixels = static_cast<uint32_t*>(dib_bits_);
    const size_t row_bytes = static_cast<size_t>(dib_w_) * sizeof(uint32_t);
    if (keep_t > 0) {
      std::memset(pixels, 0, static_cast<size_t>(keep_t) * row_bytes);
    }
    if (keep_b < dib_h_) {
      std::memset(pixels + static_cast<size_t>(keep_b) * static_cast<size_t>(dib_w_),
                  0, static_cast<size_t>(dib_h_ - keep_b) * row_bytes);
    }
    for (int y = keep_t; y < keep_b; ++y) {
      uint32_t* row =
          pixels + static_cast<size_t>(y) * static_cast<size_t>(dib_w_);
      if (keep_l > 0) {
        std::memset(row, 0, static_cast<size_t>(keep_l) * sizeof(uint32_t));
      }
      if (keep_r < dib_w_) {
        std::memset(row + keep_r, 0,
                    static_cast<size_t>(dib_w_ - keep_r) * sizeof(uint32_t));
      }
    }
  }

  POINT pt_dst{phys_x_, phys_y_};
  SIZE sz{phys_w_, phys_h_};
  POINT pt_src{0, 0};
  const BYTE global_alpha = static_cast<BYTE>(
      std::clamp<long>(std::lround(visibility_alpha_ * 255.0f), 0L, 255L));
  BLENDFUNCTION bf{};
  bf.BlendOp = AC_SRC_OVER;
  bf.BlendFlags = 0;
  bf.SourceConstantAlpha = global_alpha;
  bf.AlphaFormat = AC_SRC_ALPHA;

  ::UpdateLayeredWindow(hwnd_, nullptr, &pt_dst, &sz, mem_dc_, &pt_src, 0, &bf,
                        ULW_ALPHA);
}

void IslandWindow::DrawStripContent(const LogicalRect& pill, float /*alpha*/,
                                    float pulse_t) {
  const float cx = (pill.left + pill.right) * 0.5f;
  const float cy = (pill.top + pill.bottom) * 0.5f;

  if (!snapshot_.connected) {
    brush_->SetColor(ArgbColor(0x2EFFFFFFU));
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(D2D1::RectF(cx - 11.0f, cy - 1.25f, cx + 11.0f,
                                      cy + 1.25f),
                          1.25f, 1.25f),
        brush_.Get());
    return;
  }

  std::vector<D2D1_COLOR_F> dots;
  if (snapshot_.confirm_count > 0) dots.push_back(StateColor("confirm"));
  if (snapshot_.working_count > 0) dots.push_back(StateColor("working"));
  if (snapshot_.done_count > 0) dots.push_back(StateColor("done"));

  if (dots.empty()) {
    const D2D1_RECT_F bar =
        D2D1::RectF(cx - 14.0f, cy - 1.25f, cx + 14.0f, cy + 1.25f);
    if (snapshot_.sprout_enabled && snapshot_.sprout_stage != "seed") {
      const bool bloom = (snapshot_.sprout_stage == "bloom");
      D2D1_GRADIENT_STOP gs[3] = {
          {0.0f, bloom ? ArgbColor(0x8822D399U) : ArgbColor(0x5922D399U)},
          {0.5f, bloom ? ArgbColor(0xCCFDE68AU) : ArgbColor(0xCC4AE4A2U)},
          {1.0f, bloom ? ArgbColor(0x8822D399U) : ArgbColor(0x5922D399U)},
      };
      Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stops;
      Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> grad;
      if (SUCCEEDED(render_target_->CreateGradientStopCollection(
              gs, 3, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops)) &&
          SUCCEEDED(render_target_->CreateLinearGradientBrush(
              D2D1::LinearGradientBrushProperties(
                  D2D1::Point2F(bar.left, cy), D2D1::Point2F(bar.right, cy)),
              stops.Get(), &grad))) {
        render_target_->FillRoundedRectangle(
            D2D1::RoundedRect(bar, 1.25f, 1.25f), grad.Get());
        return;
      }
    }
    brush_->SetColor(ArgbColor(0x4DFFFFFFU));
    render_target_->FillRoundedRectangle(D2D1::RoundedRect(bar, 1.25f, 1.25f),
                                         brush_.Get());
    return;
  }

  const float dot_d = 4.5f;
  const float dot_gap = 4.0f;
  const float dots_w = static_cast<float>(dots.size()) * dot_d +
                       static_cast<float>(dots.size() - 1) * dot_gap;
  const float bar_w = 20.0f;
  const float total_w = dots_w + 6.0f + bar_w;
  float x = cx - total_w * 0.5f;
  const bool should_pulse =
      (snapshot_.confirm_count > 0 || snapshot_.working_count > 0);

  for (size_t i = 0; i < dots.size(); ++i) {
    const float r = dot_d * 0.5f;
    const float dot_cx = x + r;
    if (i == 0 && should_pulse) {
      brush_->SetColor(WithAlpha(dots[i], 0.20f + 0.30f * pulse_t));
      render_target_->FillEllipse(
          D2D1::Ellipse(D2D1::Point2F(dot_cx, cy), r + 1.6f, r + 1.6f),
          brush_.Get());
      brush_->SetColor(WithAlpha(dots[i], 0.72f + 0.28f * pulse_t));
    } else {
      brush_->SetColor(dots[i]);
    }
    render_target_->FillEllipse(D2D1::Ellipse(D2D1::Point2F(dot_cx, cy), r, r),
                                brush_.Get());
    x += dot_d + dot_gap;
  }

  x += 2.0f;  // total 6px gap between last dot and accent bar
  const D2D1_RECT_F trail =
      D2D1::RectF(x, cy - 1.25f, x + bar_w, cy + 1.25f);
  D2D1_GRADIENT_STOP gs[2] = {
      {0.0f, WithAlpha(dots.front(), 0.85f)},
      {1.0f, WithAlpha(dots.front(), 0.22f)},
  };
  Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stops;
  Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> grad;
  if (SUCCEEDED(render_target_->CreateGradientStopCollection(
          gs, 2, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops)) &&
      SUCCEEDED(render_target_->CreateLinearGradientBrush(
          D2D1::LinearGradientBrushProperties(D2D1::Point2F(trail.left, cy),
                                              D2D1::Point2F(trail.right, cy)),
          stops.Get(), &grad))) {
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(trail, 1.25f, 1.25f), grad.Get());
  }
}

void IslandWindow::DrawHoverContent(const LogicalRect& pill, float /*alpha*/,
                                    float pulse_t) {
  const float cy = (pill.top + pill.bottom) * 0.5f;
  const float left_x = pill.left + 9.0f;
  const float right_x = pill.right - 11.0f;

  // Left emblem (sprout or brand) + online dot.
  DrawSproutOrBrandBadge(left_x + 12.0f, cy, 24.0f,
                         OnlineColor(snapshot_.connected),
                         snapshot_.sprout_enabled);

  // Right chevron-down indicator.
  const float chev_cx = right_x - 5.0f;
  brush_->SetColor(IslandMutedColor());
  render_target_->DrawLine(D2D1::Point2F(chev_cx - 3.5f, cy - 1.5f),
                           D2D1::Point2F(chev_cx, cy + 2.0f), brush_.Get(),
                           1.4f);
  render_target_->DrawLine(D2D1::Point2F(chev_cx, cy + 2.0f),
                           D2D1::Point2F(chev_cx + 3.5f, cy - 1.5f),
                           brush_.Get(), 1.4f);

  float x = left_x + 24.0f + 9.0f;
  const float content_right = right_x - 16.0f;

  if (!snapshot_.connected) {
    DrawTextSingleLine(
        L"\u8F7B\u82BD \u00B7 \u670D\u52A1\u672A\u8FDE\u63A5",
        fmt_body_bold_.Get(),
        LogicalRect{x, pill.top, content_right, pill.bottom},
        IslandMutedColor());
    return;
  }

  // Right block: tokens + optional cost badge (measured from right to left).
  float right_cursor = content_right;
  if (!snapshot_.today_cost_text.empty()) {
    const std::wstring cost_w = Utf8ToWide(snapshot_.today_cost_text);
    const float cost_tw = MeasureTextWidth(cost_w, fmt_small_bold_.Get());
    const float badge_w = std::min(72.0f, cost_tw + 12.0f);
    const LogicalRect badge_r{right_cursor - badge_w, cy - 9.0f, right_cursor,
                              cy + 9.0f};
    brush_->SetColor(IslandElevatedColor());
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(D2D1::RectF(badge_r.left, badge_r.top, badge_r.right,
                                      badge_r.bottom),
                          9.0f, 9.0f),
        brush_.Get());
    brush_->SetColor(IslandDividerColor());
    render_target_->DrawRoundedRectangle(
        D2D1::RoundedRect(D2D1::RectF(badge_r.left, badge_r.top, badge_r.right,
                                      badge_r.bottom),
                          9.0f, 9.0f),
        brush_.Get(), 0.7f);
    DrawTextSingleLine(cost_w, fmt_small_bold_.Get(), badge_r,
                       IslandSecondaryColor(), DWRITE_TEXT_ALIGNMENT_CENTER);
    right_cursor -= (badge_w + 6.0f);
  }

  const std::wstring tokens_w = Utf8ToWide(snapshot_.today_tokens_text);
  const float tokens_w_px =
      std::min(68.0f, MeasureTextWidth(tokens_w, fmt_body_bold_.Get()) + 2.0f);
  DrawTextSingleLine(
      tokens_w, fmt_body_bold_.Get(),
      LogicalRect{right_cursor - tokens_w_px, pill.top, right_cursor,
                  pill.bottom},
      IslandFgColor(), DWRITE_TEXT_ALIGNMENT_TRAILING);
  right_cursor -= (tokens_w_px + 8.0f);

  // Right hairline separator.
  brush_->SetColor(ArgbColor(0x1FFFFFFFU));
  render_target_->FillRectangle(
      D2D1::RectF(right_cursor - 1.0f, cy - 5.5f, right_cursor, cy + 5.5f),
      brush_.Get());
  right_cursor -= 9.0f;

  // Left: "{online} 在线"
  const std::wstring online_w =
      std::to_wstring(snapshot_.online_machines) + L" \u5728\u7EBF";
  const float online_w_px =
      std::min(64.0f, MeasureTextWidth(online_w, fmt_body_.Get()) + 2.0f);
  DrawTextSingleLine(online_w, fmt_body_.Get(),
                     LogicalRect{x, pill.top, x + online_w_px, pill.bottom},
                     IslandSecondaryColor());
  x += online_w_px + 8.0f;

  // Left hairline separator.
  brush_->SetColor(ArgbColor(0x1FFFFFFFU));
  render_target_->FillRectangle(
      D2D1::RectF(x, cy - 5.5f, x + 1.0f, cy + 5.5f), brush_.Get());
  x += 9.0f;

  // Middle status dot + status label.
  D2D1_COLOR_F status_col = IslandMutedColor();
  std::wstring status_text = L"\u7A7A\u95F2";
  bool pulse_dot = false;
  if (snapshot_.confirm_count > 0) {
    status_col = StateColor("confirm");
    status_text =
        std::to_wstring(snapshot_.confirm_count) + L" \u5F85\u786E\u8BA4";
    pulse_dot = true;
  } else if (snapshot_.working_sessions > 0) {
    status_col = StateColor("working");
    status_text =
        std::to_wstring(snapshot_.working_sessions) + L" \u8FDB\u884C\u4E2D";
    pulse_dot = true;
  } else if (snapshot_.done_count > 0) {
    status_col = StateColor("done");
    status_text =
        std::to_wstring(snapshot_.done_count) + L" \u5DF2\u5B8C\u6210";
  }

  const float dot_r = pulse_dot ? 3.0f : 2.75f;
  if (pulse_dot) {
    brush_->SetColor(WithAlpha(status_col, 0.22f + 0.30f * pulse_t));
    render_target_->FillEllipse(
        D2D1::Ellipse(D2D1::Point2F(x + dot_r, cy), dot_r + 2.2f, dot_r + 2.2f),
        brush_.Get());
    brush_->SetColor(WithAlpha(status_col, 0.72f + 0.28f * pulse_t));
  } else {
    brush_->SetColor(status_col);
  }
  render_target_->FillEllipse(
      D2D1::Ellipse(D2D1::Point2F(x + dot_r, cy), dot_r, dot_r), brush_.Get());
  x += dot_r * 2.0f + 5.5f;

  if (right_cursor > x + 4.0f) {
    const D2D1_COLOR_F text_col =
        (snapshot_.confirm_count == 0 && snapshot_.working_sessions == 0 &&
         snapshot_.done_count == 0)
            ? IslandMutedColor()
            : IslandFgColor();
    DrawTextSingleLine(status_text, fmt_body_bold_.Get(),
                       LogicalRect{x, pill.top, right_cursor, pill.bottom},
                       text_col);
  }
}

void IslandWindow::DrawAnnounceContent(const LogicalRect& card, float /*alpha*/,
                                       float /*pulse_t*/) {
  const auto& ann = snapshot_.announcement;
  const D2D1_COLOR_F accent = StateColor(ann.state);
  const float cy = (card.top + card.bottom - 2.0f) * 0.5f;

  // Left circular agent/state badge (30x30).
  DrawAgentBadge(card.left + 12.0f, cy - 15.0f, 30.0f, ann.agent_slug,
                 ann.agent_short_code, accent, /*circle_style=*/true);

  // Small state indicator dot at bottom-right of circle.
  brush_->SetColor(accent);
  render_target_->FillEllipse(
      D2D1::Ellipse(D2D1::Point2F(card.left + 39.0f, cy + 12.0f), 5.0f, 5.0f),
      brush_.Get());
  brush_->SetColor(IslandBgColor());
  render_target_->DrawEllipse(
      D2D1::Ellipse(D2D1::Point2F(card.left + 39.0f, cy + 12.0f), 5.0f, 5.0f),
      brush_.Get(), 1.3f);

  // Right close icon (X).
  const float close_cx = card.right - 17.0f;
  brush_->SetColor(mouse_inside_ ? IslandSecondaryColor() : IslandMutedColor());
  render_target_->DrawLine(D2D1::Point2F(close_cx - 3.5f, cy - 3.5f),
                           D2D1::Point2F(close_cx + 3.5f, cy + 3.5f),
                           brush_.Get(), 1.35f);
  render_target_->DrawLine(D2D1::Point2F(close_cx + 3.5f, cy - 3.5f),
                           D2D1::Point2F(close_cx - 3.5f, cy + 3.5f),
                           brush_.Get(), 1.35f);

  const float text_left = card.left + 52.0f;
  const float text_right = card.right - 30.0f;

  // Row 1: state label (colored) + project/machine/agent.
  const std::wstring state_w = Utf8ToWide(ann.state_label);
  const float state_w_px =
      std::min(56.0f, MeasureTextWidth(state_w, fmt_small_bold_.Get()) + 2.0f);
  DrawTextSingleLine(
      state_w, fmt_small_bold_.Get(),
      LogicalRect{text_left, card.top + 9.0f, text_left + state_w_px,
                  card.top + 25.0f},
      accent);

  std::string meta = " \xC2\xB7 ";
  if (!ann.project_label.empty()) {
    meta += ann.project_label;
    meta += "  ";
  }
  meta += ann.machine_name;
  if (!ann.agent_label.empty()) {
    meta += " \xC2\xB7 ";
    meta += ann.agent_label;
  }
  DrawTextSingleLine(
      Utf8ToWide(meta), fmt_body_bold_.Get(),
      LogicalRect{text_left + state_w_px, card.top + 9.0f, text_right,
                  card.top + 25.0f},
      IslandFgColor());

  // Row 2: prompt with smooth marquee scroll when overflowing.
  const std::wstring prompt_w = Utf8ToWide(ann.prompt);
  const float avail_w = std::max(10.0f, text_right - text_left);
  const float full_w = MeasureTextWidth(prompt_w, fmt_small_.Get());
  const float elapsed =
      static_cast<float>(std::max(0.0, NowSeconds() - announce_start_sec_));
  const float dur = static_cast<float>(std::max(1.0, announce_duration_sec_));
  const float progress = std::clamp(elapsed / dur, 0.0f, 1.0f);

  if (!snapshot_.reduced_motion && full_w > avail_w + 4.0f && dwrite_factory_ &&
      fmt_small_) {
    const float overflow = full_w - avail_w + 16.0f;
    // Hold 12% at start, scroll smoothly across middle, hold at end.
    const float scroll_t = std::clamp((progress - 0.12f) / 0.76f, 0.0f, 1.0f);
    const float dx = -overflow * scroll_t;
    Microsoft::WRL::ComPtr<IDWriteTextLayout> marquee_layout;
    if (SUCCEEDED(dwrite_factory_->CreateTextLayout(
            prompt_w.c_str(), static_cast<UINT32>(prompt_w.size()),
            fmt_small_.Get(), full_w + 32.0f, 18.0f, &marquee_layout))) {
      marquee_layout->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
      render_target_->PushAxisAlignedClip(
          D2D1::RectF(text_left, card.top + 28.0f, text_right,
                      card.top + 46.0f),
          D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
      brush_->SetColor(IslandSecondaryColor());
      render_target_->DrawTextLayout(D2D1::Point2F(text_left + dx, card.top + 28.0f),
                                     marquee_layout.Get(), brush_.Get(),
                                     D2D1_DRAW_TEXT_OPTIONS_NONE);
      render_target_->PopAxisAlignedClip();
    }
  } else {
    DrawTextSingleLine(
        prompt_w, fmt_small_.Get(),
        LogicalRect{text_left, card.top + 28.0f, text_right, card.top + 46.0f},
        IslandSecondaryColor());
  }

  // Bottom shrinking countdown progress hairline.
  const float remain = std::clamp(1.0f - progress, 0.0f, 1.0f);
  const float track_l = card.left + 14.0f;
  const float track_r = card.right - 14.0f;
  const float track_w = std::max(0.0f, (track_r - track_l) * remain);
  if (track_w > 0.5f) {
    brush_->SetColor(WithAlpha(accent, 0.75f));
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(D2D1::RectF(track_l, card.bottom - 2.2f,
                                      track_l + track_w, card.bottom - 0.2f),
                          1.0f, 1.0f),
        brush_.Get());
  }
}

void IslandWindow::DrawCardContent(const LogicalRect& card, float /*alpha*/) {
  session_hit_rects_.clear();
  for (int i = 0; i < 4; ++i) {
    filter_tab_rects_[i] = LogicalRect{};
  }

  const bool has_sessions = !snapshot_.sessions.empty();
  const auto visible_sessions = FilteredSessions();

  // Stage accent color matching island_bar.dart.
  D2D1_COLOR_F stage_accent = ArgbColor(0xFF4AE4A2U);
  if (snapshot_.sprout_mood == "confirm") {
    stage_accent = StateColor("confirm");
  } else if (snapshot_.sprout_mood == "offline") {
    stage_accent = IslandMutedColor();
  } else if (snapshot_.sprout_stage == "bloom") {
    stage_accent = ArgbColor(0xFFFDE68AU);
  }

  // ── 1. Top Header (y: top + 11 .. top + 45) ──
  const float header_cy = card.top + 26.0f;
  DrawSproutOrBrandBadge(card.left + 26.0f, header_cy, 26.0f,
                         OnlineColor(snapshot_.connected),
                         snapshot_.sprout_enabled);

  // Right collapse button (26x26).
  collapse_btn_rect_ =
      LogicalRect{card.right - 36.0f, header_cy - 13.0f, card.right - 10.0f,
                  header_cy + 13.0f};
  if (hover_collapse_) {
    brush_->SetColor(IslandHighlightColor());
    render_target_->FillEllipse(
        D2D1::Ellipse(
            D2D1::Point2F((collapse_btn_rect_.left + collapse_btn_rect_.right) * 0.5f,
                          header_cy),
            13.0f, 13.0f),
        brush_.Get());
  }
  {
    const float cx = (collapse_btn_rect_.left + collapse_btn_rect_.right) * 0.5f;
    brush_->SetColor(hover_collapse_ ? IslandFgColor() : IslandMutedColor());
    render_target_->DrawLine(D2D1::Point2F(cx - 4.0f, header_cy + 1.5f),
                             D2D1::Point2F(cx, header_cy - 2.5f), brush_.Get(),
                             1.45f);
    render_target_->DrawLine(D2D1::Point2F(cx, header_cy - 2.5f),
                             D2D1::Point2F(cx + 4.0f, header_cy + 1.5f),
                             brush_.Get(), 1.45f);
  }

  // Right "主窗口" pill button (width 64, height 26).
  open_main_btn_rect_ =
      LogicalRect{collapse_btn_rect_.left - 70.0f, header_cy - 13.0f,
                  collapse_btn_rect_.left - 6.0f, header_cy + 13.0f};
  brush_->SetColor(hover_open_main_ ? IslandHighlightColor()
                                    : IslandElevatedColor());
  render_target_->FillRoundedRectangle(
      D2D1::RoundedRect(
          D2D1::RectF(open_main_btn_rect_.left, open_main_btn_rect_.top,
                      open_main_btn_rect_.right, open_main_btn_rect_.bottom),
          13.0f, 13.0f),
      brush_.Get());
  brush_->SetColor(ArgbColor(0x1AFFFFFFU));
  render_target_->DrawRoundedRectangle(
      D2D1::RoundedRect(
          D2D1::RectF(open_main_btn_rect_.left, open_main_btn_rect_.top,
                      open_main_btn_rect_.right, open_main_btn_rect_.bottom),
          13.0f, 13.0f),
      brush_.Get(), 0.7f);
  // Small open-in-new icon + "主窗口" label.
  {
    const float ix = open_main_btn_rect_.left + 10.0f;
    const float iy = header_cy - 4.0f;
    brush_->SetColor(IslandSecondaryColor());
    render_target_->DrawRectangle(D2D1::RectF(ix, iy + 1.5f, ix + 6.5f, iy + 8.0f),
                                  brush_.Get(), 1.0f);
    render_target_->DrawLine(D2D1::Point2F(ix + 3.5f, iy + 4.5f),
                             D2D1::Point2F(ix + 8.0f, iy), brush_.Get(), 1.0f);
    render_target_->DrawLine(D2D1::Point2F(ix + 5.0f, iy),
                             D2D1::Point2F(ix + 8.0f, iy), brush_.Get(), 1.0f);
    render_target_->DrawLine(D2D1::Point2F(ix + 8.0f, iy),
                             D2D1::Point2F(ix + 8.0f, iy + 3.0f), brush_.Get(),
                             1.0f);
  }
  DrawTextSingleLine(
      L"\u4E3B\u7A97\u53E3", fmt_small_bold_.Get(),
      LogicalRect{open_main_btn_rect_.left + 21.0f, open_main_btn_rect_.top,
                  open_main_btn_rect_.right - 7.0f, open_main_btn_rect_.bottom},
      IslandFgColor(), DWRITE_TEXT_ALIGNMENT_CENTER);

  // Title + sprout stage pill + subtitle.
  const float title_l = card.left + 48.0f;
  const float title_r = open_main_btn_rect_.left - 8.0f;
  DrawTextSingleLine(L"\u8F7B\u82BD", fmt_title_.Get(),
                     LogicalRect{title_l, card.top + 10.0f, title_l + 30.0f,
                                 card.top + 26.0f},
                     IslandFgColor());

  if (snapshot_.sprout_enabled && !snapshot_.sprout_stage_tag.empty()) {
    const std::wstring tag_str = Utf8ToWide(snapshot_.sprout_stage_tag);
    const float tag_tw = MeasureTextWidth(tag_str, fmt_tiny_bold_.Get());
    const float tag_l = title_l + 32.0f;
    const float tag_width =
        std::min(std::max(0.0f, title_r - tag_l), tag_tw + 12.0f);
    if (tag_width > 22.0f) {
      const LogicalRect tag_r{tag_l, card.top + 11.0f, tag_l + tag_width,
                              card.top + 25.5f};
      brush_->SetColor(WithAlpha(stage_accent, 0.14f));
      render_target_->FillRoundedRectangle(
          D2D1::RoundedRect(
              D2D1::RectF(tag_r.left, tag_r.top, tag_r.right, tag_r.bottom),
              7.25f, 7.25f),
          brush_.Get());
      brush_->SetColor(WithAlpha(stage_accent, 0.30f));
      render_target_->DrawRoundedRectangle(
          D2D1::RoundedRect(
              D2D1::RectF(tag_r.left, tag_r.top, tag_r.right, tag_r.bottom),
              7.25f, 7.25f),
          brush_.Get(), 0.65f);
      DrawTextSingleLine(tag_str, fmt_tiny_bold_.Get(), tag_r, stage_accent,
                         DWRITE_TEXT_ALIGNMENT_CENTER);
    }
  }

  std::wstring sub = std::to_wstring(snapshot_.online_machines) +
                     L" \u5728\u7EBF \u00B7 \u4ECA\u65E5 " +
                     Utf8ToWide(snapshot_.today_tokens_text);
  if (!snapshot_.today_cost_text.empty()) {
    sub += L" \u00B7 " + Utf8ToWide(snapshot_.today_cost_text);
  }
  DrawTextSingleLine(
      sub, fmt_small_.Get(),
      LogicalRect{title_l, card.top + 27.0f, title_r, card.top + 42.0f},
      IslandMutedColor());

  float y = card.top + 48.0f;

  // ── 2. Segmented Filter Bar (when sessions non-empty) ──
  if (has_sessions) {
    const LogicalRect trough{card.left + 12.0f, y, card.right - 12.0f,
                             y + 28.0f};
    brush_->SetColor(IslandElevatedColor());
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(
            D2D1::RectF(trough.left, trough.top, trough.right, trough.bottom),
            10.0f, 10.0f),
        brush_.Get());
    brush_->SetColor(IslandDividerColor());
    render_target_->DrawRoundedRectangle(
        D2D1::RoundedRect(
            D2D1::RectF(trough.left, trough.top, trough.right, trough.bottom),
            10.0f, 10.0f),
        brush_.Get(), 0.7f);

    const wchar_t* labels[4] = {
        L"\u5168\u90E8",      // 全部
        L"\u5F85\u786E\u8BA4",  // 待确认
        L"\u5DE5\u4F5C\u4E2D",  // 工作中
        L"\u5DF2\u5B8C\u6210",  // 已完成
    };
    const int counts[4] = {
        static_cast<int>(snapshot_.sessions.size()),
        snapshot_.confirm_count,
        snapshot_.working_count,
        snapshot_.done_count,
    };
    const D2D1_COLOR_F colors[4] = {
        IslandFgColor(),
        StateColor("confirm"),
        StateColor("working"),
        StateColor("done"),
    };

    const float inner_l = trough.left + 3.0f;
    const float tab_w = (trough.Width() - 6.0f) * 0.25f;
    for (int i = 0; i < 4; ++i) {
      const LogicalRect tab_r{inner_l + static_cast<float>(i) * tab_w,
                              trough.top + 3.0f,
                              inner_l + static_cast<float>(i + 1) * tab_w,
                              trough.bottom - 3.0f};
      filter_tab_rects_[i] = tab_r;
      const bool selected = (static_cast<int>(filter_tab_) == i);
      const bool hovered = (hover_filter_tab_ == i);
      if (selected || hovered) {
        brush_->SetColor(selected ? IslandHighlightColor()
                                  : WithAlpha(IslandHighlightColor(), 0.55f));
        render_target_->FillRoundedRectangle(
            D2D1::RoundedRect(
                D2D1::RectF(tab_r.left, tab_r.top, tab_r.right, tab_r.bottom),
                7.0f, 7.0f),
            brush_.Get());
        if (selected) {
          brush_->SetColor(ArgbColor(0x14FFFFFFU));
          render_target_->DrawRoundedRectangle(
              D2D1::RoundedRect(
                  D2D1::RectF(tab_r.left, tab_r.top, tab_r.right, tab_r.bottom),
                  7.0f, 7.0f),
              brush_.Get(), 0.7f);
        }
      }
      const std::wstring tab_text =
          std::wstring(labels[i]) + L" " + std::to_wstring(counts[i]);
      DrawTextSingleLine(
          tab_text, selected ? fmt_small_bold_.Get() : fmt_small_.Get(), tab_r,
          selected ? colors[i] : IslandMutedColor(),
          DWRITE_TEXT_ALIGNMENT_CENTER);
    }
    y += 37.0f;
  }

  // ── 3. Sprout progress divider hairline ──
  brush_->SetColor(IslandDividerColor());
  render_target_->FillRectangle(D2D1::RectF(card.left, y, card.right, y + 1.5f),
                                brush_.Get());
  if (snapshot_.sprout_enabled && snapshot_.connected) {
    const float frac =
        static_cast<float>(std::clamp(snapshot_.sprout_progress, 0.03, 1.0));
    const float prog_w = card.Width() * frac;
    D2D1_GRADIENT_STOP gs[2] = {
        {0.0f, WithAlpha(stage_accent, 0.30f)},
        {1.0f, WithAlpha(stage_accent, 0.85f)},
    };
    Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stops;
    Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> grad;
    if (SUCCEEDED(render_target_->CreateGradientStopCollection(
            gs, 2, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops)) &&
        SUCCEEDED(render_target_->CreateLinearGradientBrush(
            D2D1::LinearGradientBrushProperties(
                D2D1::Point2F(card.left, y),
                D2D1::Point2F(card.left + prog_w, y)),
            stops.Get(), &grad))) {
      render_target_->FillRectangle(
          D2D1::RectF(card.left, y, card.left + prog_w, y + 1.5f), grad.Get());
    }
  }
  y += 2.0f;

  // ── 4. Session List / Empty State ──
  list_viewport_rect_ =
      LogicalRect{card.left + 10.0f, y, card.right - 10.0f, card.bottom - 8.0f};

  if (visible_sessions.empty()) {
    max_list_scroll_y_ = 0.0f;
    list_scroll_y_ = 0.0f;
    const float mid_x =
        (list_viewport_rect_.left + list_viewport_rect_.right) * 0.5f;
    const float mid_y =
        (list_viewport_rect_.top + list_viewport_rect_.bottom) * 0.5f;
    if (!has_sessions && snapshot_.sprout_enabled) {
      DrawSproutOrBrandBadge(mid_x, mid_y - 20.0f, 36.0f,
                             D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f), true);
    }
    const std::wstring empty_title =
        has_sessions
            ? L"\u8BE5\u72B6\u6001\u4E0B\u6682\u65E0\u4F1A\u8BDD"
            : L"\u5F53\u524D\u6682\u65E0\u6D3B\u8DC3\u4F1A\u8BDD";
    DrawTextSingleLine(
        empty_title, fmt_body_bold_.Get(),
        LogicalRect{list_viewport_rect_.left, mid_y + 4.0f,
                    list_viewport_rect_.right, mid_y + 22.0f},
        IslandSecondaryColor(), DWRITE_TEXT_ALIGNMENT_CENTER);

    if (!has_sessions) {
      const std::wstring hint =
          (snapshot_.sprout_enabled && !snapshot_.sprout_hint_text.empty())
              ? Utf8ToWide(snapshot_.sprout_hint_text)
              : L"\u6709\u72B6\u6001\u53D8\u5316\u65F6\u4F1A\u81EA\u52A8\u5F39\u51FA\u63D0\u9192";
      DrawTextSingleLine(
          hint, fmt_small_.Get(),
          LogicalRect{list_viewport_rect_.left + 8.0f, mid_y + 23.0f,
                      list_viewport_rect_.right - 8.0f, mid_y + 39.0f},
          IslandMutedColor(), DWRITE_TEXT_ALIGNMENT_CENTER);
    }
    return;
  }

  const size_t item_count = std::min<size_t>(visible_sessions.size(), 8U);
  const float item_h = 48.0f;
  const float item_gap = 6.0f;
  const float top_pad = 8.0f;
  const float content_h = top_pad + static_cast<float>(item_count) * item_h +
                          static_cast<float>(item_count - 1) * item_gap + 4.0f;
  max_list_scroll_y_ =
      std::max(0.0f, content_h - list_viewport_rect_.Height());
  list_scroll_y_ = std::clamp(list_scroll_y_, 0.0f, max_list_scroll_y_);

  render_target_->PushAxisAlignedClip(
      D2D1::RectF(list_viewport_rect_.left, list_viewport_rect_.top,
                  list_viewport_rect_.right, list_viewport_rect_.bottom),
      D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);

  float row_y = list_viewport_rect_.top + top_pad - list_scroll_y_;
  for (size_t i = 0; i < item_count; ++i) {
    const IslandSessionItem* s = visible_sessions[i];
    const LogicalRect row_r{list_viewport_rect_.left, row_y,
                            list_viewport_rect_.right, row_y + item_h};
    if (row_r.bottom > list_viewport_rect_.top &&
        row_r.top < list_viewport_rect_.bottom) {
      session_hit_rects_.push_back(SessionHitRect{row_r, i});
      const bool is_confirm = (s->state == "confirm");
      const bool is_hover = (hover_session_idx_ == static_cast<int>(i));
      const D2D1_COLOR_F st_col = StateColor(s->state);

      brush_->SetColor(is_hover ? IslandHighlightColor()
                                : IslandElevatedColor());
      render_target_->FillRoundedRectangle(
          D2D1::RoundedRect(
              D2D1::RectF(row_r.left, row_r.top, row_r.right, row_r.bottom),
              11.0f, 11.0f),
          brush_.Get());
      brush_->SetColor(is_confirm ? WithAlpha(st_col, 0.36f)
                                  : IslandDividerColor());
      render_target_->DrawRoundedRectangle(
          D2D1::RoundedRect(
              D2D1::RectF(row_r.left, row_r.top, row_r.right, row_r.bottom),
              11.0f, 11.0f),
          brush_.Get(), 0.8f);

      // Left vertical status indicator bar.
      brush_->SetColor(st_col);
      render_target_->FillRoundedRectangle(
          D2D1::RoundedRect(D2D1::RectF(row_r.left + 9.0f, row_r.top + 10.0f,
                                        row_r.left + 11.5f,
                                        row_r.bottom - 10.0f),
                            1.25f, 1.25f),
          brush_.Get());

      // Agent badge (18x18).
      DrawAgentBadge(row_r.left + 19.0f, row_r.top + 15.0f, 18.0f, s->agent,
                     s->agent_short_code, st_col, /*circle_style=*/false);

      // Right chevron (>).
      const float r_chev_x = row_r.right - 13.0f;
      const float r_cy = (row_r.top + row_r.bottom) * 0.5f;
      brush_->SetColor(is_hover ? IslandSecondaryColor() : IslandMutedColor());
      render_target_->DrawLine(D2D1::Point2F(r_chev_x - 2.0f, r_cy - 3.5f),
                               D2D1::Point2F(r_chev_x + 1.5f, r_cy),
                               brush_.Get(), 1.3f);
      render_target_->DrawLine(D2D1::Point2F(r_chev_x + 1.5f, r_cy),
                               D2D1::Point2F(r_chev_x - 2.0f, r_cy + 3.5f),
                               brush_.Get(), 1.3f);

      const float tx_l = row_r.left + 44.0f;
      const float tx_r = row_r.right - 22.0f;

      // Top line: project + machine·agent (left), duration (right).
      const std::wstring dur_w = Utf8ToWide(s->duration_text);
      const float dur_w_px =
          dur_w.empty()
              ? 0.0f
              : std::min(46.0f, MeasureTextWidth(dur_w, fmt_small_.Get()) + 4.0f);
      if (dur_w_px > 0.0f) {
        DrawTextSingleLine(
            dur_w, fmt_small_.Get(),
            LogicalRect{tx_r - dur_w_px, row_r.top + 7.0f, tx_r,
                        row_r.top + 23.0f},
            IslandMutedColor(), DWRITE_TEXT_ALIGNMENT_TRAILING);
      }

      const float meta_r = tx_r - dur_w_px - (dur_w_px > 0.0f ? 4.0f : 0.0f);
      const std::wstring proj_w = Utf8ToWide(s->project_label);
      const float proj_w_px = std::min(
          (meta_r - tx_l) * 0.58f,
          MeasureTextWidth(proj_w, fmt_body_bold_.Get()) + 2.0f);
      DrawTextSingleLine(
          proj_w, fmt_body_bold_.Get(),
          LogicalRect{tx_l, row_r.top + 7.0f, tx_l + proj_w_px,
                      row_r.top + 23.0f},
          IslandFgColor());

      std::string sub_meta = s->machine_name;
      if (!s->agent_label.empty()) {
        if (!sub_meta.empty()) sub_meta += " \xC2\xB7 ";
        sub_meta += s->agent_label;
      }
      if (meta_r > tx_l + proj_w_px + 8.0f) {
        DrawTextSingleLine(
            Utf8ToWide(sub_meta), fmt_small_.Get(),
            LogicalRect{tx_l + proj_w_px + 6.0f, row_r.top + 7.5f, meta_r,
                        row_r.top + 23.0f},
            IslandMutedColor());
      }

      // Bottom line: colored stateLabel · prompt.
      const std::wstring st_w = Utf8ToWide(s->state_label);
      const float st_w_px =
          std::min(46.0f, MeasureTextWidth(st_w, fmt_small_bold_.Get()) + 2.0f);
      DrawTextSingleLine(
          st_w, fmt_small_bold_.Get(),
          LogicalRect{tx_l, row_r.top + 25.0f, tx_l + st_w_px,
                      row_r.top + 41.0f},
          st_col);

      const std::wstring prompt_line =
          L" \u00B7 " + Utf8ToWide(s->prompt);
      DrawTextSingleLine(
          prompt_line, fmt_small_.Get(),
          LogicalRect{tx_l + st_w_px, row_r.top + 25.0f, tx_r,
                      row_r.top + 41.0f},
          IslandSecondaryColor());
    }
    row_y += item_h + item_gap;
  }

  render_target_->PopAxisAlignedClip();
}

void IslandWindow::DrawSproutOrBrandBadge(float cx, float cy, float diameter,
                                          D2D1_COLOR_F dot_color,
                                          bool draw_sprout) {
  const float r = diameter * 0.5f;
  D2D1_COLOR_F bg_top = IslandElevatedColor();
  D2D1_COLOR_F bg_bot = IslandBgColor();
  if (draw_sprout) {
    PotBackdropColors(snapshot_.sprout_pot, &bg_top, &bg_bot);
  }

  // Circular obsidian/pot backdrop.
  D2D1_GRADIENT_STOP gs[2] = {{0.0f, bg_top}, {1.0f, bg_bot}};
  Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stops;
  Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> grad;
  if (SUCCEEDED(render_target_->CreateGradientStopCollection(
          gs, 2, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP, &stops)) &&
      SUCCEEDED(render_target_->CreateLinearGradientBrush(
          D2D1::LinearGradientBrushProperties(D2D1::Point2F(cx, cy - r),
                                              D2D1::Point2F(cx, cy + r)),
          stops.Get(), &grad))) {
    render_target_->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r),
                                grad.Get());
  } else {
    brush_->SetColor(bg_top);
    render_target_->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r),
                                brush_.Get());
  }
  brush_->SetColor(ArgbColor(0x24FFFFFFU));
  render_target_->DrawEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r),
                              brush_.Get(), 0.8f);

  bool drew_bitmap = false;
  if (draw_sprout && !snapshot_.sprout_asset_file.empty()) {
    ID2D1Bitmap* bmp =
        LoadAssetBitmap("assets/sprout/" + snapshot_.sprout_asset_file);
    if (bmp) {
      const float inset = diameter * 0.14f;
      render_target_->DrawBitmap(
          bmp,
          D2D1::RectF(cx - r + inset, cy - r + inset, cx + r - inset,
                      cy + r - inset),
          snapshot_.connected ? 1.0f : 0.45f,
          D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
      drew_bitmap = true;
    }
  }

  if (!drew_bitmap) {
    // Crisp vector sprout emblem fallback.
    const D2D1_COLOR_F leaf_col =
        snapshot_.connected ? ArgbColor(0xFF4AE4A2U) : IslandMutedColor();
    brush_->SetColor(leaf_col);
    render_target_->DrawLine(D2D1::Point2F(cx, cy + r * 0.42f),
                             D2D1::Point2F(cx, cy - r * 0.10f), brush_.Get(),
                             1.5f);
    render_target_->FillEllipse(
        D2D1::Ellipse(D2D1::Point2F(cx - r * 0.24f, cy - r * 0.12f),
                      r * 0.28f, r * 0.17f),
        brush_.Get());
    render_target_->FillEllipse(
        D2D1::Ellipse(D2D1::Point2F(cx + r * 0.24f, cy - r * 0.22f),
                      r * 0.28f, r * 0.17f),
        brush_.Get());
  }

  // Bottom-right connection dot if alpha > 0.
  if (dot_color.a > 0.01f) {
    const float dot_r = 3.3f;
    const float dx = cx + r - 2.2f;
    const float dy = cy + r - 2.2f;
    brush_->SetColor(dot_color);
    render_target_->FillEllipse(D2D1::Ellipse(D2D1::Point2F(dx, dy), dot_r, dot_r),
                                brush_.Get());
    brush_->SetColor(IslandBgColor());
    render_target_->DrawEllipse(D2D1::Ellipse(D2D1::Point2F(dx, dy), dot_r, dot_r),
                                brush_.Get(), 1.3f);
  }
}

void IslandWindow::DrawAgentBadge(float left, float top, float size,
                                  const std::string& agent_slug,
                                  const std::string& short_code,
                                  D2D1_COLOR_F accent, bool circle_style) {
  const float r = size * 0.5f;
  const float cx = left + r;
  const float cy = top + r;
  if (circle_style) {
    brush_->SetColor(WithAlpha(accent, 0.16f));
    render_target_->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r),
                                brush_.Get());
    brush_->SetColor(WithAlpha(accent, 0.38f));
    render_target_->DrawEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r),
                                brush_.Get(), 0.9f);
  } else {
    brush_->SetColor(ArgbColor(0x16FFFFFFU));
    render_target_->FillRoundedRectangle(
        D2D1::RoundedRect(D2D1::RectF(left, top, left + size, top + size),
                          5.0f, 5.0f),
        brush_.Get());
  }

  const std::string png_asset = AgentPngAssetIfAny(agent_slug);
  if (!png_asset.empty()) {
    ID2D1Bitmap* bmp = LoadAssetBitmap(png_asset);
    if (bmp) {
      const float pad = circle_style ? 6.0f : 2.0f;
      render_target_->DrawBitmap(
          bmp,
          D2D1::RectF(left + pad, top + pad, left + size - pad,
                      top + size - pad),
          1.0f, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
      return;
    }
  }

  const std::string code = short_code.empty() ? "AI" : short_code;
  DrawTextSingleLine(Utf8ToWide(code), fmt_tiny_bold_.Get(),
                     LogicalRect{left, top, left + size, top + size},
                     IslandFgColor(), DWRITE_TEXT_ALIGNMENT_CENTER);
}

void IslandWindow::DrawTextSingleLine(const std::wstring& text,
                                      IDWriteTextFormat* fmt,
                                      const LogicalRect& rect,
                                      D2D1_COLOR_F color,
                                      DWRITE_TEXT_ALIGNMENT align) {
  if (!dwrite_factory_ || !fmt || !render_target_ || !brush_ || text.empty() ||
      rect.Empty()) {
    return;
  }
  Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
  if (FAILED(dwrite_factory_->CreateTextLayout(
          text.c_str(), static_cast<UINT32>(text.size()), fmt, rect.Width(),
          rect.Height(), &layout))) {
    return;
  }
  layout->SetTextAlignment(align);
  brush_->SetColor(color);
  render_target_->DrawTextLayout(D2D1::Point2F(rect.left, rect.top),
                                 layout.Get(), brush_.Get(),
                                 D2D1_DRAW_TEXT_OPTIONS_CLIP);
}

float IslandWindow::MeasureTextWidth(const std::wstring& text,
                                     IDWriteTextFormat* fmt) {
  if (!dwrite_factory_ || !fmt || text.empty()) return 0.0f;
  Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
  if (FAILED(dwrite_factory_->CreateTextLayout(
          text.c_str(), static_cast<UINT32>(text.size()), fmt, 4000.0f, 40.0f,
          &layout))) {
    return 0.0f;
  }
  DWRITE_TEXT_METRICS metrics{};
  if (FAILED(layout->GetMetrics(&metrics))) return 0.0f;
  return metrics.widthIncludingTrailingWhitespace;
}

std::wstring IslandWindow::ResolveAssetFullPath(
    const std::string& relative_asset_path) const {
  if (relative_asset_path.empty() || exe_dir_.empty()) return L"";
  std::wstring rel = Utf8ToWide(relative_asset_path);
  std::replace(rel.begin(), rel.end(), L'/', L'\\');
  const std::wstring candidates[2] = {
      exe_dir_ + L"\\data\\flutter_assets\\" + rel,
      exe_dir_ + L"\\" + rel,
  };
  for (const auto& path : candidates) {
    const DWORD attrs = ::GetFileAttributesW(path.c_str());
    if (attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
      return path;
    }
  }
  return L"";
}

ID2D1Bitmap* IslandWindow::LoadAssetBitmap(
    const std::string& relative_asset_path) {
  if (relative_asset_path.empty() || !render_target_ || !wic_factory_) {
    return nullptr;
  }
  auto it = bitmap_cache_.find(relative_asset_path);
  if (it != bitmap_cache_.end()) {
    return it->second.Get();
  }

  // Insert empty slot first so missing assets are never re-checked every frame.
  auto& slot = bitmap_cache_[relative_asset_path];
  const std::wstring full_path = ResolveAssetFullPath(relative_asset_path);
  if (full_path.empty()) return nullptr;

  Microsoft::WRL::ComPtr<IWICBitmapDecoder> decoder;
  if (FAILED(wic_factory_->CreateDecoderFromFilename(
          full_path.c_str(), nullptr, GENERIC_READ,
          WICDecodeMetadataCacheOnLoad, &decoder))) {
    return nullptr;
  }
  Microsoft::WRL::ComPtr<IWICBitmapFrameDecode> frame;
  if (FAILED(decoder->GetFrame(0, &frame))) return nullptr;

  Microsoft::WRL::ComPtr<IWICFormatConverter> converter;
  if (FAILED(wic_factory_->CreateFormatConverter(&converter))) return nullptr;
  if (FAILED(converter->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA,
                                   WICBitmapDitherTypeNone, nullptr, 0.0f,
                                   WICBitmapPaletteTypeCustom))) {
    return nullptr;
  }

  render_target_->CreateBitmapFromWicBitmap(converter.Get(), nullptr, &slot);
  return slot.Get();
}

std::vector<const IslandSessionItem*> IslandWindow::FilteredSessions() const {
  std::vector<const IslandSessionItem*> out;
  out.reserve(snapshot_.sessions.size());
  for (const auto& s : snapshot_.sessions) {
    if (filter_tab_ == FilterTab::kAll ||
        (filter_tab_ == FilterTab::kConfirm && s.state == "confirm") ||
        (filter_tab_ == FilterTab::kWorking && s.state == "working") ||
        (filter_tab_ == FilterTab::kDone && s.state == "done")) {
      out.push_back(&s);
    }
  }
  return out;
}

void IslandWindow::ScheduleHoverCollapseTimer(UINT delay_ms) {
  if (!hwnd_) return;
  ::SetTimer(hwnd_, kCollapseTimerId, delay_ms, nullptr);
}

void IslandWindow::ScheduleCardCollapseTimer(UINT delay_ms) {
  if (!hwnd_) return;
  ::SetTimer(hwnd_, kCollapseTimerId, delay_ms, nullptr);
}

void IslandWindow::CancelCollapseTimer() {
  if (!hwnd_) return;
  ::KillTimer(hwnd_, kCollapseTimerId);
}

void IslandWindow::FinishAnnouncement(bool dismissed) {
  if (announcement_finished_notified_) return;
  announcement_finished_notified_ = true;
  active_announcement_id_.clear();
  snapshot_.has_announcement = false;
  SetPhase(Phase::kHover, /*snap_immediately=*/snapshot_.reduced_motion);
  if (!mouse_inside_) {
    ScheduleHoverCollapseTimer(3000U);
  }
  if (callbacks_.on_announcement_finished) {
    callbacks_.on_announcement_finished(dismissed);
  }
}

void IslandWindow::HandleMouseMove(int phys_x, int phys_y) {
  mouse_x_ = static_cast<float>(phys_x) / static_cast<float>(scale_);
  mouse_y_ = static_cast<float>(phys_y) / static_cast<float>(scale_);

  if (!tracking_mouse_ && hwnd_) {
    TRACKMOUSEEVENT tme{};
    tme.cbSize = sizeof(tme);
    tme.dwFlags = TME_LEAVE;
    tme.hwndTrack = hwnd_;
    if (::TrackMouseEvent(&tme)) {
      tracking_mouse_ = true;
    }
  }

  const bool was_inside = mouse_inside_;
  mouse_inside_ = true;

  if (phase_ == Phase::kStrip && target_visible_) {
    CancelCollapseTimer();
    SetPhase(Phase::kHover, /*snap_immediately=*/snapshot_.reduced_motion);
    return;
  }

  if (phase_ == Phase::kHover && !was_inside) {
    CancelCollapseTimer();
  }

  if (phase_ == Phase::kCard) {
    // Keep card alive while actively interacting; refresh idle timeout.
    ScheduleCardCollapseTimer(10000U);

    const bool next_open = open_main_btn_rect_.Contains(mouse_x_, mouse_y_);
    const bool next_col = collapse_btn_rect_.Contains(mouse_x_, mouse_y_);
    int next_tab = -1;
    for (int i = 0; i < 4; ++i) {
      if (filter_tab_rects_[i].Contains(mouse_x_, mouse_y_)) {
        next_tab = i;
        break;
      }
    }
    int next_sess = -1;
    if (list_viewport_rect_.Contains(mouse_x_, mouse_y_)) {
      for (const auto& hr : session_hit_rects_) {
        if (hr.rect.Contains(mouse_x_, mouse_y_)) {
          next_sess = static_cast<int>(hr.visible_index);
          break;
        }
      }
    }

    if (next_open != hover_open_main_ || next_col != hover_collapse_ ||
        next_tab != hover_filter_tab_ || next_sess != hover_session_idx_) {
      hover_open_main_ = next_open;
      hover_collapse_ = next_col;
      hover_filter_tab_ = next_tab;
      hover_session_idx_ = next_sess;
      RenderFrame();
    }
  }
}

void IslandWindow::HandleMouseLeave() {
  tracking_mouse_ = false;
  mouse_inside_ = false;
  mouse_x_ = -1000.0f;
  mouse_y_ = -1000.0f;

  if (phase_ == Phase::kHover) {
    ScheduleHoverCollapseTimer(450U);
  } else if (phase_ == Phase::kCard) {
    const bool had_hover = hover_open_main_ || hover_collapse_ ||
                           hover_filter_tab_ >= 0 || hover_session_idx_ >= 0;
    hover_open_main_ = false;
    hover_collapse_ = false;
    hover_filter_tab_ = -1;
    hover_session_idx_ = -1;
    if (had_hover) {
      RenderFrame();
    }
    ScheduleCardCollapseTimer(4000U);
  }
}

void IslandWindow::HandleLeftClick(int phys_x, int phys_y) {
  const float x = static_cast<float>(phys_x) / static_cast<float>(scale_);
  const float y = static_cast<float>(phys_y) / static_cast<float>(scale_);

  if (phase_ == Phase::kAnnounce) {
    FinishAnnouncement(/*dismissed=*/true);
    return;
  }

  if (phase_ == Phase::kStrip || phase_ == Phase::kHover) {
    CancelCollapseTimer();
    SetPhase(Phase::kCard, /*snap_immediately=*/snapshot_.reduced_motion);
    ScheduleCardCollapseTimer(10000U);
    return;
  }

  if (phase_ == Phase::kCard) {
    if (open_main_btn_rect_.Contains(x, y)) {
      if (callbacks_.on_open_main) {
        callbacks_.on_open_main();
      }
      return;
    }
    if (collapse_btn_rect_.Contains(x, y)) {
      SetPhase(Phase::kHover, /*snap_immediately=*/snapshot_.reduced_motion);
      if (!mouse_inside_) {
        ScheduleHoverCollapseTimer(3000U);
      }
      return;
    }
    for (int i = 0; i < 4; ++i) {
      if (filter_tab_rects_[i].Contains(x, y)) {
        filter_tab_ = static_cast<FilterTab>(i);
        list_scroll_y_ = 0.0f;
        ScheduleCardCollapseTimer(10000U);
        RenderFrame();
        return;
      }
    }
    if (list_viewport_rect_.Contains(x, y)) {
      const auto visible = FilteredSessions();
      for (const auto& hr : session_hit_rects_) {
        if (hr.rect.Contains(x, y) && hr.visible_index < visible.size()) {
          const IslandSessionItem* item = visible[hr.visible_index];
          if (callbacks_.on_open_session) {
            callbacks_.on_open_session(item->machine_id, item->agent,
                                       item->session_id);
          }
          return;
        }
      }
    }
    // Clicking blank area of the card collapses smoothly back to hover capsule.
    SetPhase(Phase::kHover, /*snap_immediately=*/snapshot_.reduced_motion);
    ScheduleHoverCollapseTimer(3000U);
  }
}

void IslandWindow::HandleMouseWheel(int delta) {
  if (phase_ != Phase::kCard || max_list_scroll_y_ <= 0.0f) return;
  const float step = (static_cast<float>(-delta) / 120.0f) * 36.0f;
  const float next = std::clamp(list_scroll_y_ + step, 0.0f, max_list_scroll_y_);
  if (std::fabs(next - list_scroll_y_) > 0.1f) {
    list_scroll_y_ = next;
    ScheduleCardCollapseTimer(10000U);
    RenderFrame();
  }
}

LRESULT CALLBACK IslandWindow::WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                       LPARAM lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    if (cs) {
      ::SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    }
    return ::DefWindowProcW(hwnd, message, wparam, lparam);
  }
  auto* self =
      reinterpret_cast<IslandWindow*>(::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (!self) {
    return ::DefWindowProcW(hwnd, message, wparam, lparam);
  }
  return self->HandleMessage(hwnd, message, wparam, lparam);
}

LRESULT IslandWindow::HandleMessage(HWND hwnd, UINT message, WPARAM wparam,
                                    LPARAM lparam) noexcept {
  switch (message) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;

    case WM_SETCURSOR: {
      const bool clickable =
          (phase_ == Phase::kStrip || phase_ == Phase::kHover ||
           phase_ == Phase::kAnnounce || hover_open_main_ || hover_collapse_ ||
           hover_filter_tab_ >= 0 || hover_session_idx_ >= 0);
      ::SetCursor(::LoadCursorW(nullptr, clickable ? IDC_HAND : IDC_ARROW));
      return TRUE;
    }

    case WM_MOUSEMOVE:
      HandleMouseMove(static_cast<int>(static_cast<short>(LOWORD(lparam))),
                      static_cast<int>(static_cast<short>(HIWORD(lparam))));
      return 0;

    case WM_MOUSELEAVE:
      HandleMouseLeave();
      return 0;

    case WM_LBUTTONUP:
      HandleLeftClick(static_cast<int>(static_cast<short>(LOWORD(lparam))),
                      static_cast<int>(static_cast<short>(HIWORD(lparam))));
      return 0;

    case WM_MOUSEWHEEL:
      HandleMouseWheel(static_cast<int>(GET_WHEEL_DELTA_WPARAM(wparam)));
      return 0;

    case WM_TIMER:
      if (wparam == kAnimTimerId) {
        StepAnimation();
        return 0;
      }
      if (wparam == kCollapseTimerId) {
        CancelCollapseTimer();
        if (phase_ == Phase::kCard) {
          SetPhase(Phase::kHover, /*snap_immediately=*/snapshot_.reduced_motion);
          if (!mouse_inside_) {
            ScheduleHoverCollapseTimer(3000U);
          }
        } else if (phase_ == Phase::kHover && !mouse_inside_) {
          SetPhase(Phase::kStrip, /*snap_immediately=*/snapshot_.reduced_motion);
        }
        return 0;
      }
      break;

    case WM_DISPLAYCHANGE:
    case WM_DPICHANGED:
      HandleDisplayEnvironmentChanged();
      return 0;

    case WM_SETTINGCHANGE:
      if (wparam == SPI_SETWORKAREA) {
        HandleDisplayEnvironmentChanged();
      }
      return 0;

    case WM_NCDESTROY:
      ::SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
      if (hwnd_ == hwnd) {
        hwnd_ = nullptr;
      }
      break;
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}
