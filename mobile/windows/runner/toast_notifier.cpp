#include "toast_notifier.h"

#include <knownfolders.h>
#include <objbase.h>
#include <propsys.h>
#include <propvarutil.h>
#include <roapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <windows.data.xml.dom.h>
#include <windows.foundation.h>
#include <windows.ui.notifications.h>
#include <winstring.h>
#include <wrl/client.h>

#include <atomic>
#include <cstdio>
#include <cwchar>
#include <deque>
#include <mutex>
#include <new>
#include <string>
#include <vector>

namespace {

using Microsoft::WRL::ComPtr;
namespace WinNotif = ABI::Windows::UI::Notifications;
namespace WinXml = ABI::Windows::Data::Xml::Dom;

using ToastActivatedHandler = ABI::Windows::Foundation::ITypedEventHandler<
    WinNotif::ToastNotification*, IInspectable*>;

// System.AppUserModel.ID = {9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}, pid 5.
// Defined explicitly to avoid INITGUID linkage order fragility.
constexpr PROPERTYKEY kPkeyAppUserModelId = {
    {0x9F4C2855,
     0x9F79,
     0x4B39,
     {0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3}},
    5};

constexpr wchar_t kAppDisplayName[] = L"\u8F7B\u82BD";
constexpr size_t kMaxTrackedToasts = 64;
constexpr size_t kMaxPendingActivations = 64;
constexpr size_t kMaxToastTagLen = 16;

class ScopedHString {
 public:
  ScopedHString() = default;
  ~ScopedHString() { Reset(); }
  ScopedHString(const ScopedHString&) = delete;
  ScopedHString& operator=(const ScopedHString&) = delete;

  HRESULT Set(const wchar_t* text, UINT32 length) {
    Reset();
    return ::WindowsCreateString(text, length, &value_);
  }

  HRESULT Set(const std::wstring& text) {
    return Set(text.c_str(), static_cast<UINT32>(text.size()));
  }

  HSTRING Get() const { return value_; }

 private:
  void Reset() {
    if (value_ != nullptr) {
      ::WindowsDeleteString(value_);
      value_ = nullptr;
    }
  }

  HSTRING value_ = nullptr;
};

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return L"";
  }
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return L"";
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        wide.data(), needed);
  return wide;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) {
    return "";
  }
  const int needed = ::WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0,
      nullptr, nullptr);
  if (needed <= 0) {
    return "";
  }
  std::string utf8(static_cast<size_t>(needed), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        utf8.data(), needed, nullptr, nullptr);
  return utf8;
}

std::string FormatHr(const char* stage, HRESULT hr) {
  char buf[96];
  std::snprintf(buf, sizeof(buf), "%s failed (0x%08lX)", stage,
                static_cast<unsigned long>(hr));
  return std::string(buf);
}

std::wstring EscapeXml(const std::wstring& raw) {
  std::wstring out;
  out.reserve(raw.size() + 16);
  for (wchar_t ch : raw) {
    // Drop XML 1.0 illegal control characters so LoadXml never rejects agent
    // prompts containing stray terminal control codes.
    if (ch < 0x20 && ch != L'\t' && ch != L'\n' && ch != L'\r') {
      continue;
    }
    switch (ch) {
      case L'&':
        out.append(L"&amp;");
        break;
      case L'<':
        out.append(L"&lt;");
        break;
      case L'>':
        out.append(L"&gt;");
        break;
      case L'"':
        out.append(L"&quot;");
        break;
      case L'\'':
        out.append(L"&apos;");
        break;
      default:
        out.push_back(ch);
        break;
    }
  }
  return out;
}

std::wstring ClampToken(const std::wstring& value, size_t max_len) {
  if (value.size() <= max_len) {
    return value;
  }
  return value.substr(0, max_len);
}

std::wstring GetCurrentExecutablePath() {
  std::wstring buffer(MAX_PATH, L'\0');
  while (buffer.size() <= 32768) {
    const DWORD written = ::GetModuleFileNameW(
        nullptr, buffer.data(), static_cast<DWORD>(buffer.size()));
    if (written == 0) {
      return L"";
    }
    if (written < buffer.size() - 1) {
      buffer.resize(static_cast<size_t>(written));
      return buffer;
    }
    buffer.resize(buffer.size() * 2);
  }
  return L"";
}

