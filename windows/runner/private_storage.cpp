#include "private_storage.h"

#include <windows.h>
#include <aclapi.h>
#include <bcrypt.h>
#include <sddl.h>
#include <shlobj.h>
#include <wincrypt.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <filesystem>
#include <map>
#include <string>
#include <utility>
#include <vector>

#include "utils.h"

namespace {

using Path = std::filesystem::path;
using Value = flutter::EncodableValue;
using Bytes = std::vector<uint8_t>;

constexpr DWORD kMaxSecretBytes = 4096;
constexpr DWORD kMaxProtectedBytes = 2 * kMaxSecretBytes;
constexpr DWORD kUnsafeAttributes =
    FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE;

struct Failure {
  const char* code;
};

[[noreturn]] void Denied() { throw Failure{"accessDenied"}; }
[[noreturn]] void Unavailable() { throw Failure{"unavailable"}; }

bool Absent(DWORD error) {
  return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
}

[[noreturn]] void FailWin32(DWORD error) {
  if (error == ERROR_ACCESS_DENIED || error == ERROR_PRIVILEGE_NOT_HELD) {
    Denied();
  }
  Unavailable();
}

struct CloseHandleDeleter {
  void operator()(void* handle) const { CloseHandle(handle); }
};
struct LocalFreeDeleter {
  void operator()(void* memory) const { LocalFree(memory); }
};
struct CoTaskMemFreeDeleter {
  void operator()(void* memory) const { CoTaskMemFree(memory); }
};

using Handle = std::unique_ptr<void, CloseHandleDeleter>;
using LocalMemory = std::unique_ptr<void, LocalFreeDeleter>;

Handle CheckedHandle(HANDLE handle) {
  if (handle == INVALID_HANDLE_VALUE) FailWin32(GetLastError());
  return Handle(handle);
}

std::wstring WidenAscii(const std::string& value) {
  return std::wstring(value.begin(), value.end());
}

bool IsId(const std::string& id) {
  return id.size() == 32 && std::all_of(id.begin(), id.end(), [](char ch) {
    return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f');
  });
}

bool IsRecordId(const std::string& id) {
  const size_t separator = id.find('.');
  if (separator == std::string::npos || !IsId(id.substr(separator + 1))) {
    return false;
  }
  const auto scope = id.substr(0, separator);
  return scope == "telegramProfile" || scope == "telegramDatabase" ||
         scope == "vaultQuickAccess";
}

template <typename T>
const T& Argument(const flutter::MethodCall<Value>& call, const char* name) {
  const auto* args = call.arguments()
                         ? std::get_if<flutter::EncodableMap>(call.arguments())
                         : nullptr;
  if (!args) Denied();
  const auto found = args->find(Value(name));
  if (found == args->end()) Denied();
  const auto* value = std::get_if<T>(&found->second);
  if (!value) Denied();
  return *value;
}

std::string RandomToken() {
  std::array<UCHAR, 16> random{};
  if (BCryptGenRandom(nullptr, random.data(), static_cast<ULONG>(random.size()),
                      BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
    Unavailable();
  }
  constexpr char digits[] = "0123456789abcdef";
  std::string token;
  token.reserve(2 * random.size());
  for (auto byte : random) {
    token.push_back(digits[byte >> 4]);
    token.push_back(digits[byte & 15]);
  }
  return token;
}

// Inspect the object opened, including hard-link and reparse attributes.
void CheckFileHandle(HANDLE handle, bool directory) {
  BY_HANDLE_FILE_INFORMATION info{};
  if (!GetFileInformationByHandle(handle, &info)) FailWin32(GetLastError());
  const auto attrs = info.dwFileAttributes;
  if ((attrs & kUnsafeAttributes) != 0 ||
      ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory ||
      (!directory && info.nNumberOfLinks != 1)) {
    Denied();
  }
}

Handle OpenDirectory(const Path& path, DWORD access = FILE_READ_ATTRIBUTES) {
  // Omit FILE_SHARE_DELETE while the directory is being used as a parent.
  auto handle = CheckedHandle(CreateFileW(
      path.c_str(), access, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
      nullptr));
  CheckFileHandle(handle.get(), true);
  return handle;
}

Handle CreateDirectoryChecked(const Path& path,
                              SECURITY_ATTRIBUTES* security = nullptr,
                              DWORD access = FILE_READ_ATTRIBUTES) {
  if (!CreateDirectoryW(path.c_str(), security) &&
      GetLastError() != ERROR_ALREADY_EXISTS) {
    FailWin32(GetLastError());
  }
  return OpenDirectory(path, access);
}

// Returns an empty handle for absence and denies directory/link substitution.
Handle OpenRecord(const Path& path, DWORD access, DWORD share) {
  const auto handle = CreateFileW(path.c_str(), access, share, nullptr,
                                  OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT,
                                  nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    const auto error = GetLastError();
    if (Absent(error)) return {};
    FailWin32(error);
  }
  Handle owned(handle);
  CheckFileHandle(owned.get(), false);
  return owned;
}

void DeleteRecord(const Path& path) {
  auto record = OpenRecord(path, DELETE, FILE_SHARE_READ | FILE_SHARE_DELETE);
  if (!record) return;
  FILE_DISPOSITION_INFO deletion{};
  deletion.DeleteFile = TRUE;
  if (!SetFileInformationByHandle(record.get(), FileDispositionInfo, &deletion,
                                  sizeof(deletion))) {
    FailWin32(GetLastError());
  }
}

std::vector<BYTE> ReadRecord(const Path& path) {
  auto file = OpenRecord(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE);
  if (!file) return {};
  LARGE_INTEGER size{};
  if (!GetFileSizeEx(file.get(), &size)) FailWin32(GetLastError());
  if (size.QuadPart <= 0 ||
      size.QuadPart > static_cast<LONGLONG>(kMaxProtectedBytes)) {
    Denied();
  }
  auto bytes = std::vector<BYTE>(static_cast<size_t>(size.QuadPart));
  DWORD read = 0;
  if (!ReadFile(file.get(), bytes.data(), static_cast<DWORD>(bytes.size()), &read,
                nullptr) ||
      read != bytes.size()) {
    Unavailable();
  }
  return bytes;
}

class PrivateRoot {
 public:
  explicit PrivateRoot(const wchar_t* name) {
    PWSTR path = nullptr;
    if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &path))) {
      Unavailable();
    }
    auto known = std::unique_ptr<wchar_t, CoTaskMemFreeDeleter>(path);
    const Path local(known.get());
    if (!local.is_absolute() ||
        GetDriveTypeW(local.root_path().c_str()) != DRIVE_FIXED) {
      Denied();
    }
    // Keep ancestors open so the checked non-reparse path cannot be exchanged
    // underneath our file and directory operations.
    auto parent = local.root_path();
    ancestors_.push_back(OpenDirectory(parent));
    for (const auto& component : local.relative_path()) {
      parent /= component;
      ancestors_.push_back(OpenDirectory(parent));
    }
    path_ = local / name;
    directory_ = CreatePrivateDirectory(path_, false);
  }

  const Path& path() const { return path_; }

  Path RestoreScratchDirectory() {
    const auto path = path_ / L"restore-scratch";
    // Accept the exact inherited ACL used by earlier restore scratch folders.
    // Keep the checked directory open while the Dart worker uses its path.
    restore_scratch_ = CreatePrivateDirectory(path, true);
    return path;
  }

 private:
  static Handle CreatePrivateDirectory(const Path& path, bool allow_inherited) {
    HANDLE raw_token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw_token)) {
      FailWin32(GetLastError());
    }
    const Handle token(raw_token);
    DWORD length = 0;
    GetTokenInformation(token.get(), TokenUser, nullptr, 0, &length);
    if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || length == 0) Unavailable();
    auto token_info = std::vector<BYTE>(length);
    if (!GetTokenInformation(token.get(), TokenUser, token_info.data(), length,
                             &length)) {
      FailWin32(GetLastError());
    }
    auto* user_sid = reinterpret_cast<TOKEN_USER*>(token_info.data())->User.Sid;
    LPWSTR sid_text = nullptr;
    if (!ConvertSidToStringSidW(user_sid, &sid_text)) FailWin32(GetLastError());
    const LocalMemory sid(sid_text);

    // Protected DACL: only the current user and Windows SYSTEM inherit access.
    const std::wstring sddl = std::wstring(L"O:") + sid_text +
        L"D:P(A;OICI;FA;;;" + sid_text + L")(A;OICI;FA;;;SY)";
    PSECURITY_DESCRIPTOR raw_descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.c_str(), SDDL_REVISION_1, &raw_descriptor, nullptr)) {
      FailWin32(GetLastError());
    }
    const LocalMemory descriptor(raw_descriptor);
    SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES), raw_descriptor,
                                 FALSE};
    auto directory = CreateDirectoryChecked(
        path, &security, FILE_READ_ATTRIBUTES | READ_CONTROL);
    CheckAcl(directory.get(), user_sid, raw_descriptor, allow_inherited);
    return directory;
  }

  static void CheckAcl(HANDLE directory, PSID expected_owner,
                       PSECURITY_DESCRIPTOR expected_descriptor,
                       bool allow_inherited) {
    PSID owner = nullptr;
    PACL actual = nullptr;
    PSECURITY_DESCRIPTOR raw_actual_descriptor = nullptr;
    const DWORD status = GetSecurityInfo(
        directory, SE_FILE_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner,
        nullptr, &actual, nullptr, &raw_actual_descriptor);
    const LocalMemory actual_descriptor(raw_actual_descriptor);
    if (status != ERROR_SUCCESS) FailWin32(status);
    PACL expected = nullptr;
    BOOL present = FALSE;
    BOOL defaulted = FALSE;
    SECURITY_DESCRIPTOR_CONTROL control = 0;
    DWORD revision = 0;
    if (!GetSecurityDescriptorDacl(expected_descriptor, &present, &expected,
                                   &defaulted) ||
        !present || !expected || !actual || !owner ||
        !EqualSid(owner, expected_owner) ||
        !GetSecurityDescriptorControl(raw_actual_descriptor, &control,
                                      &revision) ||
        actual->AceCount != expected->AceCount) {
      Denied();
    }
    const bool inherited = (control & SE_DACL_PROTECTED) == 0;
    if (inherited && !allow_inherited) Denied();
    const auto inheritance_flag = inherited ? INHERITED_ACE : 0;

    // Account for ACL reordering by the filesystem.
    for (WORD i = 0; i < expected->AceCount; ++i) {
      void* raw_expected = nullptr;
      if (!GetAce(expected, i, &raw_expected)) Denied();
      auto* wanted = static_cast<ACCESS_ALLOWED_ACE*>(raw_expected);
      bool match = false;
      for (WORD j = 0; j < actual->AceCount; ++j) {
        void* raw_ace = nullptr;
        if (!GetAce(actual, j, &raw_ace)) Denied();
        auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw_ace);
        if (ace->Header.AceType == ACCESS_ALLOWED_ACE_TYPE &&
            ace->Header.AceFlags == (wanted->Header.AceFlags | inheritance_flag) &&
            ace->Mask == wanted->Mask &&
            EqualSid(&ace->SidStart, &wanted->SidStart)) {
          match = true;
          break;
        }
      }
      if (!match) Denied();
    }
  }

  std::vector<Handle> ancestors_;
  Path path_;
  Handle directory_;
  Handle restore_scratch_;
};

