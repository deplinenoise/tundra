#include "FileInfo.hpp"
#include "Stats.hpp"

#include <string.h>
#include <stdlib.h>
#include <stdio.h>

#include <errno.h>

#if defined(TUNDRA_UNIX)
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#elif defined(TUNDRA_WIN32)
#include <windows.h>
#endif

namespace t2
{

#if defined(TUNDRA_WIN32)
// Convert a FILETIME (100ns ticks since 1601-01-01) to nanoseconds since the Unix epoch.
static uint64_t FileTimeToNanos(const FILETIME& ft)
{
  static const uint64_t kEpochDiff = 0x019DB1DED53E8000ULL; // 116444736000000000 100ns ticks
  uint64_t ticks = uint64_t(ft.dwHighDateTime) << 32 | ft.dwLowDateTime;
  if (ticks < kEpochDiff)
    return 0;
  uint64_t since_epoch = ticks - kEpochDiff;
  if (since_epoch > UINT64_MAX / 100)
    return UINT64_MAX;
  return since_epoch * 100;
}
#endif

FileInfo GetFileInfo(const char* path)
{
  TimingScope timing_scope(&g_Stats.m_StatCount, &g_Stats.m_StatTimeCycles);

  FileInfo result;

#if defined(TUNDRA_UNIX)
  struct stat stbuf;
  if (0 == stat(path, &stbuf))
  {
    uint32_t flags = FileInfo::kFlagExists;

    if ((stbuf.st_mode & S_IFMT) == S_IFDIR)
      flags |= FileInfo::kFlagDirectory;
    else if ((stbuf.st_mode & S_IFMT) == S_IFREG)
      flags |= FileInfo::kFlagFile;

#if defined(TUNDRA_APPLE)
    const struct timespec& mtime = stbuf.st_mtimespec;
#else
    const struct timespec& mtime = stbuf.st_mtim;
#endif

    result.m_Flags     = flags;
    result.m_Timestamp = mtime.tv_sec < 0 ? 0 : uint64_t(mtime.tv_sec) * 1000000000ull + uint64_t(mtime.tv_nsec);
    result.m_Size      = stbuf.st_size;
  }
  else
  {
    result.m_Flags     = errno == ENOENT ? 0 : FileInfo::kFlagError;
    result.m_Timestamp = 0;
    result.m_Size      = 0;
  }
#elif defined(TUNDRA_WIN32)
  WIN32_FILE_ATTRIBUTE_DATA data;
  if (GetFileAttributesExA(path, GetFileExInfoStandard, &data))
  {
    DWORD attrs = data.dwFileAttributes;
    FILETIME mtime = data.ftLastWriteTime;
    uint64_t size = uint64_t(data.nFileSizeHigh) << 32 | data.nFileSizeLow;

    // GetFileAttributesExA reports metadata of the symlink/reparse point itself,
    // not its target. Follow reparse points so Windows matches Unix stat().
    if (FILE_ATTRIBUTE_REPARSE_POINT & attrs)
    {
      HANDLE h = CreateFileA(
          path,
          0,
          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
          NULL,
          OPEN_EXISTING,
          FILE_FLAG_BACKUP_SEMANTICS,
          NULL);
      if (INVALID_HANDLE_VALUE == h)
      {
        DWORD err = GetLastError();
        bool not_found = err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND || err == ERROR_INVALID_NAME;
        result.m_Flags     = not_found ? 0 : FileInfo::kFlagError;
        result.m_Timestamp = 0;
        result.m_Size      = 0;
        return result;
      }

      BY_HANDLE_FILE_INFORMATION info;
      BOOL ok = GetFileInformationByHandle(h, &info);
      CloseHandle(h);
      if (!ok)
      {
        result.m_Flags     = FileInfo::kFlagError;
        result.m_Timestamp = 0;
        result.m_Size      = 0;
        return result;
      }

      attrs = info.dwFileAttributes;
      mtime = info.ftLastWriteTime;
      size  = uint64_t(info.nFileSizeHigh) << 32 | info.nFileSizeLow;
    }

    uint32_t flags = FileInfo::kFlagExists;

    if (FILE_ATTRIBUTE_DIRECTORY & attrs)
      flags |= FileInfo::kFlagDirectory;
    else
      flags |= FileInfo::kFlagFile;

    result.m_Flags     = flags;
    result.m_Timestamp = FileTimeToNanos(mtime);
    result.m_Size      = size;
  }
  else
  {
    DWORD err = GetLastError();
    bool not_found = err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND || err == ERROR_INVALID_NAME;
    result.m_Flags     = not_found ? 0 : FileInfo::kFlagError;
    result.m_Timestamp = 0;
    result.m_Size      = 0;
  }
#endif

  return result;
}

bool ShouldFilter(const char* name)
{
  return ShouldFilter(name, strlen(name));
}

bool ShouldFilter(const char* name, size_t len)
{
  // Filter out some common noise entries that only serve to cause DAG regeneration.

  if (1 == len && name[0] == '.')
    return true;

  if (2 == len && name[0] == '.' && name[1] == '.')
    return true;

  // Vim .foo.swp files
  if (len >= 4 && name[0] == '.' && 0 == memcmp(name + len - 4, ".swp", 4))
    return true;

  // Weed out '.tundra2.*' files too, as the .json file gets removed in between
  // regenerating, messing up glob signatures.
  static const char t2_prefix[] = ".tundra2.";
  if (len >= (sizeof t2_prefix) - 1 && 0 == memcmp(name, t2_prefix, (sizeof t2_prefix) - 1))
    return true;

  // Emacs foo~ files
  if (len > 1 && name[len-1] == '~')
    return true;

  return false;
}

void ListDirectory(
    const char* path,
    void* user_data,
    void (*callback)(void* user_data, const FileInfo& info, const char* path))
{
#if defined(TUNDRA_UNIX)
	char full_fn[512];
	struct dirent entry;
	struct dirent* result = NULL;
	const size_t path_len = strlen(path);

	if (path_len + 1 > sizeof(full_fn)) {
    Log(kWarning, "path too long: %s", path);
		return;
  }

	strcpy(full_fn, path);

	DIR* dir = opendir(path);

	if (!dir)
  {
    Log(kWarning, "opendir() failed: %s", path);
		return;
  }

	while (0 == readdir_r(dir, &entry, &result) && result)
	{
    size_t len = strlen(entry.d_name);

    if (ShouldFilter(entry.d_name, len))
      continue;

		if (len + path_len + 2 >= sizeof(full_fn))
    {
			Log(kWarning, "%s: name too long\n", entry.d_name);
      continue;
    }

		full_fn[path_len] = '/';
		strcpy(full_fn + path_len + 1, entry.d_name);

    FileInfo info = GetFileInfo(full_fn);
    (*callback)(user_data, info, entry.d_name);
	}

	closedir(dir);

#else
	WIN32_FIND_DATAA find_data;
	char             scan_path[MAX_PATH];

	_snprintf(scan_path, sizeof(scan_path), "%s/*", path);

	for (int i = 0; i < MAX_PATH; ++i)
	{
		char ch = scan_path[i];
		if ('/' == ch)
			scan_path[i] = '\\';
		else if ('\0' == ch)
			break;
	}

	HANDLE h = FindFirstFileA(scan_path, &find_data);

	if (INVALID_HANDLE_VALUE == h)
  {
    Log(kWarning, "FindFirstFile() failed: %s", path);
		return;
  }

	do
	{
    if (ShouldFilter(find_data.cFileName, strlen(find_data.cFileName)))
      continue;

    FileInfo info;
    info.m_Flags     = FileInfo::kFlagExists;
    info.m_Size      = uint64_t(find_data.nFileSizeHigh) << 32 | find_data.nFileSizeLow;
    info.m_Timestamp = FileTimeToNanos(find_data.ftLastWriteTime);

    if (FILE_ATTRIBUTE_DIRECTORY & find_data.dwFileAttributes)
      info.m_Flags |= FileInfo::kFlagDirectory;
    else
      info.m_Flags |= FileInfo::kFlagFile;

    (*callback)(user_data, info, find_data.cFileName);

	} while (FindNextFileA(h, &find_data));

	if (!FindClose(h))
		CroakErrno("couldn't close FindFile handle");
#endif
}

}
