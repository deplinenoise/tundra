#ifndef EXEC_HPP
#define EXEC_HPP

#include "Config.hpp"

struct pollfd;

namespace t2
{
  struct EnvVariable
  {
    const char *m_Name;
    const char *m_Value;
  };

  struct ExecEnv;

  struct ExecResult
  {
    int     m_ReturnCode;
    bool    m_WasSignalled;
  };

  void ExecInit(int thread_count);

  // Materializes a reusable child environment (parent environment + env_vars
  // overrides). Immutable once created and safe to share across worker threads
  // without locking. Returns nullptr when env_count <= 0 (inherit parent env).
  ExecEnv* ExecCreateEnv(int env_count, const EnvVariable* env_vars);
  void     ExecDestroyEnv(ExecEnv* env);

#if defined(TUNDRA_UNIX)
  // For tests only: hooks and internal entry points to test failure paths,
  // descriptor-closing fallbacks, and child environment construction directly.
  typedef int (*ExecPollFunction)(struct ::pollfd* fds, int count, int timeout_ms);
  extern ExecPollFunction g_ExecPoll;

  enum ExecCloseMode
  {
    kExecCloseAuto   = 0, // Normal: close_range -> /proc/self/fd -> fd loop
    kExecCloseProcFd = 1, // Skip close_range, use /proc/self/fd (Linux)
    kExecCloseLoop   = 2  // Skip close_range and /proc/self/fd, use fd loop
  };
  extern ExecCloseMode g_ExecCloseMode;

  char** ExecBuildChildEnvironmentForTest(char* const* base_env, int env_count, const EnvVariable* env_vars);
  int    ExecInheritedDescriptorLimitForTest();
  bool   ExecCloseDescriptorsListedInProcForTest();
#endif

  ExecResult ExecuteProcess(
        const char*         cmd_line,
        int                 env_count,
        const EnvVariable*  env_vars,
        int                 job_id,
        int                 echo_cmdline,
        const char*         annotation);

  ExecResult ExecuteProcess(
        const char*         cmd_line,
        const ExecEnv*      env,
        int                 job_id,
        int                 echo_cmdline,
        const char*         annotation);
}

#endif