Value ReadSecret(const Path& root, const std::string& id) {
  const auto directory = CreateDirectoryChecked(root);
  auto payload = ReadRecord(root / WidenAscii(id));
  if (payload.empty()) return Value();
  DATA_BLOB encrypted{static_cast<DWORD>(payload.size()), payload.data()};
  DATA_BLOB entropy{static_cast<DWORD>(id.size()),
                    reinterpret_cast<BYTE*>(const_cast<char*>(id.data()))};
  DATA_BLOB plaintext{};
  if (!CryptUnprotectData(&encrypted, nullptr, &entropy, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &plaintext)) {
    Denied();
  }
  const LocalMemory bytes(plaintext.pbData);
  if (plaintext.cbData == 0 || plaintext.cbData > kMaxSecretBytes) {
    SecureZeroMemory(plaintext.pbData, plaintext.cbData);
    Denied();
  }
  Value result(Bytes(plaintext.pbData, plaintext.pbData + plaintext.cbData));
  SecureZeroMemory(plaintext.pbData, plaintext.cbData);
  return result;
}

Handle ExclusiveFile(const Path& path, const char* busy_error) {
  const auto file = CreateFileW(
      path.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_ALWAYS,
      FILE_FLAG_OPEN_REPARSE_POINT | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED,
      nullptr);
  if (file == INVALID_HANDLE_VALUE && GetLastError() == ERROR_SHARING_VIOLATION) {
    throw Failure{busy_error};
  }
  auto handle = CheckedHandle(file);
  CheckFileHandle(handle.get(), false);
  return handle;
}

