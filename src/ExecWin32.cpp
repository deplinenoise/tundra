/* exec-win32.c -- Windows subprocess handling
 *
 * This module is complicated due to how Win32 handles child I/O and because
 * its command processor cannot handle long command lines, requiring tools to
 * support so-called "response files" which are basically just the contents of
 * the command line, but written to a file. Tundra implements this via the
 * @RESPONSE handling.
 *
 * Also, rather than using the tty merging module that unix uses, this module
 * handles output merging via temporary files.  This removes the pipe
 * read/write deadlocks I've seen from time to time when using the TTY merging
 * code. Rather than losing my last sanity points on debugging win32 internals
 * I've opted for this much simpler approach.
 *
 * Instead of buffering stuff in memory via pipe babysitting, this new code
 * first passes the stdout handle straight down to the first process it spawns.
 * Subsequent child processes that are spawned when the TTY is busy instead get
 * to inherit a temporary file handle. Once the process completes, it will wait
 * to get the TTY and flush its temporary output file to the console. The
 * temporary is then deleted.
 */

#include "Exec.hpp"
#include "Common.hpp"
#include "Config.hpp"
#include "Mutex.hpp"
#include "BuildQueue.hpp"
#include "Atomic.hpp"
#include "SignalHandler.hpp"

#include <algorithm>

#if defined(TUNDRA_WIN32)

#include <assert.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>