bool FileExists(const std::wstring& path) {
  if (path.empty()) {
    return false;
  }
  const DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

void WriteRegistryAumidMetadata(const std::wstring& exe_dir) {
  std::wstring key_path = L"Software\\Classes\\AppUserModelId\\";
  key_path.append(kQingyaAppUserModelId);

  HKEY key = nullptr;
  const LSTATUS created = ::RegCreateKeyExW(
      HKEY_CURRENT_USER, key_path.c_str(), 0, nullptr, 0, KEY_SET_VALUE,
      nullptr, &key, nullptr);
  if (created != ERROR_SUCCESS || key == nullptr) {
    return;
  }

  const DWORD display_bytes =
      static_cast<DWORD>((std::wcslen(kAppDisplayName) + 1) * sizeof(wchar_t));
  ::RegSetValueExW(key, L"DisplayName", 0, REG_SZ,
                   reinterpret_cast<const BYTE*>(kAppDisplayName),
                   display_bytes);

  if (!exe_dir.empty()) {
    const std::wstring icon_path =
        exe_dir + L"\\data\\flutter_assets\\assets\\icons\\app_icon.ico";
    if (FileExists(icon_path)) {
      const DWORD icon_bytes =
          static_cast<DWORD>((icon_path.size() + 1) * sizeof(wchar_t));
      ::RegSetValueExW(key, L"IconUri", 0, REG_SZ,
                       reinterpret_cast<const BYTE*>(icon_path.c_str()),
                       icon_bytes);
    }
  }

  ::RegCloseKey(key);
}

std::wstring GetKnownFolderPathString(REFKNOWNFOLDERID folder_id) {
  PWSTR raw_path = nullptr;
  if (FAILED(::SHGetKnownFolderPath(folder_id, 0, nullptr, &raw_path)) ||
      raw_path == nullptr) {
    return L"";
  }
  std::wstring path(raw_path);
  ::CoTaskMemFree(raw_path);
  return path;
}

bool ShortcutMatchesAumidAndOptionalTarget(
    const std::wstring& lnk_path,
    const std::wstring* expected_target) {
  ComPtr<IShellLinkW> shell_link;
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&shell_link)))) {
    return false;
  }
  ComPtr<IPersistFile> persist_file;
  if (FAILED(shell_link.As(&persist_file)) ||
      FAILED(persist_file->Load(lnk_path.c_str(), STGM_READ))) {
    return false;
  }
  ComPtr<IPropertyStore> prop_store;
  if (FAILED(shell_link.As(&prop_store))) {
    return false;
  }
  PROPVARIANT pv;
  ::PropVariantInit(&pv);
  bool matches = false;
  if (SUCCEEDED(prop_store->GetValue(kPkeyAppUserModelId, &pv))) {
    if (pv.vt == VT_LPWSTR && pv.pwszVal != nullptr &&
        std::wcscmp(pv.pwszVal, kQingyaAppUserModelId) == 0) {
      matches = true;
    }
    ::PropVariantClear(&pv);
  }
  if (!matches) {
    return false;
  }
  if (expected_target != nullptr && !expected_target->empty()) {
    constexpr int kTargetPathCap = 4096;
    wchar_t target_buf[kTargetPathCap] = {};
    if (FAILED(shell_link->GetPath(target_buf, kTargetPathCap, nullptr,
                                   SLGP_RAWPATH)) ||
        target_buf[0] == L'\0') {
      return false;
    }
    if (::_wcsicmp(target_buf, expected_target->c_str()) != 0) {
      return false;
    }
  }
  return true;
}

bool HasInstalledStartMenuShortcut(const std::wstring& programs_dir) {
  if (programs_dir.empty()) {
    return false;
  }
  static constexpr const wchar_t* kInstallerCandidates[] = {
      L"\\Qingya\\Qingya.lnk",
      L"\\Qingya\\\u8F7B\u82BD.lnk",
      L"\\\u8F7B\u82BD\\\u8F7B\u82BD.lnk",
      L"\\\u8F7B\u82BD\\Qingya.lnk",
      L"\\\u8F7B\u82BD.lnk",
  };
  for (const wchar_t* rel : kInstallerCandidates) {
    const std::wstring candidate = programs_dir + rel;
    if (FileExists(candidate) &&
        ShortcutMatchesAumidAndOptionalTarget(candidate, nullptr)) {
      return true;
    }
  }
  return false;
}