void WriteSecret(const Path& root, const std::string& id, const Bytes& bytes) {
  if (bytes.empty() || bytes.size() > kMaxSecretBytes) Denied();
  const auto directory = CreateDirectoryChecked(root);
  const auto lock = ExclusiveFile(root / L"writes.lock", "unavailable");
  const auto destination = root / WidenAscii(id);
  OpenRecord(destination, FILE_READ_ATTRIBUTES,
             FILE_SHARE_READ | FILE_SHARE_DELETE);
  const auto temporary = root / (WidenAscii(id) + L".next");
  // A crash can leave only the encrypted stage. Reuse the deterministic stage
  // name so retries and explicit removal can also clean it.
  DeleteRecord(temporary);
  DATA_BLOB plaintext{static_cast<DWORD>(bytes.size()),
                      const_cast<BYTE*>(bytes.data())};
  DATA_BLOB entropy{static_cast<DWORD>(id.size()),
                    reinterpret_cast<BYTE*>(const_cast<char*>(id.data()))};
  DATA_BLOB encrypted{};
  if (!CryptProtectData(&plaintext, nullptr, &entropy, nullptr, nullptr,
                        CRYPTPROTECT_UI_FORBIDDEN, &encrypted)) {
    Denied();
  }
  const LocalMemory protected_bytes(encrypted.pbData);
  if (encrypted.cbData > kMaxProtectedBytes) Unavailable();
  try {
    auto file = CheckedHandle(CreateFileW(
        temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED,
        nullptr));
    CheckFileHandle(file.get(), false);
    DWORD written = 0;
    if (!WriteFile(file.get(), encrypted.pbData, encrypted.cbData, &written,
                   nullptr) ||
        written != encrypted.cbData || !FlushFileBuffers(file.get())) {
      Unavailable();
    }
    file.reset();
    if (!MoveFileExW(temporary.c_str(), destination.c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
      FailWin32(GetLastError());
    }
  } catch (...) {
    // Keep the original exception. The encrypted stage can be cleaned on retry.
    DeleteFileW(temporary.c_str());
    throw;
  }
}

void RemoveSecret(const Path& root, const std::string& id) {
  const auto directory = CreateDirectoryChecked(root);
  const auto lock = ExclusiveFile(root / L"writes.lock", "unavailable");
  DeleteRecord(root / (WidenAscii(id) + L".next"));
  DeleteRecord(root / WidenAscii(id));
}

bool SessionExists(const Path& root) {
  const DWORD attributes = GetFileAttributesW(root.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    const auto error = GetLastError();
    if (Absent(error)) return false;
    FailWin32(error);
  }
  if ((attributes & kUnsafeAttributes) != 0 ||
      (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    Denied();
  }
  return true;
}

void RemoveDirectoryTree(const Path& root, unsigned depth = 0) {
  if (depth > 256) Unavailable();
  if (!SessionExists(root)) return;
  auto anchor = OpenDirectory(root, FILE_LIST_DIRECTORY);
  std::error_code error;
  for (auto entry = std::filesystem::directory_iterator(root, error);
       !error && entry != std::filesystem::directory_iterator{};
       entry.increment(error)) {
    const auto path = entry->path();
    const DWORD attrs = GetFileAttributesW(path.c_str());
    if (attrs == INVALID_FILE_ATTRIBUTES) FailWin32(GetLastError());
    if ((attrs & kUnsafeAttributes) != 0) Denied();
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      RemoveDirectoryTree(path, depth + 1);
    } else {
      DeleteRecord(path);
    }
  }
  if (error) Unavailable();
  anchor.reset();
  if (!RemoveDirectoryW(root.c_str())) FailWin32(GetLastError());
}

struct SessionLease {
  Path root;
  Handle lock_root;
  Handle session_root;
  Handle lock;
  Handle profile_directory;
  Handle database_directory;
  Handle files_directory;
};

}  // namespace

