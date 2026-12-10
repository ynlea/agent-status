#ifndef RUNNER_ISLAND_WINDOW_H_
#define RUNNER_ISLAND_WINDOW_H_

#include <windows.h>

#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

struct IslandSessionItem {
  std::string machine_id;
  std::string machine_name;
  std::string agent;
  std::string agent_short_code;
  std::string agent_label;
  std::string session_id;
  std::string project_label;
  std::string state;        // confirm | working | done | idle
  std::string state_label;  // 待确认 | 工作中 | 已完成 | 空闲
  std::string prompt;
  std::string duration_text;
};

struct IslandAnnouncementData {
  std::string id;
  std::string session_key;
  std::string state;
  std::string state_label;
  std::string machine_name;
  std::string agent_slug;
  std::string agent_short_code;
  std::string agent_label;
  std::string project_label;
  std::string prompt;
  int duration_seconds = 10;
};

struct IslandSnapshot {
  bool enabled = false;
  bool reduced_motion = false;
  bool connected = false;
  int online_machines = 0;
  int working_sessions = 0;
  int confirm_count = 0;
  int working_count = 0;
  int done_count = 0;
  std::string today_tokens_text = "—";
  std::string today_cost_text;
  bool sprout_enabled = true;
  std::string sprout_stage = "seed";
  int sprout_stage_level = 1;
  std::string sprout_stage_tag;
  std::string sprout_hint_text;
  double sprout_progress = 0.0;
  std::string sprout_asset_file;
  std::string sprout_mood = "idle";
  std::string sprout_pot = "terracotta";
  bool has_announcement = false;
  IslandAnnouncementData announcement;
  std::vector<IslandSessionItem> sessions;
};

struct IslandCallbacks {
  std::function<void()> on_open_main;
  std::function<void(const std::string& machine_id,
                     const std::string& agent,
                     const std::string& session_id)>
      on_open_session;
  std::function<void(bool dismissed)> on_announcement_finished;
};

// Independent top-most, non-activating Win32 layered window for the Dynamic
// Island. Uses a fixed transparent canvas backed by Direct2D + DirectWrite +
// UpdateLayeredWindow so:
//   1. Main Flutter window never mutates styles or unmounts its widget tree.
//   2. Morphing between strip / hover / announce / card never resizes the HWND.
//   3. All transparent pixels outside the active pill/card have alpha == 0 and
//      pass mouse hover/click/scroll straight through across processes.
class IslandWindow {
 public:
  IslandWindow();
  ~IslandWindow();

  IslandWindow(const IslandWindow&) = delete;
  IslandWindow& operator=(const IslandWindow&) = delete;

  bool Create(const IslandCallbacks& callbacks);
  void Destroy();

  void UpdateSnapshot(const IslandSnapshot& snapshot);
  void SetVisible(bool visible, HMONITOR preferred_monitor);
  void ResetPresentation();
  void HandleDisplayEnvironmentChanged();

  bool IsVisible() const { return target_visible_; }
  HWND GetHandle() const { return hwnd_; }

 private:
  enum class Phase {
    kStrip = 0,
    kHover = 1,
    kAnnounce = 2,
    kCard = 3,
  };

  enum class FilterTab {
    kAll = 0,
    kConfirm = 1,
    kWorking = 2,
    kDone = 3,
  };

  struct LogicalRect {
    float left = 0.0f;
    float top = 0.0f;
    float right = 0.0f;
    float bottom = 0.0f;

    bool Contains(float x, float y) const {
      return x >= left && x <= right && y >= top && y <= bottom;
    }
    float Width() const { return right - left; }
    float Height() const { return bottom - top; }
    bool Empty() const { return right <= left || bottom <= top; }
  };

  struct SessionHitRect {
    LogicalRect rect;
    size_t visible_index = 0;
  };