void EnsureStartMenuShortcut(const std::wstring& exe_path,
                             const std::wstring& exe_dir) {
  if (exe_path.empty()) {
    return;
  }
  const std::wstring user_programs =
      GetKnownFolderPathString(FOLDERID_Programs);
  if (user_programs.empty()) {
    return;
  }
  const std::wstring common_programs =
      GetKnownFolderPathString(FOLDERID_CommonPrograms);

  // Skip creating a duplicate "<Programs>\Qingya.lnk" when an installer
  // shortcut ("Qingya.lnk" or "轻芽.lnk") already carries the right AUMID.
  if (HasInstalledStartMenuShortcut(user_programs) ||
      HasInstalledStartMenuShortcut(common_programs)) {
    return;
  }

  // Dev / portable run: reuse existing "<Programs>\Qingya.lnk" when its AUMID
  // and executable target already match; otherwise create/update it and notify
  // Windows Shell so ToastNotificationManager picks it up immediately.
  const std::wstring dev_shortcut = user_programs + L"\\Qingya.lnk";
  if (FileExists(dev_shortcut) &&
      ShortcutMatchesAumidAndOptionalTarget(dev_shortcut, &exe_path)) {
    return;
  }

  ComPtr<IShellLinkW> shell_link;
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&shell_link)))) {
    return;
  }
  shell_link->SetPath(exe_path.c_str());
  if (!exe_dir.empty()) {
    shell_link->SetWorkingDirectory(exe_dir.c_str());
  }
  shell_link->SetIconLocation(exe_path.c_str(), 0);
  shell_link->SetDescription(kAppDisplayName);

  ComPtr<IPropertyStore> prop_store;
  if (SUCCEEDED(shell_link.As(&prop_store))) {
    PROPVARIANT pv;
    ::PropVariantInit(&pv);
    if (SUCCEEDED(::InitPropVariantFromString(kQingyaAppUserModelId, &pv))) {
      prop_store->SetValue(kPkeyAppUserModelId, pv);
      prop_store->Commit();
      ::PropVariantClear(&pv);
    }
  }

  ComPtr<IPersistFile> persist_file;
  if (SUCCEEDED(shell_link.As(&persist_file)) &&
      SUCCEEDED(persist_file->Save(dev_shortcut.c_str(), TRUE))) {
    ::SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
  }
}

// Thread-safe bounded queue delivering in-process WinRT toast activation
// callbacks back to the Flutter UI thread. Note: in-process add_Activated
// handles clicks while Qingya is running (including tray/island mode);
// cold-launch activation after process exit would require an out-of-proc COM
// INotificationActivationCallback LocalServer.
struct ActivationBridge {
  explicit ActivationBridge(HWND target) : hwnd(target) {}

  void Enqueue(std::string payload) {
    HWND notify_hwnd = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex);
      if (!alive || hwnd == nullptr) {
        return;
      }
      while (pending.size() >= kMaxPendingActivations) {
        pending.pop_front();
      }
      pending.push_back(std::move(payload));
      notify_hwnd = hwnd;
    }
    ::PostMessageW(notify_hwnd, kWmQingyaToastActivated, 0, 0);
  }

  std::vector<std::string> Drain() {
    std::vector<std::string> out;
    std::lock_guard<std::mutex> lock(mutex);
    out.reserve(pending.size());
    while (!pending.empty()) {
      out.push_back(std::move(pending.front()));
      pending.pop_front();
    }
    return out;
  }

  void Close() {
    std::lock_guard<std::mutex> lock(mutex);
    alive = false;
    hwnd = nullptr;
    pending.clear();
  }

  std::mutex mutex;
  HWND hwnd = nullptr;
  bool alive = true;
  std::deque<std::string> pending;
};