class PrivateStorage::Impl {
 public:
  explicit Impl(flutter::BinaryMessenger* messenger)
      : channel_(messenger, "app.tevelum/private_storage",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler(
        [this](const flutter::MethodCall<Value>& call,
               std::unique_ptr<flutter::MethodResult<Value>> result) {
          try {
            HandleCall(call, *result);
          } catch (const Failure& error) {
            result->Error(error.code);
          } catch (...) {
            result->Error("unavailable");
          }
        });
  }

  ~Impl() {
    channel_.SetMethodCallHandler(nullptr);
    // On runner shutdown, Dart may not have closed the TDLib client. Do not
    // let another process take over an unreleased session until Windows
    // closes this process's handles. Normal explicit releases close at once.
    for (auto& entry : leases_) {
      (void)entry.second.lock.release();
    }
  }

 private:
  PrivateRoot& StorageRoot() {
    if (!root_) {
      root_ = std::make_unique<PrivateRoot>(L"app.tevelum.private-storage-v1");
    }
    return *root_;
  }

  const Path& Root() { return StorageRoot().path(); }

  void HandleCall(const flutter::MethodCall<Value>& call,
                  flutter::MethodResult<Value>& result) {
    const auto& method = call.method_name();
    if (method == "secretRead" || method == "secretWrite" ||
        method == "secretDelete") {
      const auto& id = Argument<std::string>(call, "id");
      if (!IsRecordId(id)) Denied();
      const auto path = Root() / L"secrets";
      if (method == "secretRead") {
        auto response = ReadSecret(path, id);
        result.Success(response);
        if (auto* bytes = std::get_if<Bytes>(&response)) {
          SecureZeroMemory(bytes->data(), bytes->size());
        }
      } else if (method == "secretWrite") {
        // DPAPI authenticates the Windows account. User-presence policies
        // require a separately verified key operation and are unavailable.
        if (Argument<std::string>(call, "access") != "deviceBound") Unavailable();
        WriteSecret(path, id, Argument<Bytes>(call, "value"));
        result.Success();
      } else {
        RemoveSecret(path, id);
        result.Success();
      }
    } else if (method == "backupDirectory" ||
               method == "restoreScratchDirectory") {
      auto& root = StorageRoot();
      const bool restore = method == "restoreScratchDirectory";
      const auto path = restore ? root.RestoreScratchDirectory()
                                : root.path() / L"backups";
      const auto backup_directory =
          restore ? Handle{} : CreateDirectoryChecked(path);
      const auto encoded = Utf8FromUtf16(path.c_str());
      if (encoded.empty()) Unavailable();
      result.Success(Value(encoded));
    } else if (method == "sessionAcquire") {
      const auto& profile = Argument<std::string>(call, "profileId");
      if (!IsId(profile)) Denied();
      const auto locks = Root() / L"leases";
      const auto sessions = Root() / L"sessions";
      auto lock_root = CreateDirectoryChecked(locks);
      auto session_root = CreateDirectoryChecked(sessions);
      auto lock = ExclusiveFile(locks / WidenAscii(profile), "sessionInUse");
      const auto path = sessions / WidenAscii(profile);
      const auto database = Utf8FromUtf16((path / L"database").c_str());
      const auto files = Utf8FromUtf16((path / L"files").c_str());
      if (database.empty() || files.empty()) Unavailable();
      const auto token = RandomToken();
      const auto inserted = leases_.emplace(
          token, SessionLease{path, std::move(lock_root),
                              std::move(session_root), std::move(lock),
                              {}, {}, {}});
      if (!inserted.second) Unavailable();
      result.Success(Value(flutter::EncodableMap{
          {Value("token"), Value(token)},
          {Value("databaseDirectory"), Value(database)},
          {Value("filesDirectory"), Value(files)}}));
    } else if (method == "sessionHasData" || method == "sessionPrepare" ||
               method == "sessionRemove" || method == "sessionRelease") {
      const auto& token = Argument<std::string>(call, "token");
      const auto found = leases_.find(token);
      if (found == leases_.end()) Denied();
      auto& lease = found->second;
      const auto& path = lease.root;
      if (method == "sessionHasData") {
        if (!SessionExists(path)) {
          result.Success(Value(false));
        } else {
          auto anchor = OpenDirectory(path, FILE_LIST_DIRECTORY);
          std::error_code error;
          const auto entries = std::filesystem::directory_iterator(path, error);
          if (error) Unavailable();
          result.Success(Value(entries != std::filesystem::directory_iterator{}));
        }
        return;
      }
      if (method == "sessionPrepare") {
        auto anchor = CreateDirectoryChecked(path);
        auto database = CreateDirectoryChecked(path / L"database");
        auto files = CreateDirectoryChecked(path / L"files");
        lease.profile_directory = std::move(anchor);
        lease.database_directory = std::move(database);
        lease.files_directory = std::move(files);
      } else if (method == "sessionRemove") {
        lease.files_directory.reset();
        lease.database_directory.reset();
        lease.profile_directory.reset();
        RemoveDirectoryTree(path);
      } else {
        leases_.erase(found);
      }
      result.Success();
    } else {
      result.NotImplemented();
    }
  }

  std::unique_ptr<PrivateRoot> root_;
  std::map<std::string, SessionLease> leases_;
  flutter::MethodChannel<Value> channel_;
};

PrivateStorage::PrivateStorage(flutter::BinaryMessenger* messenger)
    : impl_(std::make_unique<Impl>(messenger)) {}

PrivateStorage::~PrivateStorage() = default;