namespace t2
{

static char*             s_TemporaryDir = nullptr;
static size_t            s_TemporaryDirLen = 0;
static DWORD             s_TundraPid;
static Mutex             s_FdMutex;

static HANDLE           *s_TempFiles;

static size_t CheckedAddSize(size_t a, size_t b)
{
  if (b > SIZE_MAX - a)
    Croak("buffer size overflow in Win32 process spawning");
  return a + b;
}

static char* FormatTempFilePath(const char* prefix, unsigned long pid, unsigned long seq)
{
  if (!s_TemporaryDir)
    Croak("ExecInit must be called before spawning Win32 processes");

  const bool need_sep = s_TemporaryDirLen > 0 &&
      s_TemporaryDir[s_TemporaryDirLen - 1] != '\\' &&
      s_TemporaryDir[s_TemporaryDirLen - 1] != '/';
  const size_t prefix_len = strlen(prefix);
  // 2 decimal unsigned longs (up to 20 digits each) + 2 dots + separator + NUL
  const size_t cap = CheckedAddSize(CheckedAddSize(s_TemporaryDirLen, prefix_len), 64);
  char* buf = (char*) malloc(cap);
  if (!buf)
    Croak("couldn't allocate temporary file path buffer");

  if (s_TemporaryDirLen > 0)
    memcpy(buf, s_TemporaryDir, s_TemporaryDirLen);
  size_t pos = s_TemporaryDirLen;
  if (need_sep)
    buf[pos++] = '\\';
  _snprintf(buf + pos, cap - pos, "%s.%lu.%lu", prefix, pid, seq);
  buf[cap - 1] = '\0';
  return buf;
}

static HANDLE AllocFd(int job_id)
{
  CHECK(job_id >= 0);
  HANDLE result = s_TempFiles[job_id];

  if (!result)
  {
    char* temp_path = FormatTempFilePath("tundra", (unsigned long) s_TundraPid, (unsigned long) job_id);
    DWORD access, sharemode, disp, flags;

    access    = GENERIC_WRITE | GENERIC_READ;
    sharemode = FILE_SHARE_WRITE;
    disp      = CREATE_ALWAYS;
    flags     = FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE;

    result = CreateFileA(temp_path, access, sharemode, NULL, disp, flags, NULL);

    if (INVALID_HANDLE_VALUE == result)
    {
      DWORD err = GetLastError();
      char err_msg[512];
      fprintf(stderr, "failed to create temporary file %s: Win32 error %lu (%s)\n",
        temp_path, (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
      free(temp_path);
      return INVALID_HANDLE_VALUE;
    }

    free(temp_path);

    SetHandleInformation(result, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);

    s_TempFiles[job_id] = result;
  }

  return result;
}

static void FreeFd(int job_id, HANDLE h)
{
  char buf[1024];
  HANDLE target = GetStdHandle(STD_OUTPUT_HANDLE);

  DWORD fsize = SetFilePointer(h, 0, NULL, FILE_CURRENT);

  // Rewind file position of the temporary file.
  SetFilePointer(h, 0, NULL, FILE_BEGIN);

  // Wait until we can take the TTY.
  MutexLock(&s_FdMutex);
  
  // Win32-specific hack to get rid of "Foo.cpp" output from visual studio's cl.exe
  if (fsize < sizeof(buf) - 1)
  {
    DWORD rb;
    if (ReadFile(h, buf, sizeof(buf) - 1, &rb, NULL))
    {
      buf[rb] = '\0';
      static const struct { const char* text; size_t len; } exts[] =
      {
        { ".cpp\r\n", 6 },
        { ".c++\r\n", 6 },
        { ".c\r\n",   4 },
        { ".CC\r\n",  5 },
        { ".cc\r\n",  5 }
      };

      int ext_index = -1;
      for (size_t i = 0; -1 == ext_index && i < ARRAY_SIZE(exts); ++i)
      {
        if (rb > exts[i].len && 0 == memcmp(buf + rb - exts[i].len, exts[i].text, exts[i].len))
        {
          ext_index = (int) i;
          break;
        }
      }

      bool is_src_file = false;
      if (ext_index >= 0)
      {
        is_src_file = true;
        for (DWORD i = 0; i < rb - exts[ext_index].len; ++i)
        {
          if (!isalnum(buf[i]))
          {
            is_src_file = false;
            break;
          }
        }
      }

      if (!is_src_file)
      {
        DWORD wb;
        WriteFile(target, buf, rb, &wb, NULL);
      }
      else
      {
        // Be silent
      }
    }
  }
  else
  {
    // Dump the contents of the temporary file to the TTY.
    for (;;)
    {
      DWORD rb, wb;
      if (!ReadFile(h, buf, sizeof(buf), &rb, NULL) || rb == 0)
        break;
      if (!WriteFile(target, buf, rb, &wb, NULL))
        break;
    }
  }

  // Mark the TTY as free again and wake waiters.
  MutexUnlock(&s_FdMutex);

  // Truncate the temporary file for reuse
  SetFilePointer(h, 0, NULL, FILE_BEGIN);
  SetEndOfFile(h);
}

struct ExecEnv
{
  WCHAR* m_WideBlock;
};

struct Win32EnvEntry
{
  const WCHAR* m_Entry;    // points into s_Win32EnvStrings ("NAME=VALUE\0")
  size_t       m_NameLen;  // in WCHARs before '='
  size_t       m_EntryLen; // total WCHARs including NUL terminator
};

struct Win32ChildEnvItem
{
  const WCHAR* m_Name;
  const WCHAR* m_Value;
  size_t       m_NameLen;
  size_t       m_ValueLen;
  int          m_Order;    // original index so duplicate keys keep the last value
};

static WCHAR*         s_Win32EnvStrings = nullptr;
static Win32EnvEntry* s_Win32Env        = nullptr;
static size_t         s_Win32EnvCount   = 0;

// Case-insensitive ordinal comparison matching Windows' RtlSetEnvironmentVariable
// ordering requirement for CREATE_UNICODE_ENVIRONMENT blocks.
static int CompareEnvNameWide(const WCHAR* a, size_t len_a, const WCHAR* b, size_t len_b)
{
  const WCHAR* pa = len_a > 0 ? a : L"";
  const WCHAR* pb = len_b > 0 ? b : L"";
  int cmp = CompareStringOrdinal(pa, int(len_a), pb, int(len_b), TRUE);
  if (0 == cmp)
    Croak("CompareStringOrdinal failed for environment variable name");
  return cmp - CSTR_EQUAL;
}

static bool Win32EnvEntryLess(const Win32EnvEntry& a, const Win32EnvEntry& b)
{
  return CompareEnvNameWide(a.m_Entry, a.m_NameLen, b.m_Entry, b.m_NameLen) < 0;
}

static bool Win32ChildEnvItemLess(const Win32ChildEnvItem& a, const Win32ChildEnvItem& b)
{
  int cmp = CompareEnvNameWide(a.m_Name, a.m_NameLen, b.m_Name, b.m_NameLen);
  if (0 != cmp)
    return cmp < 0;
  return a.m_Order < b.m_Order;
}

void ExecInit(int thread_count)
{
  static bool s_Initialized = false;
  if (s_Initialized)
    return;
  s_Initialized = true;

  s_TempFiles = (HANDLE*) calloc(thread_count, sizeof s_TempFiles[0]);
  if (!s_TempFiles)
    Croak("couldn't allocate temporary handle table");
  s_TundraPid = GetCurrentProcessId();

  // Query temporary directory path dynamically (no MAX_PATH fixed buffer).
  DWORD temp_cap = GetTempPathA(0, NULL);
  if (0 == temp_cap)
    CroakWin32("couldn't get temporary directory path");

  for (;;)
  {
    if (temp_cap == MAXDWORD)
      Croak("error: temporary directory path length overflow");
    char* dir_buf = (char*) malloc(CheckedAddSize(size_t(temp_cap), 1));
    if (!dir_buf)
      Croak("error: couldn't allocate temporary directory path buffer");

    DWORD len = GetTempPathA(temp_cap + 1, dir_buf);
    if (0 == len)
    {
      DWORD err = GetLastError();
      free(dir_buf);
      char err_msg[512];
      Croak("couldn't get temporary directory path: Win32 error %lu (%s)",
        (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
    }
    if (len <= temp_cap)
    {
      dir_buf[len] = '\0';
      s_TemporaryDir = dir_buf;
      s_TemporaryDirLen = size_t(len);
      break;
    }
    free(dir_buf);
    temp_cap = len;
  }

  MutexInit(&s_FdMutex);

  // Snapshot the parent environment directly as UTF-16 (no 128 KB fixed buffer
  // and no UTF-16 -> UTF-8 -> UTF-16 round-trip). Kept for process lifetime.
  WCHAR* wide_env = GetEnvironmentStringsW();
  s_Win32EnvStrings = wide_env;

  size_t env_count = 0;
  if (wide_env)
  {
    for (const WCHAR* p = wide_env; *p; p += wcslen(p) + 1)
    {
      const WCHAR* eq = wcschr(p, L'=');
      // Discard empty-name entries (such as "=C:=...") that Windows maintains internally.
      if (eq && eq != p)
        ++env_count;
    }
  }

  if (env_count > 0)
  {
    s_Win32Env = (Win32EnvEntry*) malloc(env_count * sizeof(Win32EnvEntry));
    if (!s_Win32Env)
      Croak("couldn't allocate parent environment index");

    size_t idx = 0;
    for (const WCHAR* p = wide_env; *p; p += wcslen(p) + 1)
    {
      const size_t len = wcslen(p);
      const WCHAR* eq = wcschr(p, L'=');
      if (eq && eq != p)
      {
        s_Win32Env[idx].m_Entry    = p;
        s_Win32Env[idx].m_NameLen  = size_t(eq - p);
        s_Win32Env[idx].m_EntryLen = len + 1;
        ++idx;
      }
    }

    // Ensure parent entries are sorted in case-insensitive ordinal order so
    // ExecCreateEnv() can two-way merge into a valid CREATE_UNICODE_ENVIRONMENT block.
    std::sort(s_Win32Env, s_Win32Env + env_count, Win32EnvEntryLess);
  }

  s_Win32EnvCount = env_count;
}

static size_t Utf8ToWideLen(const char* str, size_t byte_len)
{
  if (0 == byte_len)
    return 0;
  if (byte_len > size_t(INT_MAX))
    Croak("environment variable string too large");
  int needed = MultiByteToWideChar(CP_UTF8, 0, str, int(byte_len), NULL, 0);
  if (needed <= 0)
    Croak("failed measuring UTF-16 length for environment variable");
  return size_t(needed);
}

ExecEnv* ExecCreateEnv(int env_count, const EnvVariable* env_vars)
{
  if (env_count <= 0)
    return nullptr;

  if (env_count > (1 << 20))
    Croak("too many environment variables for child process");

  size_t total_override_wchars = 0;
  for (int i = 0; i < env_count; ++i)
  {
    total_override_wchars = CheckedAddSize(total_override_wchars, Utf8ToWideLen(env_vars[i].m_Name, strlen(env_vars[i].m_Name)));
    total_override_wchars = CheckedAddSize(total_override_wchars, Utf8ToWideLen(env_vars[i].m_Value, strlen(env_vars[i].m_Value)));
  }

  const size_t items_bytes = size_t(env_count) * sizeof(Win32ChildEnvItem);
  if (total_override_wchars > SIZE_MAX / sizeof(WCHAR))
    Croak("environment scratch size overflow");
  const size_t wide_bytes = total_override_wchars * sizeof(WCHAR);

  void* scratch = malloc(CheckedAddSize(items_bytes, wide_bytes));
  if (!scratch)
    Croak("couldn't allocate scratch table for child environment");

  Win32ChildEnvItem* items       = (Win32ChildEnvItem*) scratch;
  WCHAR*             wide_cursor = (WCHAR*) ((char*) scratch + items_bytes);

  for (int i = 0; i < env_count; ++i)
  {
    const size_t name_bytes  = strlen(env_vars[i].m_Name);
    const size_t value_bytes = strlen(env_vars[i].m_Value);
    const size_t name_wlen   = Utf8ToWideLen(env_vars[i].m_Name, name_bytes);
    const size_t value_wlen  = Utf8ToWideLen(env_vars[i].m_Value, value_bytes);

    WCHAR* wname = wide_cursor;
    if (name_wlen > 0)
    {
      MultiByteToWideChar(CP_UTF8, 0, env_vars[i].m_Name, int(name_bytes), wname, int(name_wlen));
      wide_cursor += name_wlen;
    }

    WCHAR* wvalue = wide_cursor;
    if (value_wlen > 0)
    {
      MultiByteToWideChar(CP_UTF8, 0, env_vars[i].m_Value, int(value_bytes), wvalue, int(value_wlen));
      wide_cursor += value_wlen;
    }

    items[i].m_Name     = wname;
    items[i].m_Value    = wvalue;
    items[i].m_NameLen  = name_wlen;
    items[i].m_ValueLen = value_wlen;
    items[i].m_Order    = i;
  }

  // Sort overrides in Windows' case-insensitive ordinal order and deduplicate
  // (keeping the highest m_Order so the last value wins).
  std::sort(items, items + env_count, Win32ChildEnvItemLess);

  int unique_count = 0;
  for (int i = 0; i < env_count; ++i)
  {
    if (unique_count > 0 &&
        0 == CompareEnvNameWide(items[unique_count - 1].m_Name, items[unique_count - 1].m_NameLen,
                                items[i].m_Name, items[i].m_NameLen))
    {
      items[unique_count - 1] = items[i];
    }
    else
    {
      items[unique_count++] = items[i];
    }
  }

  // Pass 1: compute exact UTF-16 output size via sorted two-way merge.
  size_t total_wchars = 0;
  size_t pi = 0;
  int    oi = 0;
  while (pi < s_Win32EnvCount && oi < unique_count)
  {
    int cmp = CompareEnvNameWide(s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_NameLen,
                                 items[oi].m_Name, items[oi].m_NameLen);
    if (cmp < 0)
    {
      total_wchars = CheckedAddSize(total_wchars, s_Win32Env[pi].m_EntryLen);
      ++pi;
    }
    else if (cmp > 0)
    {
      total_wchars = CheckedAddSize(total_wchars, items[oi].m_NameLen + 1 + items[oi].m_ValueLen + 1);
      ++oi;
    }
    else
    {
      // Override replaces parent entry (and any duplicate parent entries with the same folded name).
      total_wchars = CheckedAddSize(total_wchars, items[oi].m_NameLen + 1 + items[oi].m_ValueLen + 1);
      ++pi;
      while (pi < s_Win32EnvCount &&
             0 == CompareEnvNameWide(s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_NameLen,
                                     items[oi].m_Name, items[oi].m_NameLen))
        ++pi;
      ++oi;
    }
  }
  while (pi < s_Win32EnvCount)
  {
    total_wchars = CheckedAddSize(total_wchars, s_Win32Env[pi].m_EntryLen);
    ++pi;
  }
  while (oi < unique_count)
  {
    total_wchars = CheckedAddSize(total_wchars, items[oi].m_NameLen + 1 + items[oi].m_ValueLen + 1);
    ++oi;
  }

  // Double-NUL terminator (an empty block needs two NULs).
  const size_t block_wchars = total_wchars > 0 ? CheckedAddSize(total_wchars, 1) : 2;
  const size_t header_bytes = (sizeof(ExecEnv) + sizeof(WCHAR) - 1) & ~(sizeof(WCHAR) - 1);
  if (block_wchars > SIZE_MAX / sizeof(WCHAR))
  {
    free(scratch);
    Croak("environment block size overflow");
  }

  ExecEnv* env = (ExecEnv*) malloc(CheckedAddSize(header_bytes, block_wchars * sizeof(WCHAR)));
  if (!env)
  {
    free(scratch);
    Croak("couldn't allocate environment for child process");
  }

  WCHAR* dst = (WCHAR*) ((char*) env + header_bytes);
  env->m_WideBlock = dst;

  auto emit_override = [&dst](const Win32ChildEnvItem& item) {
    if (item.m_NameLen > 0)
    {
      memcpy(dst, item.m_Name, item.m_NameLen * sizeof(WCHAR));
      dst += item.m_NameLen;
    }
    *dst++ = L'=';
    if (item.m_ValueLen > 0)
    {
      memcpy(dst, item.m_Value, item.m_ValueLen * sizeof(WCHAR));
      dst += item.m_ValueLen;
    }
    *dst++ = L'\0';
  };

  // Pass 2: emit sorted two-way merge into the single UTF-16 output block.
  pi = 0;
  oi = 0;
  while (pi < s_Win32EnvCount && oi < unique_count)
  {
    int cmp = CompareEnvNameWide(s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_NameLen,
                                 items[oi].m_Name, items[oi].m_NameLen);
    if (cmp < 0)
    {
      memcpy(dst, s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_EntryLen * sizeof(WCHAR));
      dst += s_Win32Env[pi].m_EntryLen;
      ++pi;
    }
    else if (cmp > 0)
    {
      emit_override(items[oi]);
      ++oi;
    }
    else
    {
      emit_override(items[oi]);
      ++pi;
      while (pi < s_Win32EnvCount &&
             0 == CompareEnvNameWide(s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_NameLen,
                                     items[oi].m_Name, items[oi].m_NameLen))
        ++pi;
      ++oi;
    }
  }
  while (pi < s_Win32EnvCount)
  {
    memcpy(dst, s_Win32Env[pi].m_Entry, s_Win32Env[pi].m_EntryLen * sizeof(WCHAR));
    dst += s_Win32Env[pi].m_EntryLen;
    ++pi;
  }
  while (oi < unique_count)
  {
    emit_override(items[oi]);
    ++oi;
  }

  if (0 == total_wchars)
    *dst++ = L'\0';
  *dst++ = L'\0';

  free(scratch);
  return env;
}

void ExecDestroyEnv(ExecEnv* env)
{
  free(env);
}

static void
PrintLineToHandle(HANDLE h, const char *str)
{
  DWORD bw;
  WriteFile(h, str, (DWORD) strlen(str), &bw, NULL);
  WriteFile(h, "\r\n", 2, &bw, NULL);
}

/*
   Win32Spawn -- spawn and wait for a a sub-process on Windows.

   We would like to say:

    return (int) _spawnlpe(_P_WAIT, "cmd", "/c", cmd_line, NULL, env);

   but it turns out spawnlpe() isn't thread-safe (MSVC2008) when setting
   environment data!  So we're doing it the hard way. It also would set the
   environment in the right way as we want to define our environment strings in
   addition to whatever is already set, not replace everything.
 */

static int Win32Spawn(int job_id, const char *cmd_line, const ExecEnv *env, const char *annotation, const char* echo_cmdline)
{
  static const char cmd_prefix[] = "cmd.exe /c \"";
  static const size_t cmd_prefix_len = sizeof(cmd_prefix) - 1;
  HANDLE output_handle;
  STARTUPINFO sinfo;
  PROCESS_INFORMATION pinfo;

  MutexLock(&s_FdMutex);
  {
    HANDLE target = GetStdHandle(STD_OUTPUT_HANDLE);
    const char crlf[] = "\r\n";
    DWORD wb;
    if (annotation)
    {
      WriteFile(target, annotation, (DWORD) strlen(annotation), &wb, NULL);
      WriteFile(target, crlf, 2, &wb, NULL);
    }
    if (echo_cmdline)
    {
      WriteFile(target, echo_cmdline, (DWORD) strlen(echo_cmdline), &wb, NULL);
      WriteFile(target, crlf, 2, &wb, NULL);
    }
  }
  MutexUnlock(&s_FdMutex);

  output_handle = AllocFd(job_id);
  if (INVALID_HANDLE_VALUE == output_handle)
    return 1;

  const size_t cmd_len = strlen(cmd_line);
  const size_t buf_size = CheckedAddSize(CheckedAddSize(cmd_prefix_len, cmd_len), 2); // closing '"' + NUL
  char* buffer = (char*) malloc(buf_size);
  if (!buffer)
  {
    PrintLineToHandle(output_handle, "ERROR: Couldn't allocate command line buffer.");
    FreeFd(job_id, output_handle);
    return 1;
  }
  memcpy(buffer, cmd_prefix, cmd_prefix_len);
  memcpy(buffer + cmd_prefix_len, cmd_line, cmd_len);
  buffer[cmd_prefix_len + cmd_len] = '"';
  buffer[cmd_prefix_len + cmd_len + 1] = '\0';

  memset(&pinfo, 0, sizeof(pinfo));
  memset(&sinfo, 0, sizeof(sinfo));
  sinfo.cb = sizeof(sinfo);
  sinfo.hStdInput = NULL;
  sinfo.hStdOutput = sinfo.hStdError = output_handle;
  sinfo.dwFlags = STARTF_USESTDHANDLES;

  HANDLE job_object = CreateJobObject(NULL, NULL);
  if (!job_object)
  {
    DWORD err = GetLastError();
    free(buffer);
    char err_msg[512];
    char error[640];
    _snprintf(error, sizeof error, "ERROR: Couldn't create job object. Win32 error = %lu (%s)",
      (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
    error[sizeof(error) - 1] = '\0';
    PrintLineToHandle(output_handle, error);
    FreeFd(job_id, output_handle);
    return 1;
  }

  DWORD result_code = 1;
  DWORD creation_flags = CREATE_SUSPENDED | (env ? CREATE_UNICODE_ENVIRONMENT : 0);
  LPVOID env_block = env ? (LPVOID) env->m_WideBlock : NULL;

  BOOL launched = CreateProcessA(NULL, buffer, NULL, NULL, TRUE, creation_flags, env_block, NULL, &sinfo, &pinfo);
  const DWORD launch_err = launched ? 0 : GetLastError();
  free(buffer);

  if (launched)
  {
    AssignProcessToJobObject(job_object, pinfo.hProcess);
    ResumeThread(pinfo.hThread);

    CloseHandle(pinfo.hThread);

    HANDLE handles[2];
    handles[0] = pinfo.hProcess;
    handles[1] = SignalGetHandle();

    switch (WaitForMultipleObjects(2, handles, FALSE, INFINITE))
    {
    case WAIT_OBJECT_0:
      // OK - command ran to completion.
      GetExitCodeProcess(pinfo.hProcess, &result_code);
      break;

    case WAIT_OBJECT_0 + 1:
      // We have been interrupted - kill the program.
      TerminateJobObject(job_object, 1);
      WaitForSingleObject(pinfo.hProcess, INFINITE);
      // Leave result_code at 1 to indicate failed build.
      break;
    }

    CloseHandle(pinfo.hProcess);
  }
  else
  {
    char err_msg[512];
    char error[640];
    _snprintf(error, sizeof error, "ERROR: Couldn't launch process. Win32 error = %lu (%s)",
      (unsigned long) launch_err, FormatWin32Error((uint32_t) launch_err, err_msg, sizeof(err_msg)));
    error[sizeof(error) - 1] = '\0';
    PrintLineToHandle(output_handle, error);
  }

  CloseHandle(job_object);

  FreeFd(job_id, output_handle);

  return (int) result_code;
}

static void ReplaceNewlinesWithSpaces(char* str, size_t len)
{
  for (size_t i = 0; i < len; ++i)
  {
    if (str[i] == '\n')
      str[i] = ' ';
  }
}

ExecResult ExecuteProcess(
      const char*         cmd_line,
      int                 env_count,
      const EnvVariable*  env_vars,
      int                 job_id,
      int                 echo_cmdline,
      const char*         annotation)
{
  ExecEnv* env = ExecCreateEnv(env_count, env_vars);
  ExecResult result = ExecuteProcess(cmd_line, env, job_id, echo_cmdline, annotation);
  ExecDestroyEnv(env);
  return result;
}

ExecResult ExecuteProcess(
      const char*         cmd_line,
      const ExecEnv*      env,
      int                 job_id,
      int                 echo_cmdline,
      const char*         annotation)
{
  static const char response_prefix[] = "@RESPONSE|";
  static const char response_suffix_char = '|';
  static const char always_response_prefix[] = "@RESPONSE!";
  static const char always_response_suffix_char = '!';
  static_assert(sizeof response_prefix == sizeof always_response_prefix, "Response prefix lengths differ");
  static const size_t response_prefix_len = sizeof(response_prefix) - 1;
  char response_suffix = response_suffix_char;
  const char* response;

  if (NULL == (response = strstr(cmd_line, response_prefix)))
  {
    if (NULL != (response = strstr(cmd_line, always_response_prefix)))
    {
      response_suffix = always_response_suffix_char;
    }
  }

  ExecResult result;
  result.m_WasSignalled = false;
  result.m_ReturnCode   = 1;

  /* scan for a @RESPONSE|<option>|.... section at the end of the command line */
  if (NULL != response)
  {
    const size_t cmd_len = strlen(cmd_line);
    const char *option, *option_end;

    option = response + response_prefix_len;

    if (NULL == (option_end = strchr(option, response_suffix)))
    {
      fprintf(stderr, "badly formatted @RESPONSE section; missing %c after option: %s\n", response_suffix, cmd_line);
      return result;
    }

    const size_t pre_len = size_t(response - cmd_line);
    const size_t opt_len = size_t(option_end - option);

    /* Limit on XP and later is 8191 chars; but play it safe */
    if (response_suffix == always_response_suffix_char || cmd_len > 8000)
    {
      static uint32_t s_ResponseSequence = 0;
      uint32_t sequence = AtomicIncrement(&s_ResponseSequence);
      char* response_file = FormatTempFilePath("tundra.resp", (unsigned long) s_TundraPid, (unsigned long) sequence);
      const size_t resp_len = strlen(response_file);

      {
        HANDLE hf = CreateFileA(response_file, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (INVALID_HANDLE_VALUE == hf)
        {
          DWORD err = GetLastError();
          char err_msg[512];
          fprintf(stderr, "couldn't create response file %s: Win32 error %lu (%s)\n",
            response_file, (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
          free(response_file);
          return result;
        }

        const char* payload = option_end + 1;
        const size_t payload_len = strlen(payload);
        size_t total_written = 0;
        while (total_written < payload_len)
        {
          const DWORD chunk = (DWORD) std::min(payload_len - total_written, size_t(INT_MAX));
          DWORD written = 0;
          if (!WriteFile(hf, payload + total_written, chunk, &written, NULL))
          {
            DWORD err = GetLastError();
            char err_msg[512];
            fprintf(stderr, "couldn't write response file %s: Win32 error %lu (%s)\n",
              response_file, (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
            CloseHandle(hf);
            remove(response_file);
            free(response_file);
            return result;
          }
          if (0 == written)
          {
            fprintf(stderr, "couldn't write response file %s: zero bytes written\n", response_file);
            CloseHandle(hf);
            remove(response_file);
            free(response_file);
            return result;
          }
          total_written += written;
        }

        if (!CloseHandle(hf))
        {
          DWORD err = GetLastError();
          char err_msg[512];
          fprintf(stderr, "couldn't close response file %s: Win32 error %lu (%s)\n",
            response_file, (unsigned long) err, FormatWin32Error((uint32_t) err, err_msg, sizeof(err_msg)));
          remove(response_file);
          free(response_file);
          return result;
        }
        hf = NULL;
      }

      // Format "<command> <option><response_file>" dynamically with no fixed-length cap.
      const size_t new_cmd_size = CheckedAddSize(CheckedAddSize(pre_len, opt_len), CheckedAddSize(resp_len, 2));
      char* new_cmd = (char*) malloc(new_cmd_size);
      if (!new_cmd)
      {
        fprintf(stderr, "couldn't allocate command line buffer for response file\n");
        remove(response_file);
        free(response_file);
        return result;
      }

      char* p = new_cmd;
      memcpy(p, cmd_line, pre_len);
      p += pre_len;
      *p++ = ' ';
      memcpy(p, option, opt_len);
      p += opt_len;
      memcpy(p, response_file, resp_len);
      p += resp_len;
      *p = '\0';

      int cmd_result = Win32Spawn(job_id, new_cmd, env, annotation, echo_cmdline ? cmd_line : NULL);

      free(new_cmd);
      remove(response_file);
      free(response_file);
      result.m_ReturnCode = cmd_result;
      return result;
    }
    else
    {
      const char* post = option_end + 1;
      const size_t post_len = strlen(post);
      const size_t total_len = CheckedAddSize(pre_len, post_len);
      char* new_cmd = (char*) malloc(CheckedAddSize(total_len, 1));
      if (!new_cmd)
      {
        fprintf(stderr, "couldn't allocate command line buffer\n");
        return result;
      }

      memcpy(new_cmd, cmd_line, pre_len);
      memcpy(new_cmd + pre_len, post, post_len + 1);

      /* Drop any newlines in the command line. They are needed for response
       * files only to make sure the max length doesn't exceed 128 kb */
      ReplaceNewlinesWithSpaces(new_cmd, total_len);

      result.m_ReturnCode = Win32Spawn(job_id, new_cmd, env, annotation, echo_cmdline ? cmd_line : NULL);
      free(new_cmd);
      return result;
    }
  }
  else
  {
    const size_t cmd_len = strlen(cmd_line);
    char* new_cmd = (char*) malloc(CheckedAddSize(cmd_len, 1));
    if (!new_cmd)
    {
      fprintf(stderr, "couldn't allocate command line buffer\n");
      return result;
    }

    /* Drop any newlines in the command line. They are needed for response
     * files only to make sure the max length doesn't exceed 128 kb */
    memcpy(new_cmd, cmd_line, cmd_len + 1);
    ReplaceNewlinesWithSpaces(new_cmd, cmd_len);

    result.m_ReturnCode = Win32Spawn(job_id, new_cmd, env, annotation, echo_cmdline ? cmd_line : NULL);
    free(new_cmd);
    return result;
  }
}

}

#endif /* TUNDRA_WIN32 */
