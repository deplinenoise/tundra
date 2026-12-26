#include "Config.hpp"

#if defined(TUNDRA_UNIX)

#include "Exec.hpp"
#include "MemoryMappedFile.hpp"
#include "TestHarness.hpp"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <set>
#include <string>
#include <sys/resource.h>
#include <thread>
#include <time.h>
#include <unistd.h>
#include <vector>

using namespace t2;

class ExecTest : public ::testing::Test
{
protected:
  static void SetUpTestCase()
  {
    static bool initialized = false;
    if (!initialized)
    {
      ExecInit(4);
      initialized = true;
    }
  }

  static int Run(const char* cmd, int env_count = 0, const EnvVariable* env = nullptr, int job_id = 0)
  {
    return ExecuteProcess(cmd, env_count, env, job_id, /*echo_cmdline:*/ 1, /*annotation:*/ nullptr).m_ReturnCode;
  }
};

TEST_F(ExecTest, ExitCodeIsReported)
{
  ASSERT_EQ(0, Run("true"));
  ASSERT_EQ(3, Run("exit 3"));
}

TEST_F(ExecTest, UnknownCommandFails)
{
  ASSERT_NE(0, Run("t2-no-such-command-anywhere 2>/dev/null"));
}

TEST_F(ExecTest, EnvironmentIsApplied)
{
  setenv("T2_TEST_INHERITED", "inherited", 1);
  setenv("T2_TEST_OVERRIDDEN", "old", 1);

  const EnvVariable env[] = {
    { "T2_TEST_NEW",        "new value" },
    { "T2_TEST_OVERRIDDEN", "overridden" },
  };

  // Variables from the node are added, override inherited ones, and leave the rest alone.
  EXPECT_EQ(0, Run("test \"$T2_TEST_NEW\" = 'new value'", 2, env));
  EXPECT_EQ(0, Run("test \"$T2_TEST_OVERRIDDEN\" = overridden", 2, env));
  EXPECT_EQ(0, Run("test \"$T2_TEST_INHERITED\" = inherited", 2, env));

  // The parent's own environment is not changed.
  EXPECT_STREQ("old", getenv("T2_TEST_OVERRIDDEN"));
  EXPECT_EQ(nullptr, getenv("T2_TEST_NEW"));

  unsetenv("T2_TEST_INHERITED");
  unsetenv("T2_TEST_OVERRIDDEN");
}

// Only variables with exactly the given names are replaced - not ones whose
// names merely start with, or are a prefix of, one of them - whatever order
// the node's variables come in.
TEST_F(ExecTest, EnvironmentReplacesExactNamesOnly)
{
  setenv("T2_A", "inherited a", 1);
  setenv("T2_AB", "inherited ab", 1);
  setenv("T2_ABC", "inherited abc", 1);
  setenv("T2_Z", "inherited z", 1);

  const EnvVariable env[] = {
    { "T2_Z",   "new z" },
    { "T2_AB",  "new ab" },
    { "T2_M",   "new m" },
    { "T2_",    "new empty suffix" },
  };

  EXPECT_EQ(0, Run("test \"$T2_A\" = 'inherited a'", 4, env));
  EXPECT_EQ(0, Run("test \"$T2_AB\" = 'new ab'", 4, env));
  EXPECT_EQ(0, Run("test \"$T2_ABC\" = 'inherited abc'", 4, env));
  EXPECT_EQ(0, Run("test \"$T2_Z\" = 'new z'", 4, env));
  EXPECT_EQ(0, Run("test \"$T2_M\" = 'new m'", 4, env));
  EXPECT_EQ(0, Run("test \"$T2_\" = 'new empty suffix'", 4, env));
  // Each variable appears once.
  EXPECT_EQ(0, Run("test $(env | grep -c '^T2_AB=') = 1", 4, env));

  unsetenv("T2_A");
  unsetenv("T2_AB");
  unsetenv("T2_ABC");
  unsetenv("T2_Z");
}

// All output a command writes must be shown, even when it exits immediately
// after writing more than one read's worth to both stdout and stderr.
TEST_F(ExecTest, OutputIsNotLostWhenCommandExits)
{
  const char* cmd = "printf '%060000d\\n' 0; printf '%060000d\\n' 0 >&2";

  for (int i = 0; i < 20; ++i)
  {
    ::testing::internal::CaptureStdout();
    ::testing::internal::CaptureStderr();
    int rc = ExecuteProcess(cmd, 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr).m_ReturnCode;
    std::string out = ::testing::internal::GetCapturedStdout();
    std::string err = ::testing::internal::GetCapturedStderr();

    ASSERT_EQ(0, rc);
    ASSERT_EQ(60001u, out.size()) << "iteration " << i;
    ASSERT_EQ(60001u, err.size()) << "iteration " << i;
  }
}

