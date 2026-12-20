// baocode-plugin-sandbox.exe: the offline preflight launcher of the community
// model plugin host on Windows x64/arm64.
//
// Arguments, fixed by the caller (lib/models/plugins/windows_plugin_sandbox.dart):
//   1. trusted Node executable (an absolute local drive path)
//   2. the application's bundled host.mjs (an absolute local drive path)
//   3. the reviewed unpacked plugin package directory (absolute local drive path)
//   4. the plugin version (major.minor.patch)
//   5. the site (qoder or qoder-cn)
//
// The helper refuses on any doubt and never falls back to a bare Node process.
// It copies only package.json, opencode.mjs and index.mjs from the package
// directory, verifies the copied Node executable against the pinned Node
// release digest, then creates a temporary random AppContainer profile (no
// capabilities) and starts Node suspended inside it and a job object that
// allows one process with kill-on-close. The profile is deleted by RAII when
// the child exits or launch fails. Only our three standard pipes are
// inherited. The isolated copies live in a fresh per-run private directory
// whose protected DACL is set when the directory is created, allowing only the
// current user and SYSTEM full control plus read/execute (never write) to this
// run's AppContainer SID. Existing directories and files keep their ACLs. Node
// runs with --permission and read access only to the copied host and package.

#include <windows.h>
#include <accctrl.h>
#include <aclapi.h>
#include <bcrypt.h>
#include <userenv.h>

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr int kExitFailure = 2;
constexpr uint64_t kMaxRuntimeBytes = 512ull * 1024ull * 1024ull;
constexpr uint64_t kMaxPackageFileBytes = 16ull * 1024ull * 1024ull;
constexpr DWORD kIoBufferBytes = 64 * 1024;

#if defined(_M_ARM64)
constexpr wchar_t kPinnedRuntimeSha256[] =
    L"d195496fd982b3eb399836039a4e94a110c887aa500d33ac3e4c0a4f347de096";
#elif defined(_M_X64)
constexpr wchar_t kPinnedRuntimeSha256[] =
    L"48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e";
#else
#error "baocode-plugin-sandbox supports Windows x64 and arm64 only"
#endif