class ToastActivatedCallback final : public ToastActivatedHandler,
                                     public IAgileObject {
 public:
  ToastActivatedCallback(std::shared_ptr<ActivationBridge> bridge,
                         std::string fallback_payload)
      : bridge_(std::move(bridge)),
        fallback_payload_(std::move(fallback_payload)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) {
      return E_POINTER;
    }
    if (riid == __uuidof(IUnknown) || riid == __uuidof(ToastActivatedHandler)) {
      *ppv = static_cast<ToastActivatedHandler*>(this);
      AddRef();
      return S_OK;
    }
    if (riid == __uuidof(IAgileObject)) {
      *ppv = static_cast<IAgileObject*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(
        ref_count_.fetch_add(1, std::memory_order_relaxed) + 1);
  }

  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG remaining = static_cast<ULONG>(
        ref_count_.fetch_sub(1, std::memory_order_acq_rel) - 1);
    if (remaining == 0) {
      delete this;
    }
    return remaining;
  }

  HRESULT STDMETHODCALLTYPE Invoke(WinNotif::IToastNotification* /*sender*/,
                                   IInspectable* args) override {
    std::string payload = fallback_payload_;
    if (args != nullptr) {
      ComPtr<WinNotif::IToastActivatedEventArgs> activated_args;
      if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&activated_args))) &&
          activated_args != nullptr) {
        HSTRING hstr_args = nullptr;
        if (SUCCEEDED(activated_args->get_Arguments(&hstr_args)) &&
            hstr_args != nullptr) {
          UINT32 len = 0;
          const wchar_t* raw = ::WindowsGetStringRawBuffer(hstr_args, &len);
          if (raw != nullptr && len > 0) {
            std::string parsed = WideToUtf8(std::wstring(raw, len));
            if (!parsed.empty()) {
              payload = std::move(parsed);
            }
          }
          ::WindowsDeleteString(hstr_args);
        }
      }
    }
    if (bridge_) {
      bridge_->Enqueue(std::move(payload));
    }
    return S_OK;
  }

 private:
  std::atomic<ULONG> ref_count_{1};
  std::shared_ptr<ActivationBridge> bridge_;
  std::string fallback_payload_;
};

struct TrackedToast {
  std::wstring key;
  ComPtr<WinNotif::IToastNotification> toast;
  EventRegistrationToken token{};
};

std::wstring BuildToastXml(const ToastRequest& req) {
  const std::wstring title = EscapeXml(Utf8ToWide(req.title));
  const std::wstring body = EscapeXml(Utf8ToWide(req.body));
  const std::wstring attribution = EscapeXml(Utf8ToWide(req.attribution));
  const std::wstring launch = EscapeXml(Utf8ToWide(req.payload));

  std::wstring xml;
  xml.reserve(title.size() + body.size() + attribution.size() + launch.size() +
              256);
  xml.append(L"<toast");
  if (!launch.empty()) {
    xml.append(L" launch=\"");
    xml.append(launch);
    xml.append(L"\"");
  }
  xml.append(L"><visual><binding template=\"ToastGeneric\">");
  xml.append(L"<text>");
  xml.append(title);
  xml.append(L"</text>");
  if (!body.empty()) {
    xml.append(L"<text>");
    xml.append(body);
    xml.append(L"</text>");
  }
  if (!attribution.empty()) {
    xml.append(L"<text placement=\"attribution\">");
    xml.append(attribution);
    xml.append(L"</text>");
  }
  xml.append(L"</binding></visual>");
  if (req.silent) {
    xml.append(L"<audio silent=\"true\"/>");
  }
  xml.append(L"</toast>");
  return xml;
}

}  // namespace

struct ToastNotifier::Impl {
  explicit Impl(HWND target_hwnd)
      : bridge(std::make_shared<ActivationBridge>(target_hwnd)) {}

  ~Impl() { Shutdown(); }