  static LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                  LPARAM lparam) noexcept;
  LRESULT HandleMessage(HWND hwnd, UINT message, WPARAM wparam,
                        LPARAM lparam) noexcept;

  bool EnsureGraphicsResources();
  void ReleaseTargetResources();
  bool EnsureBackbuffer(int phys_w, int phys_h);
  void ReleaseBackbuffer();

  void AnchorToMonitor(HMONITOR preferred_monitor);
  void UpdatePhaseTargets(bool snap_immediately);
  void SetPhase(Phase next_phase, bool snap_immediately);
  void StartAnimationTimer();
  void StopAnimationTimerIfIdle();
  bool NeedsContinuousAnimation() const;
  void StepAnimation();
  void RenderFrame();

  void DrawStripContent(const LogicalRect& pill, float content_alpha,
                        float pulse_t);
  void DrawHoverContent(const LogicalRect& pill, float content_alpha,
                        float pulse_t);
  void DrawAnnounceContent(const LogicalRect& card, float content_alpha,
                           float pulse_t);
  void DrawCardContent(const LogicalRect& card, float content_alpha);

  void DrawSproutOrBrandBadge(float cx, float cy, float diameter,
                              D2D1_COLOR_F dot_color, bool draw_sprout);
  void DrawAgentBadge(float left, float top, float size,
                      const std::string& agent_slug,
                      const std::string& short_code, D2D1_COLOR_F accent,
                      bool circle_style);
  void DrawTextSingleLine(const std::wstring& text, IDWriteTextFormat* fmt,
                          const LogicalRect& rect, D2D1_COLOR_F color,
                          DWRITE_TEXT_ALIGNMENT align =
                              DWRITE_TEXT_ALIGNMENT_LEADING);
  float MeasureTextWidth(const std::wstring& text, IDWriteTextFormat* fmt);

  ID2D1Bitmap* LoadAssetBitmap(const std::string& relative_asset_path);
  std::wstring ResolveAssetFullPath(const std::string& relative_asset_path) const;

  void HandleMouseMove(int phys_x, int phys_y);
  void HandleMouseLeave();
  void HandleLeftClick(int phys_x, int phys_y);
  void HandleMouseWheel(int delta);
  void ScheduleHoverCollapseTimer(UINT delay_ms);
  void ScheduleCardCollapseTimer(UINT delay_ms);
  void CancelCollapseTimer();
  void FinishAnnouncement(bool dismissed);

  std::vector<const IslandSessionItem*> FilteredSessions() const;
  LogicalRect CurrentPillRect() const;
  void TargetGeometryForPhase(Phase phase, float* out_w, float* out_h,
                              float* out_top, float* out_radius) const;
  double NowSeconds() const;

  HWND hwnd_ = nullptr;
  bool class_registered_ = false;
  IslandCallbacks callbacks_;
  IslandSnapshot snapshot_;

  // Anchor monitor and physical canvas state.
  std::wstring monitor_device_;
  RECT monitor_work_{};
  double scale_ = 1.0;
  int phys_x_ = 0;
  int phys_y_ = 0;
  int phys_w_ = 0;
  int phys_h_ = 0;

  // Premultiplied 32-bit BGRA layered backbuffer.
  HDC mem_dc_ = nullptr;
  HBITMAP dib_bitmap_ = nullptr;
  HBITMAP old_bitmap_ = nullptr;
  void* dib_bits_ = nullptr;
  int dib_w_ = 0;
  int dib_h_ = 0;

  // Direct2D / DirectWrite / WIC resources.
  Microsoft::WRL::ComPtr<ID2D1Factory> d2d_factory_;
  Microsoft::WRL::ComPtr<ID2D1DCRenderTarget> render_target_;
  Microsoft::WRL::ComPtr<IDWriteFactory> dwrite_factory_;
  Microsoft::WRL::ComPtr<IWICImagingFactory> wic_factory_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_title_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_body_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_body_bold_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_small_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_small_bold_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> fmt_tiny_bold_;
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> brush_;
  Microsoft::WRL::ComPtr<ID2D1Layer> clip_layer_;
  std::map<std::string, Microsoft::WRL::ComPtr<ID2D1Bitmap>> bitmap_cache_;
  std::wstring exe_dir_;

  // Animation & interaction state.
  bool target_visible_ = false;
  bool window_shown_ = false;
  float visibility_alpha_ = 0.0f;
  float visibility_slide_y_ = -10.0f;
  Phase phase_ = Phase::kStrip;
  Phase visual_content_phase_ = Phase::kStrip;
  float content_alpha_ = 1.0f;

  // Spring physics state for pill geometry (in logical DIPs).
  float cur_w_ = 96.0f;
  float cur_h_ = 10.0f;
  float cur_top_ = 3.0f;
  float cur_radius_ = 5.0f;
  float vel_w_ = 0.0f;
  float vel_h_ = 0.0f;
  float vel_top_ = 0.0f;
  float vel_radius_ = 0.0f;

  float target_w_ = 96.0f;
  float target_h_ = 10.0f;
  float target_top_ = 3.0f;
  float target_radius_ = 5.0f;

  // Timing.
  LARGE_INTEGER qpc_freq_{};
  double last_tick_sec_ = 0.0;
  double pulse_origin_sec_ = 0.0;
  double announce_start_sec_ = 0.0;
  double announce_duration_sec_ = 10.0;
  std::string active_announcement_id_;
  bool announcement_finished_notified_ = false;
  bool anim_timer_active_ = false;

  // Hover & card interactive controls.
  bool mouse_inside_ = false;
  bool tracking_mouse_ = false;
  float mouse_x_ = -1000.0f;
  float mouse_y_ = -1000.0f;
  FilterTab filter_tab_ = FilterTab::kAll;
  float list_scroll_y_ = 0.0f;
  float max_list_scroll_y_ = 0.0f;

  // Cached hit rectangles (logical DIPs, updated during DrawCardContent).
  LogicalRect open_main_btn_rect_{};
  LogicalRect collapse_btn_rect_{};
  LogicalRect filter_tab_rects_[4]{};
  LogicalRect list_viewport_rect_{};
  std::vector<SessionHitRect> session_hit_rects_;
  bool hover_open_main_ = false;
  bool hover_collapse_ = false;
  int hover_filter_tab_ = -1;
  int hover_session_idx_ = -1;
};

#endif  // RUNNER_ISLAND_WINDOW_H_
