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

  struct ExecResult
  {
    int     m_ReturnCode;
    bool    m_WasSignalled;
  };

  void ExecInit(int thread_count);

#if defined(TUNDRA_UNIX)
  // For tests only: the poll() used to wait for command output, so a test can
  // make it fail. Defaults to poll().
  typedef int (*ExecPollFunction)(struct ::pollfd* fds, int count, int timeout_ms);
  extern ExecPollFunction g_ExecPoll;
#endif

  ExecResult ExecuteProcess(
        const char*         cmd_line,
        int                 env_count,
        const EnvVariable*  env_vars,
        int                 job_id,
        int                 echo_cmdline,
        const char*         annotation);
}

#endif