// A command that leaves a background process running (which keeps the
// output pipes open) must not make the build wait for that process.
TEST_F(ExecTest, DoesNotWaitForBackgroundProcesses)
{
  time_t start = time(nullptr);
  ::testing::internal::CaptureStdout();
  int rc = ExecuteProcess("sleep 5 & echo started", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr).m_ReturnCode;
  std::string out = ::testing::internal::GetCapturedStdout();

  ASSERT_EQ(0, rc);
  ASSERT_LT(time(nullptr) - start, 3);
  ASSERT_EQ("started\n", out);
}

// If the exit status can't be collected, that is a failure of the command,
// not a signal - a signal would stop the whole build as if interrupted.
TEST_F(ExecTest, LostExitStatusIsNotReportedAsSignal)
{
  // With SIGCHLD ignored, children are reaped automatically and waitpid() fails with ECHILD.
  struct sigaction ignore, old;
  memset(&ignore, 0, sizeof ignore);
  ignore.sa_handler = SIG_IGN;
  ASSERT_EQ(0, sigaction(SIGCHLD, &ignore, &old));

  ::testing::internal::CaptureStdout();
  ExecResult result = ExecuteProcess("true", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  ::testing::internal::GetCapturedStdout();

  sigaction(SIGCHLD, &old, nullptr);

  ASSERT_NE(0, result.m_ReturnCode);
  ASSERT_FALSE(result.m_WasSignalled);
}

static int FailingPoll(struct pollfd*, int, int)
{
  errno = ENOMEM;
  return -1;
}

// If poll() fails, the command must not be left blocked writing to a pipe
// that is full and no longer read - with tundra blocked waiting for it. And
// the command failing because of that (SIGPIPE) is a failure of the command,
// not a signal that would stop the whole build as if interrupted.
TEST_F(ExecTest, PollFailureDoesNotHang)
{
  // A hang kills the test run (SIGALRM) instead of blocking it forever.
  alarm(30);

  ExecPollFunction saved = g_ExecPoll;
  g_ExecPoll = FailingPoll;

  ::testing::internal::CaptureStdout();
  ::testing::internal::CaptureStderr();
  // "exec", so that the shell doesn't stand between the command and tundra
  // and report its death by SIGPIPE as an exit code.
  ExecResult result = ExecuteProcess("exec head -c 1000000 /dev/zero", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  ::testing::internal::GetCapturedStdout();
  ::testing::internal::GetCapturedStderr();

  g_ExecPoll = saved;
  alarm(0);

  ASSERT_NE(0, result.m_ReturnCode);
  ASSERT_FALSE(result.m_WasSignalled);
}

// The descriptors a command has open after running "prefix", as listed by
// "ls /dev/fd" (which includes the one ls opens to read the directory).
// With no prefix, that's what it inherited. Fails the test on error.
static std::set<int> CommandDescriptors(int job_id, const char* prefix = "")
{
  std::string cmd = std::string(prefix) + "ls /dev/fd";
  ::testing::internal::CaptureStdout();
  int rc = ExecuteProcess(cmd.c_str(), 0, nullptr, job_id, /*echo_cmdline:*/ 0, nullptr).m_ReturnCode;
  std::string out = ::testing::internal::GetCapturedStdout();
  EXPECT_EQ(0, rc) << cmd;

  std::set<int> fds;
  const char* p = out.c_str();
  while (*p)
  {
    char* end;
    long fd = strtol(p, &end, 10);
    if (end == p)
      ++p;
    else
    {
      fds.insert(int(fd));
      p = end;
    }
  }
  return fds;
}

// Checks that an extra open descriptor shows up in CommandDescriptors(). It
// doesn't where /dev/fd lists only 0-2 (FreeBSD without fdescfs). The extra
// descriptor must be one the command doesn't have open already - perhaps
// inherited from whatever runs the tests - and the shell only takes 0-9.
static bool CanDetectInheritedDescriptors(const std::set<int>& baseline)
{
  for (int fd = 3; fd <= 9; ++fd)
  {
    if (0 == baseline.count(fd))
    {
      std::string prefix = "exec " + std::to_string(fd) + "</dev/null; ";
      return CommandDescriptors(0, prefix.c_str()).size() == baseline.size() + 1;
    }
  }
  return false;
}

// A command must not inherit the pipes of another command running at the same time.
TEST_F(ExecTest, CommandsDoNotInheritEachOthersPipes)
{
  std::set<int> baseline = CommandDescriptors(0);
  ASSERT_FALSE(baseline.empty());
  if (!CanDetectInheritedDescriptors(baseline))
  {
    printf("skipped: /dev/fd doesn't list inherited descriptors here\n");
    return;
  }

  std::thread other([] {
    Run("sleep 1", 0, nullptr, 1);
  });

  // Give the other command time to start.
  usleep(200 * 1000);

  std::set<int> inherited = CommandDescriptors(2);

  other.join();

  ASSERT_EQ(baseline.size(), inherited.size());
}

// A command must not inherit files tundra has open: mapped state files
// (which stay open for the whole build) and files opened for reading or
// writing on other threads - none of which are opened close-on-exec.
TEST_F(ExecTest, CommandsDoNotInheritTundrasFiles)
{
  std::set<int> baseline = CommandDescriptors(0);
  ASSERT_FALSE(baseline.empty());
  if (!CanDetectInheritedDescriptors(baseline))
  {
    printf("skipped: /dev/fd doesn't list inherited descriptors here\n");
    return;
  }

  std::string fn = std::string(::testing::TempDir()) + "t2-exec-test-file.bin";
  FILE* w = fopen(fn.c_str(), "wb");
  ASSERT_NE(nullptr, w);
  fputs("some data", w);
  fflush(w);

  FILE* r = fopen(fn.c_str(), "rb");
  int fd = open(fn.c_str(), O_RDONLY);
  MemoryMappedFile mapping;
  MmapFileInit(&mapping);
  MmapFileMap(&mapping, fn.c_str());

  std::set<int> inherited = CommandDescriptors(0);

  bool mapped = MmapFileValid(&mapping);
  MmapFileDestroy(&mapping);
  if (-1 != fd)
    close(fd);
  if (r)
    fclose(r);
  fclose(w);
  remove(fn.c_str());

  ASSERT_NE(nullptr, r);
  ASSERT_NE(-1, fd);
  ASSERT_TRUE(mapped);
  ASSERT_EQ(baseline.size(), inherited.size());
}

// Holds descriptors open and restores the open file limit on every exit
// path, including a failed assertion.
struct DescriptorHog
{
  struct rlimit    m_OldLimit;
  bool             m_RestoreLimit = false;
  std::vector<int> m_Fds;

  ~DescriptorHog()
  {
    for (int f : m_Fds)
      close(f);
    if (m_RestoreLimit)
      setrlimit(RLIMIT_NOFILE, &m_OldLimit);
  }
};

// Commands must still run when the build has many files open, so that its
// pipes get descriptor numbers beyond select()'s FD_SETSIZE limit.
// (A regression to select() corrupts the stack rather than failing cleanly:
// AddressSanitizer or _FORTIFY_SOURCE builds report it reliably.)
TEST_F(ExecTest, WorksWithHighDescriptorNumbers)
{
  const int kTarget = FD_SETSIZE + 64;

  DescriptorHog hog;

  struct rlimit lim;
  ASSERT_EQ(0, getrlimit(RLIMIT_NOFILE, &lim));
  hog.m_OldLimit = lim;
  if (lim.rlim_cur < rlim_t(kTarget + 64))
  {
    if (lim.rlim_max != RLIM_INFINITY && lim.rlim_max < rlim_t(kTarget + 64))
    {
      printf("skipped: can't raise the open file limit high enough\n");
      return;
    }
    lim.rlim_cur = kTarget + 64;
    ASSERT_EQ(0, setrlimit(RLIMIT_NOFILE, &lim));
    hog.m_RestoreLimit = true;
  }

  int fd;
  do
  {
    fd = open("/dev/null", O_RDONLY | O_CLOEXEC);
    ASSERT_NE(-1, fd) << strerror(errno);
    hog.m_Fds.push_back(fd);
  } while (fd < kTarget);

  // Every lower descriptor is now in use, so the command's pipes are
  // allocated at or above FD_SETSIZE. Check that this really holds.
  int probe = open("/dev/null", O_RDONLY | O_CLOEXEC);
  ASSERT_GE(probe, FD_SETSIZE);
  close(probe);

  ::testing::internal::CaptureStdout();
  int rc = ExecuteProcess("printf hello; exit 4", 0, nullptr, 0, /*echo_cmdline:*/ 1, nullptr).m_ReturnCode;
  std::string out = ::testing::internal::GetCapturedStdout();

  ASSERT_EQ(4, rc);
  ASSERT_NE(std::string::npos, out.find("hello"));
}

#endif