void write_stderr(const std::string& line) {
  const HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
  if (err == nullptr || err == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  WriteFile(err, line.data(), static_cast<DWORD>(line.size()), &written,
            nullptr);
}

void report(const char* stage) {
  write_stderr(std::string("baocode-plugin-sandbox: ") + stage + "\n");
}

void report_error(const char* stage, DWORD error) {
  write_stderr(std::string("baocode-plugin-sandbox: ") + stage +
               " (win32=" + std::to_string(error) + ")\n");
}

DWORD HResultToWin32(HRESULT result) {
  if (FAILED(result) && HRESULT_FACILITY(result) == FACILITY_WIN32) {
    return static_cast<DWORD>(HRESULT_CODE(result));
  }
  return static_cast<DWORD>(result);
}

class Handle {
 public:
  Handle() = default;
  explicit Handle(HANDLE value) : value_(value) {}
  ~Handle() { reset(); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;

  Handle(Handle&& other) noexcept : value_(other.release()) {}
  Handle& operator=(Handle&& other) noexcept {
    reset(other.release());
    return *this;
  }

  HANDLE get() const { return value_; }
  explicit operator bool() const {
    return value_ != nullptr && value_ != INVALID_HANDLE_VALUE;
  }
  HANDLE release() {
    const HANDLE value = value_;
    value_ = nullptr;
    return value;
  }
  void reset(HANDLE value = nullptr) {
    if (value_ != nullptr && value_ != INVALID_HANDLE_VALUE) CloseHandle(value_);
    value_ = value;
  }

 private:
  HANDLE value_ = nullptr;
};

struct CreatedPaths {
  std::vector<std::wstring> files;
  std::vector<std::wstring> directories;

  CreatedPaths() = default;
  CreatedPaths(const CreatedPaths&) = delete;
  CreatedPaths& operator=(const CreatedPaths&) = delete;

  ~CreatedPaths() { Cleanup(); }

  void AddFile(const std::wstring& path) { files.push_back(path); }
  void AddDirectory(const std::wstring& path) { directories.push_back(path); }

  // Only the fixed files and directories created for this run are removed, in
  // reverse creation order. Nothing is enumerated or has its attributes
  // changed, so unexpected entries are never touched.
  void Cleanup() {
    for (auto it = files.rbegin(); it != files.rend(); ++it) {
      DeleteFileW(it->c_str());
    }
    files.clear();
    for (auto it = directories.rbegin(); it != directories.rend(); ++it) {
      RemoveDirectoryW(it->c_str());
    }
    directories.clear();
  }
};

bool ValidVersion(const std::wstring& version) {
  int parts = 0;
  size_t start = 0;
  for (;;) {
    const size_t dot = version.find(L'.', start);
    const size_t end = dot == std::wstring::npos ? version.size() : dot;
    if (end == start) return false;
    if (end - start > 1 && version[start] == L'0') return false;
    for (size_t i = start; i < end; ++i) {
      if (version[i] < L'0' || version[i] > L'9') return false;
    }
    ++parts;
    if (dot == std::wstring::npos) break;
    start = dot + 1;
    if (parts > 3) return false;
  }
  return parts == 3;
}

bool IsReservedDeviceSegment(const std::wstring& segment) {
  const size_t dot = segment.find(L'.');
  std::wstring base =
      dot == std::wstring::npos ? segment : segment.substr(0, dot);
  for (wchar_t& c : base) {
    if (c >= L'a' && c <= L'z') {
      c = static_cast<wchar_t>(c - L'a' + L'A');
    }
  }
  if (base == L"CON" || base == L"PRN" || base == L"AUX" || base == L"NUL") {
    return true;
  }
  return base.size() == 4 &&
         (base.compare(0, 3, L"COM") == 0 ||
          base.compare(0, 3, L"LPT") == 0) &&
         base[3] >= L'1' && base[3] <= L'9';
}

// Accepts only a canonical local drive path below the drive root: no mapped
// network drive, UNC, device namespace, stream colon, relative segment,
// duplicate separator, reserved device segment, trailing dot/space segment or
// character Windows would reinterpret. Trailing separators are removed.
bool CanonicalDrivePath(const std::wstring& raw, std::wstring& out) {
  if (raw.empty() || raw.size() > 32000) return false;
  for (const wchar_t c : raw) {
    if (c < 0x20 || c == 0x7f) return false;
  }
  if (raw.size() < 3) return false;
  const wchar_t drive = raw[0];
  const bool alpha = (drive >= L'A' && drive <= L'Z') ||
                     (drive >= L'a' && drive <= L'z');
  if (!alpha || raw[1] != L':' || (raw[2] != L'\\' && raw[2] != L'/')) {
    return false;
  }
  const wchar_t upper_drive = (drive >= L'a' && drive <= L'z')
                                  ? static_cast<wchar_t>(drive - L'a' + L'A')
                                  : drive;
  const wchar_t drive_root[4] = {upper_drive, L':', L'\\', L'\0'};
  if (GetDriveTypeW(drive_root) == DRIVE_REMOTE) return false;
  std::wstring path;
  path.reserve(raw.size());
  path.push_back(drive);
  path.push_back(L':');
  path.push_back(L'\\');
  for (size_t i = 3; i < raw.size(); ++i) {
    wchar_t c = raw[i];
    if (c == L'/') c = L'\\';
    if (c == L':' || c == L'<' || c == L'>' || c == L'"' || c == L'|' ||
        c == L'?' || c == L'*') {
      return false;
    }
    path.push_back(c);
  }
  while (path.size() > 3 && path.back() == L'\\') path.pop_back();
  if (path.size() <= 3) return false;

  size_t start = 3;
  while (start <= path.size()) {
    const size_t next = path.find(L'\\', start);
    const size_t end = next == std::wstring::npos ? path.size() : next;
    if (end == start) return false;
    const size_t length = end - start;
    if (length == 1 && path[start] == L'.') return false;
    if (length == 2 && path[start] == L'.' && path[start + 1] == L'.') {
      return false;
    }
    if (path[end - 1] == L'.' || path[end - 1] == L' ') return false;
    if (IsReservedDeviceSegment(path.substr(start, length))) return false;
    if (next == std::wstring::npos) break;
    start = next + 1;
  }
  out = std::move(path);
  return true;
}

enum class PathState { ok, missing, reparse };

PathState CheckAncestors(const std::wstring& path) {
  const std::wstring root(path, 0, 3);
  DWORD attributes = GetFileAttributesW(root.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) return PathState::missing;
  if ((attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return PathState::reparse;
  size_t position = 3;
  while (position < path.size()) {
    const size_t next = path.find(L'\\', position);
    const size_t end = next == std::wstring::npos ? path.size() : next;
    const std::wstring prefix(path, 0, end);
    attributes = GetFileAttributesW(prefix.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES) return PathState::missing;
    if ((attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      return PathState::reparse;
    }
    if (next == std::wstring::npos) break;
    position = next + 1;
  }
  return PathState::ok;
}

bool OpenSourceFile(const std::wstring& path,
                    uint64_t max_bytes,
                    Handle& out,
                    uint64_t* size_out) {
  Handle file(CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                          OPEN_EXISTING,
                          FILE_FLAG_OPEN_REPARSE_POINT |
                              FILE_FLAG_SEQUENTIAL_SCAN,
                          nullptr));
  if (!file) return false;
  if (GetFileType(file.get()) != FILE_TYPE_DISK) return false;
  BY_HANDLE_FILE_INFORMATION info = {};
  if (!GetFileInformationByHandle(file.get(), &info)) return false;
  if ((info.dwFileAttributes &
       (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
    return false;
  }
  LARGE_INTEGER size = {};
  if (!GetFileSizeEx(file.get(), &size) || size.QuadPart < 0) return false;
  const uint64_t bytes = static_cast<uint64_t>(size.QuadPart);
  if (bytes > max_bytes) return false;
  *size_out = bytes;
  out = std::move(file);
  return true;
}

bool OpenSourceDirectory(const std::wstring& path, Handle& out) {
  Handle dir(CreateFileW(path.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
                         FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                         FILE_FLAG_BACKUP_SEMANTICS |
                             FILE_FLAG_OPEN_REPARSE_POINT,
                         nullptr));
  if (!dir) return false;
  BY_HANDLE_FILE_INFORMATION info = {};
  if (!GetFileInformationByHandle(dir.get(), &info)) return false;
  if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) return false;
  if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return false;
  out = std::move(dir);
  return true;
}

bool ValidatePackageLayout(const std::wstring& directory) {
  WIN32_FIND_DATAW data = {};
  const std::wstring pattern = directory + L"\\*";
  HANDLE find = FindFirstFileW(pattern.c_str(), &data);
  if (find == INVALID_HANDLE_VALUE) return false;
  bool manifest = false;
  bool opencode = false;
  bool index = false;
  bool ok = true;
  do {
    const std::wstring name(data.cFileName);
    if (name == L"." || name == L"..") continue;
    if ((data.dwFileAttributes &
         (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
      ok = false;
      break;
    }
    if (name == L"package.json") {
      manifest = true;
    } else if (name == L"opencode.mjs") {
      opencode = true;
    } else if (name == L"index.mjs") {
      index = true;
    } else if (name == L"LICENSE-CLIProxyAPI") {
      // Reviewed alongside the package, but not copied into the sandbox.
    } else {
      ok = false;
      break;
    }
  } while (FindNextFileW(find, &data));
  const DWORD last_error = GetLastError();
  FindClose(find);
  return ok && last_error == ERROR_NO_MORE_FILES && manifest && opencode &&
         index;
}

bool RandomBytes(BYTE* out, ULONG length) {
  return BCRYPT_SUCCESS(
      BCryptGenRandom(nullptr, out, length, BCRYPT_USE_SYSTEM_PREFERRED_RNG));
}

std::wstring RandomHex(size_t bytes) {
  std::vector<BYTE> random(bytes);
  if (!RandomBytes(random.data(), static_cast<ULONG>(random.size()))) {
    return std::wstring();
  }
  static const wchar_t kHex[] = L"0123456789abcdef";
  std::wstring text;
  text.reserve(bytes * 2);
  for (const BYTE byte : random) {
    text.push_back(kHex[byte >> 4]);
    text.push_back(kHex[byte & 0x0f]);
  }
  return text;
}

class AppContainerProfile {
 public:
  AppContainerProfile() = default;
  ~AppContainerProfile() { Delete(); }
  AppContainerProfile(const AppContainerProfile&) = delete;
  AppContainerProfile& operator=(const AppContainerProfile&) = delete;

  bool Create() {
    const HRESULT already_exists = HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS);
    for (int attempt = 0; attempt < 8; ++attempt) {
      const std::wstring suffix = RandomHex(16);
      if (suffix.empty()) {
        report_error("CreateAppContainerProfile random name", GetLastError());
        return false;
      }
      const std::wstring name = L"BaoCodePlugin" + suffix;
      PSID sid = nullptr;
      const HRESULT result = CreateAppContainerProfile(
          name.c_str(), name.c_str(), L"Baocode temporary plugin sandbox",
          nullptr, 0, &sid);
      if (SUCCEEDED(result) && sid != nullptr) {
        name_ = name;
        sid_ = sid;
        active_ = true;
        return true;
      }
      if (sid != nullptr) FreeSid(sid);
      if (result == already_exists) {
        // Never reuse or delete a profile that already had this name.
        continue;
      }
      report_error("CreateAppContainerProfile",
                   SUCCEEDED(result)
                       ? static_cast<DWORD>(ERROR_INVALID_DATA)
                       : HResultToWin32(result));
      return false;
    }
    report_error("CreateAppContainerProfile",
                 static_cast<DWORD>(ERROR_ALREADY_EXISTS));
    return false;
  }

  void Delete() {
    if (active_) {
      const HRESULT result = DeleteAppContainerProfile(name_.c_str());
      active_ = false;
      if (FAILED(result)) {
        report_error("DeleteAppContainerProfile", HResultToWin32(result));
      }
    }
    if (sid_ != nullptr) {
      FreeSid(sid_);
      sid_ = nullptr;
    }
    name_.clear();
  }

  PSID get() const { return sid_; }

 private:
  std::wstring name_;
  PSID sid_ = nullptr;
  bool active_ = false;
};

bool CurrentUserSid(std::vector<BYTE>& storage, PSID& sid_out) {
  HANDLE raw_token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw_token)) {
    report_error("OpenProcessToken", GetLastError());
    return false;
  }
  Handle token(raw_token);
  DWORD length = 0;
  if (!GetTokenInformation(token.get(), TokenUser, nullptr, 0, &length) &&
      GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
    report_error("GetTokenInformation", GetLastError());
    return false;
  }
  if (length == 0) {
    report("current user SID unavailable");
    return false;
  }
  storage.resize(length);
  if (!GetTokenInformation(token.get(), TokenUser, storage.data(), length,
                           &length)) {
    report_error("GetTokenInformation", GetLastError());
    return false;
  }
  const TOKEN_USER* user = reinterpret_cast<const TOKEN_USER*>(storage.data());
  if (user->User.Sid == nullptr) {
    report("current user SID unavailable");
    return false;
  }
  sid_out = user->User.Sid;
  return true;
}

bool CreatePrivateRunDirectory(PSID appcontainer_sid, std::wstring& run_root) {
  wchar_t buffer[MAX_PATH + 1];
  const DWORD length = GetTempPathW(MAX_PATH + 1, buffer);
  if (length == 0 || length > MAX_PATH) {
    report_error("GetTempPathW",
                 length == 0
                     ? GetLastError()
                     : static_cast<DWORD>(ERROR_BUFFER_OVERFLOW));
    return false;
  }
  std::wstring base;
  if (!CanonicalDrivePath(std::wstring(buffer, length), base) ||
      CheckAncestors(base) != PathState::ok) {
    report("temporary directory rejected");
    return false;
  }
  const DWORD base_attributes = GetFileAttributesW(base.c_str());
  if (base_attributes == INVALID_FILE_ATTRIBUTES ||
      (base_attributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (base_attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    report("temporary directory rejected");
    return false;
  }

  std::vector<BYTE> user_storage;
  PSID user_sid = nullptr;
  if (!CurrentUserSid(user_storage, user_sid)) return false;
  alignas(SID) BYTE system_storage[SECURITY_MAX_SID_SIZE] = {};
  DWORD system_size = sizeof(system_storage);
  if (!CreateWellKnownSid(WinLocalSystemSid, nullptr,
                          reinterpret_cast<PSID>(system_storage),
                          &system_size)) {
    report_error("CreateWellKnownSid", GetLastError());
    return false;
  }
  PSID system_sid = reinterpret_cast<PSID>(system_storage);

  // The new private directory gets a protected DACL at creation time instead
  // of inheriting from the TEMP parent: only this user and SYSTEM have full
  // control, and only this run's AppContainer SID has read/execute.
  EXPLICIT_ACCESS_W entries[3] = {};
  const auto init_entry = [](EXPLICIT_ACCESS_W& entry, PSID sid,
                             DWORD access, TRUSTEE_TYPE type) {
    entry.grfAccessPermissions = access;
    entry.grfAccessMode = SET_ACCESS;
    entry.grfInheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT;
    entry.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    entry.Trustee.TrusteeType = type;
    entry.Trustee.ptstrName = reinterpret_cast<LPWSTR>(sid);
  };
  init_entry(entries[0], user_sid, FILE_ALL_ACCESS, TRUSTEE_IS_USER);
  init_entry(entries[1], system_sid, FILE_ALL_ACCESS,
             TRUSTEE_IS_WELL_KNOWN_GROUP);
  init_entry(entries[2], appcontainer_sid,
             FILE_GENERIC_READ | FILE_GENERIC_EXECUTE,
             TRUSTEE_IS_WELL_KNOWN_GROUP);

  PACL dacl = nullptr;
  const DWORD acl_error = SetEntriesInAclW(3, entries, nullptr, &dacl);
  if (acl_error != ERROR_SUCCESS) {
    report_error("SetEntriesInAclW", acl_error);
    return false;
  }
  struct DaclGuard {
    PACL acl;
    ~DaclGuard() {
      if (acl != nullptr) LocalFree(acl);
    }
  } dacl_guard{dacl};

  SECURITY_DESCRIPTOR absolute = {};
  if (!InitializeSecurityDescriptor(&absolute, SECURITY_DESCRIPTOR_REVISION)) {
    report_error("InitializeSecurityDescriptor", GetLastError());
    return false;
  }
  if (!SetSecurityDescriptorDacl(&absolute, TRUE, dacl, FALSE)) {
    report_error("SetSecurityDescriptorDacl", GetLastError());
    return false;
  }
  if (!SetSecurityDescriptorControl(&absolute, SE_DACL_PROTECTED,
                                    SE_DACL_PROTECTED)) {
    report_error("SetSecurityDescriptorControl", GetLastError());
    return false;
  }
  DWORD descriptor_size = 0;
  if (!MakeSelfRelativeSD(&absolute, nullptr, &descriptor_size) &&
      GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
    report_error("MakeSelfRelativeSD", GetLastError());
    return false;
  }
  if (descriptor_size == 0) {
    report("MakeSelfRelativeSD returned no size");
    return false;
  }
  std::vector<BYTE> self_relative(descriptor_size);
  if (!MakeSelfRelativeSD(
          &absolute,
          reinterpret_cast<PSECURITY_DESCRIPTOR>(self_relative.data()),
          &descriptor_size)) {
    report_error("MakeSelfRelativeSD", GetLastError());
    return false;
  }
  SECURITY_ATTRIBUTES security = {};
  security.nLength = sizeof(security);
  security.lpSecurityDescriptor = self_relative.data();
  security.bInheritHandle = FALSE;

  for (int attempt = 0; attempt < 8; ++attempt) {
    const std::wstring suffix = RandomHex(16);
    if (suffix.empty()) {
      report_error("CreatePrivateRunDirectory random name", GetLastError());
      return false;
    }
    const std::wstring candidate =
        base + L"\\baocode-plugin-sandbox-" + suffix;
    if (!CreateDirectoryW(candidate.c_str(), &security)) {
      const DWORD error = GetLastError();
      if (error == ERROR_ALREADY_EXISTS) continue;
      report_error("CreateDirectoryW private directory", error);
      return false;
    }
    const DWORD attributes = GetFileAttributesW(candidate.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES ||
        (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
        (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      RemoveDirectoryW(candidate.c_str());
      report("private directory validation failed");
      return false;
    }
    run_root = candidate;
    return true;
  }
  report_error("CreateDirectoryW private directory",
               static_cast<DWORD>(ERROR_ALREADY_EXISTS));
  return false;
}

bool CreateIsolatedDirectory(const std::wstring& path,
                             CreatedPaths& created) {
  if (!CreateDirectoryW(path.c_str(), nullptr)) {
    report_error("CreateDirectoryW isolated directory", GetLastError());
    return false;
  }
  created.AddDirectory(path);
  const DWORD attributes = GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    report_error("GetFileAttributesW isolated directory", GetLastError());
    return false;
  }
  if ((attributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    report("isolated directory validation failed");
    return false;
  }
  return true;
}

bool CopyOpenFile(HANDLE source,
                  const std::wstring& destination,
                  uint64_t expected_size,
                  CreatedPaths& created) {
  Handle output(CreateFileW(destination.c_str(), GENERIC_WRITE, 0, nullptr,
                            CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
  if (!output) {
    report_error("CreateFileW isolated copy", GetLastError());
    return false;
  }
  created.AddFile(destination);
  std::vector<BYTE> buffer(kIoBufferBytes);
  uint64_t total = 0;
  for (;;) {
    DWORD read = 0;
    if (!ReadFile(source, buffer.data(), kIoBufferBytes, &read, nullptr)) {
      report_error("ReadFile isolated copy", GetLastError());
      return false;
    }
    if (read == 0) break;
    total += read;
    if (total > expected_size) {
      report("isolated copy size mismatch");
      return false;
    }
    const BYTE* position = buffer.data();
    DWORD remaining = read;
    while (remaining > 0) {
      DWORD written = 0;
      if (!WriteFile(output.get(), position, remaining, &written, nullptr)) {
        report_error("WriteFile isolated copy", GetLastError());
        return false;
      }
      if (written == 0) {
        report("WriteFile isolated copy wrote no bytes");
        return false;
      }
      position += written;
      remaining -= written;
    }
  }
  if (total != expected_size) {
    report("isolated copy size mismatch");
    return false;
  }
  return true;
}

bool Sha256FileHex(const std::wstring& path, std::wstring& hex_out) {
  Handle file(CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                          OPEN_EXISTING,
                          FILE_FLAG_OPEN_REPARSE_POINT |
                              FILE_FLAG_SEQUENTIAL_SCAN,
                          nullptr));
  if (!file) return false;
  BY_HANDLE_FILE_INFORMATION info = {};
  if (!GetFileInformationByHandle(file.get(), &info)) return false;
  if ((info.dwFileAttributes &
       (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
    return false;
  }
  BCRYPT_ALG_HANDLE algorithm = nullptr;
  if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(
          &algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, 0))) {
    return false;
  }
  bool ok = false;
  BCRYPT_HASH_HANDLE hash = nullptr;
  DWORD object_length = 0;
  DWORD result_length = 0;
  std::vector<BYTE> object;
  BYTE digest[32] = {};
  if (BCRYPT_SUCCESS(BCryptGetProperty(
          algorithm, BCRYPT_OBJECT_LENGTH,
          reinterpret_cast<PUCHAR>(&object_length), sizeof(object_length),
          &result_length, 0))) {
    object.resize(object_length);
    if (BCRYPT_SUCCESS(BCryptCreateHash(algorithm, &hash, object.data(),
                                        object_length, nullptr, 0, 0))) {
      std::vector<BYTE> buffer(kIoBufferBytes);
      ok = true;
      for (;;) {
        DWORD read = 0;
        if (!ReadFile(file.get(), buffer.data(), kIoBufferBytes, &read,
                      nullptr)) {
          ok = false;
          break;
        }
        if (read == 0) break;
        if (!BCRYPT_SUCCESS(
                BCryptHashData(hash, buffer.data(), read, 0))) {
          ok = false;
          break;
        }
      }
      if (ok &&
          !BCRYPT_SUCCESS(BCryptFinishHash(hash, digest, sizeof(digest), 0))) {
        ok = false;
      }
      BCryptDestroyHash(hash);
    }
  }
  BCryptCloseAlgorithmProvider(algorithm, 0);
  if (!ok) return false;
  static const wchar_t kHex[] = L"0123456789abcdef";
  hex_out.clear();
  hex_out.reserve(64);
  for (const BYTE byte : digest) {
    hex_out.push_back(kHex[byte >> 4]);
    hex_out.push_back(kHex[byte & 0x0f]);
  }
  return true;
}

bool IsPipeHandle(HANDLE handle) {
  return handle != nullptr && handle != INVALID_HANDLE_VALUE &&
         GetFileType(handle) == FILE_TYPE_PIPE;
}

bool DuplicateInheritable(HANDLE source, Handle& duplicate) {
  HANDLE value = nullptr;
  if (!DuplicateHandle(GetCurrentProcess(), source, GetCurrentProcess(),
                       &value, 0, TRUE, DUPLICATE_SAME_ACCESS)) {
    return false;
  }
  duplicate.reset(value);
  return true;
}

std::wstring QuoteArgument(const std::wstring& argument) {
  if (!argument.empty() &&
      argument.find_first_of(L" \t\v\"") == std::wstring::npos) {
    return argument;
  }
  std::wstring quoted;
  quoted.push_back(L'"');
  size_t backslashes = 0;
  for (const wchar_t c : argument) {
    if (c == L'\\') {
      ++backslashes;
    } else if (c == L'"') {
      quoted.append(backslashes * 2 + 1, L'\\');
      quoted.push_back(L'"');
      backslashes = 0;
    } else {
      if (backslashes > 0) {
        quoted.append(backslashes, L'\\');
        backslashes = 0;
      }
      quoted.push_back(c);
    }
  }
  if (backslashes > 0) quoted.append(backslashes * 2, L'\\');
  quoted.push_back(L'"');
  return quoted;
}

bool LaunchSandboxed(HANDLE standard_in,
                     HANDLE standard_out,
                     HANDLE standard_error,
                     PSID sid,
                     const std::wstring& runtime_path,
                     const std::wstring& host_path,
                     const std::wstring& plugin_directory,
                     const std::wstring& version,
                     const std::wstring& site,
                     const std::wstring& work_directory,
                     Handle& process_out,
                     Handle& job_out) {
  wchar_t windows_buffer[MAX_PATH + 1];
  const UINT windows_length =
      GetWindowsDirectoryW(windows_buffer, MAX_PATH + 1);
  if (windows_length == 0 || windows_length > MAX_PATH) {
    report_error("GetWindowsDirectoryW",
                 windows_length == 0
                     ? GetLastError()
                     : static_cast<DWORD>(ERROR_BUFFER_OVERFLOW));
    return false;
  }
  std::wstring system_root;
  if (!CanonicalDrivePath(std::wstring(windows_buffer, windows_length),
                          system_root)) {
    report("system root rejected");
    return false;
  }

  Handle child_in;
  Handle child_out;
  Handle child_err;
  if (!DuplicateInheritable(standard_in, child_in) ||
      !DuplicateInheritable(standard_out, child_out) ||
      !DuplicateInheritable(standard_error, child_err)) {
    report_error("DuplicateHandle", GetLastError());
    return false;
  }

  Handle job(CreateJobObjectW(nullptr, nullptr));
  if (!job) {
    report_error("CreateJobObjectW", GetLastError());
    return false;
  }
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {};
  limits.BasicLimitInformation.LimitFlags =
      JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  limits.BasicLimitInformation.ActiveProcessLimit = 1;
  if (!SetInformationJobObject(job.get(), JobObjectExtendedLimitInformation,
                               &limits, sizeof(limits))) {
    report_error("SetInformationJobObject", GetLastError());
    return false;
  }

  SIZE_T attribute_size = 0;
  InitializeProcThreadAttributeList(nullptr, 2, 0, &attribute_size);
  if (attribute_size == 0) {
    report_error("InitializeProcThreadAttributeList", GetLastError());
    return false;
  }
  std::vector<BYTE> attribute_storage(attribute_size);
  LPPROC_THREAD_ATTRIBUTE_LIST attributes =
      reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attribute_storage.data());
  if (!InitializeProcThreadAttributeList(attributes, 2, 0,
                                         &attribute_size)) {
    report_error("InitializeProcThreadAttributeList", GetLastError());
    return false;
  }
  struct AttributeCleanup {
    LPPROC_THREAD_ATTRIBUTE_LIST list;
    ~AttributeCleanup() { DeleteProcThreadAttributeList(list); }
  } attribute_cleanup{attributes};

  SECURITY_CAPABILITIES capabilities = {};
  capabilities.AppContainerSid = sid;
  capabilities.Capabilities = nullptr;
  capabilities.CapabilityCount = 0;
  if (!UpdateProcThreadAttribute(attributes, 0,
                                 PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES,
                                 &capabilities, sizeof(capabilities), nullptr,
                                 nullptr)) {
    report_error("UpdateProcThreadAttribute capabilities", GetLastError());
    return false;
  }
  HANDLE inherited[3] = {child_in.get(), child_out.get(), child_err.get()};
  if (!UpdateProcThreadAttribute(attributes, 0,
                                 PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherited,
                                 sizeof(inherited), nullptr, nullptr)) {
    report_error("UpdateProcThreadAttribute handle list", GetLastError());
    return false;
  }

  std::wstring environment;
  const auto add_environment = [&environment](const wchar_t* name,
                                               const std::wstring& value) {
    environment.append(name);
    environment.push_back(L'=');
    environment.append(value);
    environment.push_back(L'\0');
  };
  add_environment(L"LOCALAPPDATA", work_directory);
  add_environment(L"SystemRoot", system_root);
  add_environment(L"TEMP", work_directory);
  add_environment(L"TMP", work_directory);
  environment.push_back(L'\0');

  std::wstring command = QuoteArgument(runtime_path);
  command += L" --permission";
  command += L" --preserve-symlinks-main --preserve-symlinks";
  command += L" " + QuoteArgument(L"--allow-fs-read=" + host_path);
  command += L" " + QuoteArgument(L"--allow-fs-read=" + plugin_directory);
  command += L" " + QuoteArgument(host_path);
  command += L" " + QuoteArgument(plugin_directory);
  command += L" " + QuoteArgument(version);
  command += L" " + QuoteArgument(site);

  STARTUPINFOEXW startup = {};
  startup.StartupInfo.cb = sizeof(startup);
  startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  startup.StartupInfo.hStdInput = child_in.get();
  startup.StartupInfo.hStdOutput = child_out.get();
  startup.StartupInfo.hStdError = child_err.get();
  startup.lpAttributeList = attributes;

  PROCESS_INFORMATION process_info = {};
  const BOOL created = CreateProcessW(
      runtime_path.c_str(), command.data(), nullptr, nullptr, TRUE,
      EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED |
          CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
      environment.data(), work_directory.c_str(),
      reinterpret_cast<LPSTARTUPINFOW>(&startup), &process_info);
  const DWORD create_error = created ? 0 : GetLastError();
  child_in.reset();
  child_out.reset();
  child_err.reset();
  if (!created) {
    report_error("CreateProcessW", create_error);
    return false;
  }

  Handle process(process_info.hProcess);
  Handle thread(process_info.hThread);
  if (!AssignProcessToJobObject(job.get(), process.get())) {
    const DWORD error = GetLastError();
    TerminateProcess(process.get(), 1);
    WaitForSingleObject(process.get(), 5000);
    report_error("AssignProcessToJobObject", error);
    return false;
  }
  if (ResumeThread(thread.get()) == static_cast<DWORD>(-1)) {
    const DWORD error = GetLastError();
    TerminateProcess(process.get(), 1);
    WaitForSingleObject(process.get(), 5000);
    report_error("ResumeThread", error);
    return false;
  }
  process_out = std::move(process);
  job_out = std::move(job);
  return true;
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  CreatedPaths created_paths;
  if (argc != 6) {
    report("expected exactly five arguments");
    return kExitFailure;
  }
  const std::wstring raw_runtime(argv[1]);
  const std::wstring raw_host(argv[2]);
  const std::wstring raw_package(argv[3]);
  const std::wstring version(argv[4]);
  const std::wstring site(argv[5]);
  if (!ValidVersion(version)) {
    report("invalid plugin version");
    return kExitFailure;
  }
  if (site != L"qoder" && site != L"qoder-cn") {
    report("unsupported site");
    return kExitFailure;
  }
  std::wstring runtime_source;
  std::wstring host_source;
  std::wstring package_source;
  if (!CanonicalDrivePath(raw_runtime, runtime_source) ||
      !CanonicalDrivePath(raw_host, host_source) ||
      !CanonicalDrivePath(raw_package, package_source)) {
    report("invalid path");
    return kExitFailure;
  }
  if (CheckAncestors(runtime_source) != PathState::ok ||
      CheckAncestors(host_source) != PathState::ok ||
      CheckAncestors(package_source) != PathState::ok) {
    report("unsafe path component");
    return kExitFailure;
  }
  const HANDLE standard_in = GetStdHandle(STD_INPUT_HANDLE);
  const HANDLE standard_out = GetStdHandle(STD_OUTPUT_HANDLE);
  const HANDLE standard_error = GetStdHandle(STD_ERROR_HANDLE);
  if (!IsPipeHandle(standard_in) || !IsPipeHandle(standard_out) ||
      !IsPipeHandle(standard_error)) {
    report("standard streams must be pipes");
    return kExitFailure;
  }

  Handle runtime_input;
  Handle host_input;
  Handle manifest_input;
  Handle opencode_input;
  Handle index_input;
  uint64_t runtime_size = 0;
  uint64_t host_size = 0;
  uint64_t manifest_size = 0;
  uint64_t opencode_size = 0;
  uint64_t index_size = 0;
  if (!OpenSourceFile(host_source, kMaxPackageFileBytes, host_input,
                      &host_size)) {
    report("host script rejected");
    return kExitFailure;
  }
  Handle package_directory;
  if (!OpenSourceDirectory(package_source, package_directory)) {
    report("package directory rejected");
    return kExitFailure;
  }
  if (!ValidatePackageLayout(package_source)) {
    report("package layout rejected");
    return kExitFailure;
  }
  if (!OpenSourceFile(package_source + L"\\package.json",
                      kMaxPackageFileBytes, manifest_input,
                      &manifest_size) ||
      !OpenSourceFile(package_source + L"\\opencode.mjs",
                      kMaxPackageFileBytes, opencode_input,
                      &opencode_size) ||
      !OpenSourceFile(package_source + L"\\index.mjs",
                      kMaxPackageFileBytes, index_input, &index_size)) {
    report("package file rejected");
    return kExitFailure;
  }
  if (!OpenSourceFile(runtime_source, kMaxRuntimeBytes, runtime_input,
                      &runtime_size)) {
    report("Node runtime rejected");
    return kExitFailure;
  }

  AppContainerProfile profile;
  if (!profile.Create()) return kExitFailure;
  std::wstring run_root;
  if (!CreatePrivateRunDirectory(profile.get(), run_root)) return kExitFailure;
  created_paths.AddDirectory(run_root);
  const std::wstring runtime_directory = run_root + L"\\runtime";
  const std::wstring host_directory = run_root + L"\\host";
  const std::wstring plugin_directory = run_root + L"\\plugin";
  const std::wstring work_directory = run_root + L"\\work";
  if (!CreateIsolatedDirectory(runtime_directory, created_paths) ||
      !CreateIsolatedDirectory(host_directory, created_paths) ||
      !CreateIsolatedDirectory(plugin_directory, created_paths) ||
      !CreateIsolatedDirectory(work_directory, created_paths)) {
    return kExitFailure;
  }
  const std::wstring runtime_copy = runtime_directory + L"\\node.exe";
  const std::wstring host_copy = host_directory + L"\\host.mjs";
  if (!CopyOpenFile(runtime_input.get(), runtime_copy, runtime_size,
                    created_paths) ||
      !CopyOpenFile(host_input.get(), host_copy, host_size, created_paths) ||
      !CopyOpenFile(manifest_input.get(),
                    plugin_directory + L"\\package.json", manifest_size,
                    created_paths) ||
      !CopyOpenFile(opencode_input.get(),
                    plugin_directory + L"\\opencode.mjs", opencode_size,
                    created_paths) ||
      !CopyOpenFile(index_input.get(), plugin_directory + L"\\index.mjs",
                    index_size, created_paths)) {
    return kExitFailure;
  }
  runtime_input.reset();
  host_input.reset();
  manifest_input.reset();
  opencode_input.reset();
  index_input.reset();
  package_directory.reset();

  std::wstring runtime_digest;
  if (!Sha256FileHex(runtime_copy, runtime_digest)) {
    report("could not hash runtime copy");
    return kExitFailure;
  }
  if (runtime_digest != kPinnedRuntimeSha256) {
    report("runtime digest mismatch");
    return kExitFailure;
  }

  Handle process;
  Handle job;
  if (!LaunchSandboxed(standard_in, standard_out, standard_error, profile.get(),
                       runtime_copy, host_copy, plugin_directory, version, site,
                       work_directory, process, job)) {
    return kExitFailure;
  }
  const DWORD waited = WaitForSingleObject(process.get(), INFINITE);
  if (waited != WAIT_OBJECT_0) {
    const DWORD wait_error =
        waited == WAIT_FAILED
            ? GetLastError()
            : static_cast<DWORD>(ERROR_INVALID_DATA);
    TerminateProcess(process.get(), 1);
    WaitForSingleObject(process.get(), 5000);
    job.reset();
    process.reset();
    report_error("WaitForSingleObject", wait_error);
    return kExitFailure;
  }
  DWORD exit_code = 1;
  if (!GetExitCodeProcess(process.get(), &exit_code)) {
    const DWORD error = GetLastError();
    job.reset();
    process.reset();
    report_error("GetExitCodeProcess", error);
    return kExitFailure;
  }
  job.reset();
  process.reset();
  created_paths.Cleanup();
  return static_cast<int>(exit_code);
}