  bool EnsureInitialized(std::string* error_out) {
    if (!ro_attempted) {
      ro_attempted = true;
      const HRESULT ro_hr = ::RoInitialize(RO_INIT_SINGLETHREADED);
      if (ro_hr == S_OK || ro_hr == S_FALSE) {
        ro_initialized = true;
      } else if (ro_hr != RPC_E_CHANGED_MODE) {
        if (error_out) {
          *error_out = FormatHr("RoInitialize", ro_hr);
        }
        return false;
      }
    }

    if (!registration_done) {
      registration_done = true;
      ::SetCurrentProcessExplicitAppUserModelID(kQingyaAppUserModelId);
      const std::wstring exe_path = GetCurrentExecutablePath();
      std::wstring exe_dir;
      const size_t slash = exe_path.find_last_of(L'\\');
      if (slash != std::wstring::npos && slash > 0) {
        exe_dir = exe_path.substr(0, slash);
      }
      WriteRegistryAumidMetadata(exe_dir);
      EnsureStartMenuShortcut(exe_path, exe_dir);
    }

    if (notifier == nullptr) {
      ScopedHString manager_class;
      HRESULT hr = manager_class.Set(
          RuntimeClass_Windows_UI_Notifications_ToastNotificationManager,
          static_cast<UINT32>(std::wcslen(
              RuntimeClass_Windows_UI_Notifications_ToastNotificationManager)));
      if (FAILED(hr)) {
        if (error_out) *error_out = FormatHr("HSTRING manager class", hr);
        return false;
      }

      ComPtr<WinNotif::IToastNotificationManagerStatics> manager;
      hr = ::RoGetActivationFactory(manager_class.Get(), IID_PPV_ARGS(&manager));
      if (FAILED(hr) || manager == nullptr) {
        if (error_out) *error_out = FormatHr("ToastNotificationManager", hr);
        return false;
      }

      ScopedHString aumid;
      hr = aumid.Set(
          kQingyaAppUserModelId,
          static_cast<UINT32>(std::wcslen(kQingyaAppUserModelId)));
      if (FAILED(hr)) {
        if (error_out) *error_out = FormatHr("HSTRING AUMID", hr);
        return false;
      }

      hr = manager->CreateToastNotifierWithId(aumid.Get(), &notifier);
      if (FAILED(hr) || notifier == nullptr) {
        if (error_out) *error_out = FormatHr("CreateToastNotifierWithId", hr);
        return false;
      }
    }

    return true;
  }

  void TrackToast(const std::wstring& key,
                  ComPtr<WinNotif::IToastNotification> toast,
                  EventRegistrationToken token) {
    if (!key.empty()) {
      for (auto it = active_toasts.begin(); it != active_toasts.end(); ++it) {
        if (it->key == key) {
          if (it->toast != nullptr) {
            it->toast->remove_Activated(it->token);
          }
          active_toasts.erase(it);
          break;
        }
      }
    }
    while (active_toasts.size() >= kMaxTrackedToasts) {
      auto& oldest = active_toasts.front();
      if (oldest.toast != nullptr) {
        oldest.toast->remove_Activated(oldest.token);
      }
      active_toasts.pop_front();
    }
    active_toasts.push_back(TrackedToast{key, std::move(toast), token});
  }

  void Shutdown() {
    if (bridge) {
      bridge->Close();
    }
    for (auto& entry : active_toasts) {
      if (entry.toast != nullptr) {
        entry.toast->remove_Activated(entry.token);
      }
    }
    active_toasts.clear();
    notifier.Reset();
    if (ro_initialized) {
      ro_initialized = false;
      ::RoUninitialize();
    }
  }

  std::shared_ptr<ActivationBridge> bridge;
  bool ro_attempted = false;
  bool ro_initialized = false;
  bool registration_done = false;
  ComPtr<WinNotif::IToastNotifier> notifier;
  std::deque<TrackedToast> active_toasts;
};

ToastNotifier::ToastNotifier(HWND target_hwnd)
    : impl_(std::make_unique<Impl>(target_hwnd)) {}

ToastNotifier::~ToastNotifier() = default;

bool ToastNotifier::Show(const ToastRequest& req, std::string* error_out) {
  if (!impl_ || !impl_->EnsureInitialized(error_out)) {
    return false;
  }

  // 1. Build and parse ToastGeneric XML into WinRT XmlDocument.
  ScopedHString xml_class;
  HRESULT hr = xml_class.Set(
      RuntimeClass_Windows_Data_Xml_Dom_XmlDocument,
      static_cast<UINT32>(
          std::wcslen(RuntimeClass_Windows_Data_Xml_Dom_XmlDocument)));
  if (FAILED(hr)) {
    if (error_out) *error_out = FormatHr("HSTRING XmlDocument", hr);
    return false;
  }

  ComPtr<IInspectable> inspectable;
  hr = ::RoActivateInstance(xml_class.Get(), &inspectable);
  if (FAILED(hr) || inspectable == nullptr) {
    if (error_out) *error_out = FormatHr("RoActivateInstance(XmlDocument)", hr);
    return false;
  }

  ComPtr<WinXml::IXmlDocument> xml_doc;
  hr = inspectable.As(&xml_doc);
  if (FAILED(hr) || xml_doc == nullptr) {
    if (error_out) *error_out = FormatHr("QI IXmlDocument", hr);
    return false;
  }

  ComPtr<WinXml::IXmlDocumentIO> xml_io;
  hr = xml_doc.As(&xml_io);
  if (FAILED(hr) || xml_io == nullptr) {
    if (error_out) *error_out = FormatHr("QI IXmlDocumentIO", hr);
    return false;
  }

  const std::wstring xml_text = BuildToastXml(req);
  ScopedHString hstr_xml;
  hr = hstr_xml.Set(xml_text);
  if (FAILED(hr)) {
    if (error_out) *error_out = FormatHr("HSTRING toast XML", hr);
    return false;
  }

  hr = xml_io->LoadXml(hstr_xml.Get());
  if (FAILED(hr)) {
    if (error_out) *error_out = FormatHr("LoadXml", hr);
    return false;
  }

  // 2. Construct ToastNotification and configure Tag / Group / SuppressPopup.
  ScopedHString toast_class;
  hr = toast_class.Set(
      RuntimeClass_Windows_UI_Notifications_ToastNotification,
      static_cast<UINT32>(std::wcslen(
          RuntimeClass_Windows_UI_Notifications_ToastNotification)));
  if (FAILED(hr)) {
    if (error_out) *error_out = FormatHr("HSTRING ToastNotification", hr);
    return false;
  }

  ComPtr<WinNotif::IToastNotificationFactory> toast_factory;
  hr = ::RoGetActivationFactory(toast_class.Get(), IID_PPV_ARGS(&toast_factory));
  if (FAILED(hr) || toast_factory == nullptr) {
    if (error_out) *error_out = FormatHr("IToastNotificationFactory", hr);
    return false;
  }

  ComPtr<WinNotif::IToastNotification> toast;
  hr = toast_factory->CreateToastNotification(xml_doc.Get(), &toast);
  if (FAILED(hr) || toast == nullptr) {
    if (error_out) *error_out = FormatHr("CreateToastNotification", hr);
    return false;
  }

  const std::wstring wide_tag = ClampToken(Utf8ToWide(req.tag), kMaxToastTagLen);
  const std::wstring wide_group =
      ClampToken(Utf8ToWide(req.group), kMaxToastTagLen);

  ComPtr<WinNotif::IToastNotification2> toast2;
  if (SUCCEEDED(toast.As(&toast2)) && toast2 != nullptr) {
    if (!wide_tag.empty()) {
      ScopedHString hstr_tag;
      if (SUCCEEDED(hstr_tag.Set(wide_tag))) {
        toast2->put_Tag(hstr_tag.Get());
      }
    }
    if (!wide_group.empty()) {
      ScopedHString hstr_group;
      if (SUCCEEDED(hstr_group.Set(wide_group))) {
        toast2->put_Group(hstr_group.Get());
      }
    }
    toast2->put_SuppressPopup(static_cast<::boolean>(req.silent ? 1 : 0));
  }

  // 3. Attach agile activation handler and retain toast instance in bounded
  //    storage so clicking from Action Center still wakes up Flutter.
  ComPtr<ToastActivatedHandler> handler;
  handler.Attach(new (std::nothrow)
                     ToastActivatedCallback(impl_->bridge, req.payload));
  EventRegistrationToken token{};
  bool has_handler = false;
  if (handler != nullptr) {
    if (SUCCEEDED(toast->add_Activated(handler.Get(), &token))) {
      has_handler = true;
    }
  }

  hr = impl_->notifier->Show(toast.Get());
  if (FAILED(hr)) {
    if (has_handler) {
      toast->remove_Activated(token);
    }
    if (error_out) *error_out = FormatHr("IToastNotifier::Show", hr);
    return false;
  }

  if (has_handler) {
    std::wstring track_key;
    if (!wide_tag.empty()) {
      track_key = wide_group + L"\x1f" + wide_tag;
    }
    impl_->TrackToast(track_key, std::move(toast), token);
  }
  return true;
}

std::vector<std::string> ToastNotifier::DrainActivations() {
  if (!impl_ || !impl_->bridge) {
    return {};
  }
  return impl_->bridge->Drain();
}

void ToastNotifier::Shutdown() {
  if (impl_) {
    impl_->Shutdown();
  }
}
