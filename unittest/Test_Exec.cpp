#include "Config.hpp"

#if defined(TUNDRA_UNIX)

#include "Exec.hpp"
#include "MemoryMappedFile.hpp"
#include "TestHarness.hpp"

#include <atomic>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <map>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <set>
#include <string>
#include <sys/resource.h>
#include <sys/wait.h>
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

// Duplicate variable names in env_vars: the last value wins and the variable
// appears only once, matching setenv(..., overwrite=1).
TEST_F(ExecTest, EnvironmentDuplicatesLastWins)
{
  const EnvVariable env[] = {
    { "T2_DUP", "first" },
    { "T2_OTHER", "ok" },
    { "T2_DUP", "second" },
  };

  EXPECT_EQ(0, Run("test \"$T2_DUP\" = second", 3, env));
  EXPECT_EQ(0, Run("test \"$T2_OTHER\" = ok", 3, env));
  EXPECT_EQ(0, Run("test $(env | grep -c '^T2_DUP=') = 1", 3, env));
}

// Distinct names with identical 32-bit DJB-2 hashes ("T2_Ab" and "T2_BA":
// 'A'*33+'b' == 'B'*33+'A') must not collide into false replacements or merges.
TEST_F(ExecTest, EnvironmentHandlesHashCollisions)
{
  ASSERT_EQ(Djb2Hash("T2_Ab"), Djb2Hash("T2_BA"));

  setenv("T2_Ab", "inherited_ab", 1);
  setenv("T2_BA", "inherited_ba", 1);

  const EnvVariable only_ba[] = {
    { "T2_BA", "new_ba" },
  };
  EXPECT_EQ(0, Run("test \"$T2_Ab\" = inherited_ab && test \"$T2_BA\" = new_ba", 1, only_ba));

  const EnvVariable both[] = {
    { "T2_Ab", "new_ab_1" },
    { "T2_BA", "new_ba" },
    { "T2_Ab", "new_ab_2" },
  };
  EXPECT_EQ(0, Run("test \"$T2_Ab\" = new_ab_2 && test \"$T2_BA\" = new_ba", 3, both));

  unsetenv("T2_Ab");
  unsetenv("T2_BA");
}

// Exercises the heap-allocated scratch table path (> 64 env vars).
TEST_F(ExecTest, EnvironmentManyVariables)
{
  std::vector<std::string> names;
  std::vector<std::string> values;
  std::vector<EnvVariable> env;
  names.reserve(80);
  values.reserve(80);
  env.reserve(81);

  for (int i = 0; i < 80; ++i)
  {
    names.push_back("T2_MANY_" + std::to_string(i));
    values.push_back("val_" + std::to_string(i));
    env.push_back({ names.back().c_str(), values.back().c_str() });
  }
  env.push_back({ names[0].c_str(), "val_0_updated" });

  EXPECT_EQ(0, Run("test \"$T2_MANY_0\" = val_0_updated && test \"$T2_MANY_79\" = val_79", int(env.size()), env.data()));
}

// Commands must still run cleanly when tundra itself was started with stdin,
// stdout or stderr closed (so pipe() would otherwise allocate fds 0..2).
TEST_F(ExecTest, WorksWithClosedStdio)
{
  // Flush stdio before closing 0..2 so nothing is buffered against them.
  fflush(stdout);
  fflush(stderr);

  int saved_in  = dup(STDIN_FILENO);
  int saved_out = dup(STDOUT_FILENO);
  int saved_err = dup(STDERR_FILENO);
  ASSERT_NE(-1, saved_in);
  ASSERT_NE(-1, saved_out);
  ASSERT_NE(-1, saved_err);

  // Case 1: stdout and stderr closed (pipe ends must not collide with 1/2).
  close(STDOUT_FILENO);
  close(STDERR_FILENO);
  ExecResult r1 = ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  dup2(saved_out, STDOUT_FILENO);
  dup2(saved_err, STDERR_FILENO);

  // Case 2: all of stdin, stdout and stderr closed.
  close(STDIN_FILENO);
  close(STDOUT_FILENO);
  close(STDERR_FILENO);
  ExecResult r2 = ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  dup2(saved_in,  STDIN_FILENO);
  dup2(saved_out, STDOUT_FILENO);
  dup2(saved_err, STDERR_FILENO);

  // Case 3..5: each standard descriptor closed individually.
  close(STDIN_FILENO);
  ExecResult r3 = ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  dup2(saved_in, STDIN_FILENO);

  close(STDOUT_FILENO);
  ExecResult r4 = ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  dup2(saved_out, STDOUT_FILENO);

  close(STDERR_FILENO);
  ExecResult r5 = ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  dup2(saved_err, STDERR_FILENO);

  close(saved_in);
  close(saved_out);
  close(saved_err);

  ASSERT_EQ(0, r1.m_ReturnCode);
  ASSERT_EQ(0, r2.m_ReturnCode);
  ASSERT_EQ(0, r3.m_ReturnCode);
  ASSERT_EQ(0, r4.m_ReturnCode);
  ASSERT_EQ(0, r5.m_ReturnCode);
}

// When started with stdio closed, ExecInit() occupies descriptors 0..2 with
// /dev/null so concurrent worker threads cannot race over pipe fds in 0..2.
TEST_F(ExecTest, ExecInitSanitizesClosedStdioForConcurrentJobs)
{
  fflush(stdout);
  fflush(stderr);

  int saved_in  = dup(STDIN_FILENO);
  int saved_out = dup(STDOUT_FILENO);
  int saved_err = dup(STDERR_FILENO);
  ASSERT_NE(-1, saved_in);
  ASSERT_NE(-1, saved_out);
  ASSERT_NE(-1, saved_err);

  close(STDIN_FILENO);
  close(STDOUT_FILENO);
  close(STDERR_FILENO);

  ExecInit(4);

  int in_ok  = fcntl(STDIN_FILENO, F_GETFD);
  int out_ok = fcntl(STDOUT_FILENO, F_GETFD);
  int err_ok = fcntl(STDERR_FILENO, F_GETFD);

  bool ok1 = true;
  bool ok2 = true;
  std::thread t1([&] {
    for (int i = 0; i < 10; ++i)
      if (0 != ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 0, 0, nullptr).m_ReturnCode)
        ok1 = false;
  });
  std::thread t2([&] {
    for (int i = 0; i < 10; ++i)
      if (0 != ExecuteProcess("echo out >&1 && echo err >&2", 0, nullptr, 1, 0, nullptr).m_ReturnCode)
        ok2 = false;
  });
  t1.join();
  t2.join();

  dup2(saved_in,  STDIN_FILENO);
  dup2(saved_out, STDOUT_FILENO);
  dup2(saved_err, STDERR_FILENO);
  close(saved_in);
  close(saved_out);
  close(saved_err);

  ASSERT_NE(-1, in_ok);
  ASSERT_NE(-1, out_ok);
  ASSERT_NE(-1, err_ok);
  ASSERT_TRUE(ok1);
  ASSERT_TRUE(ok2);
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
  int rc = ExecuteProcess("sleep 5 & echo $!", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr).m_ReturnCode;
  std::string out = ::testing::internal::GetCapturedStdout();

  long bg_pid = strtol(out.c_str(), nullptr, 10);
  if (bg_pid > 0)
    kill((pid_t) bg_pid, SIGKILL);

  ASSERT_EQ(0, rc);
  ASSERT_LT(time(nullptr) - start, 3);
  ASSERT_GT(bg_pid, 0);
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

  // Ensure SIGPIPE is not ignored by the test runner, so head actually dies
  // of SIGPIPE and exercises ExecuteProcess's closed_pipes SIGPIPE handling.
  struct sigaction dfl, old_pipe;
  memset(&dfl, 0, sizeof dfl);
  dfl.sa_handler = SIG_DFL;
  ASSERT_EQ(0, sigaction(SIGPIPE, &dfl, &old_pipe));

  ExecPollFunction saved = g_ExecPoll;
  g_ExecPoll = FailingPoll;

  ::testing::internal::CaptureStdout();
  ::testing::internal::CaptureStderr();
  // "exec", so that the shell doesn't stand between the command and tundra
  // and report its death by SIGPIPE as an exit code.
  ExecResult result = ExecuteProcess("exec head -c 1000000 /dev/zero", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  std::string out = ::testing::internal::GetCapturedStdout();
  ::testing::internal::GetCapturedStderr();

  g_ExecPoll = saved;
  sigaction(SIGPIPE, &old_pipe, nullptr);
  alarm(0);

  ASSERT_NE(0, result.m_ReturnCode);
  ASSERT_FALSE(result.m_WasSignalled);
  ASSERT_NE(std::string::npos, out.find("its output could not be read"));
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

// ============================================================================
// Direct and randomized differential tests for BuildChildEnvironment & ExecEnv
// ============================================================================

static std::string EntryNamePart(const char* entry)
{
  const char* eq = strchr(entry, '=');
  return eq ? std::string(entry, size_t(eq - entry)) : std::string(entry);
}

// Independent reference model using std::map (no hashing, no offset math).
static void VerifyAgainstReferenceModel(
    char* const*       base_env,
    int                env_count,
    const EnvVariable* env_vars,
    char* const*       actual)
{
  if (env_count <= 0)
  {
    ASSERT_EQ(nullptr, actual);
    return;
  }

  ASSERT_NE(nullptr, actual);

  // Deduplicate env_vars with last-value-wins and preserve first-seen key set.
  std::map<std::string, std::string> override_map;
  for (int i = 0; i < env_count; ++i)
    override_map[env_vars[i].m_Name] = env_vars[i].m_Value;

  // Expected kept inherited entries (in base_env order, exact pointer identity).
  std::vector<const char*> expected_inherited;
  for (char* const* e = base_env; e && *e; ++e)
  {
    std::string key = EntryNamePart(*e);
    if (override_map.find(key) == override_map.end())
      expected_inherited.push_back(*e);
  }

  // Verify actual output: first all kept inherited entries, then all unique overrides.
  size_t idx = 0;
  for (size_t i = 0; i < expected_inherited.size(); ++i, ++idx)
  {
    ASSERT_NE(nullptr, actual[idx]) << "truncated at inherited index " << i;
    EXPECT_EQ(expected_inherited[i], actual[idx]) << "inherited pointer mismatch at " << i;
  }

  std::map<std::string, std::string> actual_overrides;
  for (; actual[idx] != nullptr; ++idx)
  {
    const char* eq = strchr(actual[idx], '=');
    ASSERT_NE(nullptr, eq) << "override entry missing '=': " << actual[idx];
    std::string key(actual[idx], size_t(eq - actual[idx]));
    std::string val(eq + 1);
    EXPECT_EQ(0u, actual_overrides.count(key)) << "duplicate override key: " << key;
    actual_overrides[key] = val;
  }

  EXPECT_EQ(override_map, actual_overrides);
}

TEST_F(ExecTest, BuildChildEnvEdgeCases)
{
  // Zero / negative counts return nullptr (fast path passes environ directly).
  const EnvVariable dummy[] = { { "A", "1" } };
  EXPECT_EQ(nullptr, ExecBuildChildEnvironmentForTest(nullptr, 0, dummy));
  EXPECT_EQ(nullptr, ExecBuildChildEnvironmentForTest(nullptr, -5, dummy));

  // Verify our crafted DJB-2 collision and zero-hash test vectors.
  // Raw DJB-2 of "T2_KNCTLHQA" is 0 (which HashEnvName / Djb2Hash remap to 1),
  // colliding with "T2_KNCTLHQB" whose raw DJB-2 is 1.
  auto raw_djb2 = [](const char* s) -> uint32_t {
    uint32_t h = 5381;
    for (const uint8_t* p = (const uint8_t*) s; *p; ++p)
      h = (h * 33) + *p;
    return h;
  };
  ASSERT_EQ(0u, raw_djb2("T2_KNCTLHQA"));
  ASSERT_EQ(1u, raw_djb2("T2_KNCTLHQB"));
  ASSERT_EQ(Djb2Hash("T2_KNCTLHQA"), Djb2Hash("T2_KNCTLHQB"));
  ASSERT_EQ(Djb2Hash("T2_A"), Djb2Hash("T2_ACNGIRFDC"));
  ASSERT_EQ(0, memcmp("T2_A", "T2_ACNGIRFDC", 4));
  ASSERT_NE(strlen("T2_A"), strlen("T2_ACNGIRFDC"));
  ASSERT_EQ(Djb2Hash("T2_Ab"), Djb2Hash("T2_BA"));

  // Null base_env.
  {
    const EnvVariable vars[] = {
      { "K1", "v1" },
      { "K2", "a=b=c" },
      { "EMPTY_VAL", "" },
      { "", "empty_name" },
    };
    char** res = ExecBuildChildEnvironmentForTest(nullptr, 4, vars);
    VerifyAgainstReferenceModel(nullptr, 4, vars, res);
    free(res);
  }

  // Empty base_env, malformed entries without '=', empty name, zero-hash & diff-length collisions.
  {
    char e0[] = "MALFORMED_KEPT";
    char e1[] = "MALFORMED_REPLACED";
    char e2[] = "=empty_name_base";
    char e3[] = "EMPTY_VAL_BASE=";
    char e4[] = "T2_KNCTLHQA=zero_hash_base";
    char e5[] = "T2_KNCTLHQB=one_hash_base";
    char e6[] = "T2_A=short_coll_base";
    char e7[] = "T2_ACNGIRFDC=long_coll_base";
    char* base[] = { e0, e1, e2, e3, e4, e5, e6, e7, nullptr };

    // Replace only one from each collision pair and the malformed entry.
    const EnvVariable vars1[] = {
      { "MALFORMED_REPLACED", "fixed" },
      { "T2_KNCTLHQA", "zero_hash_new" },
      { "T2_A", "short_coll_new" },
    };
    char** res1 = ExecBuildChildEnvironmentForTest(base, 3, vars1);
    VerifyAgainstReferenceModel(base, 3, vars1, res1);
    free(res1);

    // Insert both sides of zero/one hash collision and different-length prefix collision together,
    // plus duplicates (last value wins).
    const EnvVariable vars2[] = {
      { "T2_KNCTLHQA",  "z1" },
      { "T2_KNCTLHQB",  "o1" },
      { "T2_A",         "s1" },
      { "T2_ACNGIRFDC", "l1" },
      { "T2_KNCTLHQA",  "z2" },
      { "T2_ACNGIRFDC", "l2" },
    };
    char** res2 = ExecBuildChildEnvironmentForTest(base, 6, vars2);
    VerifyAgainstReferenceModel(base, 6, vars2, res2);
    free(res2);
  }

  // Exact stack-to-heap boundary: 64 items (stack) vs 65 items (heap scratch).
  for (int count = 63; count <= 66; ++count)
  {
    std::vector<std::string> names, values;
    std::vector<EnvVariable> vars;
    names.reserve(size_t(count));
    values.reserve(size_t(count));
    vars.reserve(size_t(count));
    for (int i = 0; i < count; ++i)
    {
      names.push_back("BOUND_" + std::to_string(i));
      values.push_back("v=" + std::to_string(i));
      vars.push_back({ names.back().c_str(), values.back().c_str() });
    }
    char b0[] = "BOUND_0=old0";
    char b1[] = "BOUND_63=old63";
    char b2[] = "UNTOUCHED=keep";
    char* base[] = { b0, b1, b2, nullptr };

    char** res = ExecBuildChildEnvironmentForTest(base, count, vars.data());
    VerifyAgainstReferenceModel(base, count, vars.data(), res);
    free(res);
  }
}

static uint64_t NextRng(uint64_t* state)
{
  uint64_t x = *state;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  *state = x;
  return x;
}

TEST_F(ExecTest, BuildChildEnvRandomizedModel)
{
  // Fixed seed so any failure is 100% reproducible.
  uint64_t rng = 0x54756e647261456eULL;

  // Key pool includes short/prefix-overlapping names and deliberate DJB-2 collisions.
  std::vector<std::string> key_pool = {
    "", "A", "AB", "ABC", "T2_A", "T2_ACNGIRFDC", "T2_Ab", "T2_BA",
    "T2_KNCTLHQA", "T2_KNCTLHQB", "PATH", "HOME", "TMPDIR",
  };
  for (int i = 0; i < 160; ++i)
    key_pool.push_back("K_" + std::to_string(i));

  for (int trial = 0; trial < 200; ++trial)
  {
    const bool use_null_base = (trial % 25 == 0);
    const int base_count = use_null_base ? 0 : int(NextRng(&rng) % 90);
    const int override_count = 1 + int(NextRng(&rng) % 140); // spans both <=64 and >64

    std::vector<std::string> base_storage;
    std::vector<char*> base_ptrs;
    std::set<std::string> seen_base_keys;
    base_storage.reserve(size_t(base_count));
    base_ptrs.reserve(size_t(base_count) + 1);

    for (int i = 0; i < base_count; ++i)
    {
      const std::string& k = key_pool[size_t(NextRng(&rng) % key_pool.size())];
      if (!seen_base_keys.insert(k).second)
        continue;
      if ((NextRng(&rng) % 20) == 0 && !k.empty())
      {
        // Malformed base entry without '='.
        base_storage.push_back(k);
      }
      else
      {
        std::string v = (NextRng(&rng) % 7 == 0) ? "" : ("bv=" + std::to_string(NextRng(&rng) % 1000));
        base_storage.push_back(k + "=" + v);
      }
    }
    for (size_t i = 0; i < base_storage.size(); ++i)
      base_ptrs.push_back(&base_storage[i][0]);
    base_ptrs.push_back(nullptr);

    std::vector<std::string> val_storage;
    std::vector<EnvVariable> vars;
    val_storage.reserve(size_t(override_count));
    vars.reserve(size_t(override_count));
    for (int i = 0; i < override_count; ++i)
    {
      const std::string& k = key_pool[size_t(NextRng(&rng) % key_pool.size())];
      std::string v = (NextRng(&rng) % 6 == 0) ? "" : ("ov_" + std::to_string(i) + "=x");
      val_storage.push_back(v);
      vars.push_back({ k.c_str(), val_storage.back().c_str() });
    }

    char* const* base_arg = use_null_base ? nullptr : base_ptrs.data();
    char** res = ExecBuildChildEnvironmentForTest(base_arg, int(vars.size()), vars.data());
    VerifyAgainstReferenceModel(base_arg, int(vars.size()), vars.data(), res);
    free(res);
  }
}

TEST_F(ExecTest, ExecCreateEnvReusableAcrossThreads)
{
  EXPECT_EQ(nullptr, ExecCreateEnv(0, nullptr));
  ExecDestroyEnv(nullptr);

  setenv("T2_REUSE_BASE", "from_parent", 1);
  setenv("T2_REUSE_OVER", "old_val", 1);

  const EnvVariable vars[] = {
    { "T2_REUSE_OVER", "new_val" },
    { "T2_REUSE_ADD",  "added_val" },
    { "T2_REUSE_OVER", "final_val" },
  };
  ExecEnv* env = ExecCreateEnv(3, vars);
  ASSERT_NE(nullptr, env);

  std::atomic<int> failures(0);
  std::vector<std::thread> threads;
  for (int t = 0; t < 4; ++t)
  {
    threads.emplace_back([&, t] {
      for (int i = 0; i < 6; ++i)
      {
        ExecResult r = ExecuteProcess(
            "test \"$T2_REUSE_BASE\" = from_parent && "
            "test \"$T2_REUSE_OVER\" = final_val && "
            "test \"$T2_REUSE_ADD\" = added_val",
            env, t, /*echo_cmdline:*/ 0, nullptr);
        if (0 != r.m_ReturnCode || r.m_WasSignalled)
          ++failures;
      }
    });
  }
  for (auto& th : threads)
    th.join();

  ExecDestroyEnv(env);
  unsetenv("T2_REUSE_BASE");
  unsetenv("T2_REUSE_OVER");

  ASSERT_EQ(0, failures.load());
}

// ============================================================================
// Annotation, echo_cmdline, signals, and output boundaries
// ============================================================================

TEST_F(ExecTest, AnnotationAndEchoCmdlineMessages)
{
  // Non-null annotation + echo_cmdline=1: annotation appears before cmdline and output.
  {
    ::testing::internal::CaptureStdout();
    ExecResult r = ExecuteProcess("echo body_line", 0, nullptr, 0, /*echo_cmdline:*/ 1, "MyAnnotation");
    std::string out = ::testing::internal::GetCapturedStdout();

    ASSERT_EQ(0, r.m_ReturnCode);
    ASSERT_FALSE(r.m_WasSignalled);
    size_t p_ann  = out.find("MyAnnotation\n");
    size_t p_cmd  = out.find("echo body_line\n");
    size_t p_body = out.find("body_line\n");
    ASSERT_NE(std::string::npos, p_ann);
    ASSERT_NE(std::string::npos, p_cmd);
    ASSERT_NE(std::string::npos, p_body);
    EXPECT_LT(p_ann, p_cmd);
    EXPECT_LT(p_cmd, p_body);
  }

  // echo_cmdline=0 on failure prints the exit-code diagnostic with the command line.
  {
    ::testing::internal::CaptureStdout();
    ExecResult r = ExecuteProcess("exit 7", 0, nullptr, 0, /*echo_cmdline:*/ 0, "FailAnnot");
    std::string out = ::testing::internal::GetCapturedStdout();

    ASSERT_EQ(7, r.m_ReturnCode);
    ASSERT_FALSE(r.m_WasSignalled);
    EXPECT_NE(std::string::npos, out.find("FailAnnot\n"));
    EXPECT_NE(std::string::npos, out.find("child process failed with exit code 7: exit 7"));
  }
}

TEST_F(ExecTest, ChildKilledBySignalSetsWasSignalled)
{
  // Case 1: killed by SIGKILL.
  {
    ::testing::internal::CaptureStdout();
    ExecResult r = ExecuteProcess("kill -KILL $$", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();

    ASSERT_EQ(1, r.m_ReturnCode);
    ASSERT_TRUE(r.m_WasSignalled);
    EXPECT_NE(std::string::npos, out.find("exited on signal 9"));
  }

  // Case 2: killed by SIGPIPE when tundra did NOT close the pipes -> must report signalled.
  {
    struct sigaction dfl, old_pipe;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    ASSERT_EQ(0, sigaction(SIGPIPE, &dfl, &old_pipe));

    ::testing::internal::CaptureStdout();
    ExecResult r = ExecuteProcess("kill -PIPE $$", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();

    sigaction(SIGPIPE, &old_pipe, nullptr);

    ASSERT_EQ(1, r.m_ReturnCode);
    ASSERT_TRUE(r.m_WasSignalled);
    EXPECT_NE(std::string::npos, out.find("exited on signal"));
    EXPECT_EQ(std::string::npos, out.find("its output could not be read"));
  }

  // Case 3: poll() fails (closed_pipes=true), but child dies by SIGKILL, not SIGPIPE -> signalled.
  {
    ExecPollFunction saved = g_ExecPoll;
    g_ExecPoll = FailingPoll;

    ::testing::internal::CaptureStdout();
    ::testing::internal::CaptureStderr();
    ExecResult r = ExecuteProcess("kill -KILL $$", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();
    ::testing::internal::GetCapturedStderr();

    g_ExecPoll = saved;

    ASSERT_EQ(1, r.m_ReturnCode);
    ASSERT_TRUE(r.m_WasSignalled);
    EXPECT_NE(std::string::npos, out.find("exited on signal 9"));
  }
}

// Tundra blocks signals in its build threads; children must start with an empty
// signal mask so SIGTERM / SIGINT reach them normally.
TEST_F(ExecTest, ChildStartsWithSignalsUnblocked)
{
  sigset_t block, old_mask;
  sigemptyset(&block);
  sigaddset(&block, SIGTERM);
  ASSERT_EQ(0, pthread_sigmask(SIG_BLOCK, &block, &old_mask));

  ::testing::internal::CaptureStdout();
  ExecResult r = ExecuteProcess("kill -TERM $$", 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
  std::string out = ::testing::internal::GetCapturedStdout();

  pthread_sigmask(SIG_SETMASK, &old_mask, nullptr);

  ASSERT_EQ(1, r.m_ReturnCode);
  ASSERT_TRUE(r.m_WasSignalled);
  EXPECT_NE(std::string::npos, out.find("exited on signal"));
}

// Exercises EmitData() 8191-byte read chunk boundaries and asymmetric pipe close
// (stdout closing before stderr and stderr closing before stdout).
TEST_F(ExecTest, OutputChunkBoundariesAndAsymmetricPipeClose)
{
  const size_t sizes[] = { 8191, 8192, 8193 };
  for (size_t sz : sizes)
  {
    std::string cmd = "printf '%0" + std::to_string(sz) + "d' 0";
    ::testing::internal::CaptureStdout();
    ExecResult r = ExecuteProcess(cmd.c_str(), 0, nullptr, 0, /*echo_cmdline:*/ 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();
    ASSERT_EQ(0, r.m_ReturnCode);
    ASSERT_EQ(sz, out.size()) << "size=" << sz;
  }

  // Stdout closes first while stderr keeps writing.
  {
    ::testing::internal::CaptureStdout();
    ::testing::internal::CaptureStderr();
    ExecResult r = ExecuteProcess("echo out1; exec 1>&-; sleep 0.05; echo err1 >&2", 0, nullptr, 0, 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();
    std::string err = ::testing::internal::GetCapturedStderr();
    ASSERT_EQ(0, r.m_ReturnCode);
    EXPECT_EQ("out1\n", out);
    EXPECT_EQ("err1\n", err);
  }

  // Stderr closes first while stdout keeps writing.
  {
    ::testing::internal::CaptureStdout();
    ::testing::internal::CaptureStderr();
    ExecResult r = ExecuteProcess("echo err2 >&2; exec 2>&-; sleep 0.05; echo out2", 0, nullptr, 0, 0, nullptr);
    std::string out = ::testing::internal::GetCapturedStdout();
    std::string err = ::testing::internal::GetCapturedStderr();
    ASSERT_EQ(0, r.m_ReturnCode);
    EXPECT_EQ("out2\n", out);
    EXPECT_EQ("err2\n", err);
  }
}

// ============================================================================
// Poll/waitpid EINTR retries, post-exit drain loop, and error paths
// ============================================================================

static std::atomic<int> s_EintrCountdown(0);

static int EintrThenRealPoll(struct pollfd* fds, int count, int timeout_ms)
{
  if (s_EintrCountdown.fetch_sub(1) > 0)
  {
    errno = EINTR;
    return -1;
  }
  return poll(fds, count, timeout_ms);
}

TEST_F(ExecTest, PollEintrRetriesWithoutDroppingOutput)
{
  s_EintrCountdown.store(3);
  ExecPollFunction saved = g_ExecPoll;
  g_ExecPoll = EintrThenRealPoll;

  ::testing::internal::CaptureStdout();
  ::testing::internal::CaptureStderr();
  ExecResult r = ExecuteProcess("echo hello_out; echo hello_err >&2", 0, nullptr, 0, 0, nullptr);
  std::string out = ::testing::internal::GetCapturedStdout();
  std::string err = ::testing::internal::GetCapturedStderr();

  g_ExecPoll = saved;

  ASSERT_EQ(0, r.m_ReturnCode);
  ASSERT_FALSE(r.m_WasSignalled);
  EXPECT_EQ("hello_out\n", out);
  EXPECT_EQ("hello_err\n", err);
  EXPECT_LT(s_EintrCountdown.load(), 3);
}

static int SilentTimeoutPoll(struct pollfd*, int, int)
{
  // Yield briefly so the child can finish writing and exit without poll()
  // ever reporting POLLIN, forcing the post-exit drain loop to read everything.
  usleep(20 * 1000);
  return 0;
}

TEST_F(ExecTest, PostExitDrainReadsAllBufferedOutput)
{
  alarm(30);
  ExecPollFunction saved = g_ExecPoll;
  g_ExecPoll = SilentTimeoutPoll;

  // 12000 / 10000 bytes exceed EmitData()'s 8191-byte read buffer (forcing
  // multiple post-exit drain reads) while staying under 16 KB pipe capacities.
  ::testing::internal::CaptureStdout();
  ::testing::internal::CaptureStderr();
  ExecResult r = ExecuteProcess("printf '%012000d' 0; printf '%010000d' 0 >&2", 0, nullptr, 0, 0, nullptr);
  std::string out = ::testing::internal::GetCapturedStdout();
  std::string err = ::testing::internal::GetCapturedStderr();

  g_ExecPoll = saved;
  alarm(0);

  ASSERT_EQ(0, r.m_ReturnCode);
  ASSERT_FALSE(r.m_WasSignalled);
  EXPECT_EQ(12000u, out.size());
  EXPECT_EQ(10000u, err.size());
}

// A background process that writes endlessly to stdout after the main command
// exits must hit the post-exit 64-read cap and return promptly without hanging.
TEST_F(ExecTest, PostExitDrainCapPreventsHangOnEndlessBackgroundWriter)
{
  alarm(30);
  std::string pid_file   = std::string(::testing::TempDir()) + "t2-exec-bg-writer.pid";
  std::string ready_file = std::string(::testing::TempDir()) + "t2-exec-bg-writer.ready";
  remove(pid_file.c_str());
  remove(ready_file.c_str());

  // Use SilentTimeoutPoll so the main poll loop doesn't drain the endless writer
  // before waitpid() reaps the shell; wait until the background writer has
  // buffered its first burst before the shell exits so the drain loop always
  // sees live output and hits the 64-read cap.
  ExecPollFunction saved = g_ExecPoll;
  g_ExecPoll = SilentTimeoutPoll;

  time_t start = time(nullptr);
  std::string cmd =
      "(printf '%08192d' 0; : > '" + ready_file + "'; "
      "while true; do printf '%04096d' 0; done) & "
      "echo $! > '" + pid_file + "'; "
      "while [ ! -f '" + ready_file + "' ]; do :; done";
  ::testing::internal::CaptureStdout();
  ExecResult r = ExecuteProcess(cmd.c_str(), 0, nullptr, 0, 0, nullptr);
  std::string out = ::testing::internal::GetCapturedStdout();

  g_ExecPoll = saved;
  alarm(0);

  // Clean up background writer if still alive.
  if (FILE* f = fopen(pid_file.c_str(), "rb"))
  {
    long bg_pid = 0;
    if (1 == fscanf(f, "%ld", &bg_pid) && bg_pid > 0)
      kill((pid_t) bg_pid, SIGKILL);
    fclose(f);
  }
  remove(pid_file.c_str());
  remove(ready_file.c_str());

  ASSERT_EQ(0, r.m_ReturnCode);
  ASSERT_LT(time(nullptr) - start, 15);
  EXPECT_GE(out.size(), 8192u);
}

static volatile sig_atomic_t s_SigUsr1Count = 0;
static void HandleSigUsr1(int)
{
  ++s_SigUsr1Count;
}

// Interrupt blocking waitpid() with SIGUSR1 (SA_RESTART disabled) after both
// pipes close, exercising waitpid() EINTR retry and the rfd_count==0 branch.
TEST_F(ExecTest, WaitpidEintrRetriesAfterPipesClose)
{
  struct sigaction sa, old_sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = HandleSigUsr1;
  sa.sa_flags = 0; // No SA_RESTART so waitpid() returns EINTR.
  ASSERT_EQ(0, sigaction(SIGUSR1, &sa, &old_sa));

  s_SigUsr1Count = 0;
  std::atomic<bool> started(false);
  std::atomic<bool> done(false);
  pthread_t main_tid = pthread_self();

  std::thread pinger([&] {
    started.store(true);
    while (!done.load())
    {
      usleep(15 * 1000);
      pthread_kill(main_tid, SIGUSR1);
    }
  });
  while (!started.load())
    usleep(1000);

  ExecResult r = ExecuteProcess("exec 1>&- 2>&-; sleep 1", 0, nullptr, 0, 0, nullptr);
  done.store(true);
  pinger.join();

  sigaction(SIGUSR1, &old_sa, nullptr);

  ASSERT_EQ(0, r.m_ReturnCode);
  ASSERT_FALSE(r.m_WasSignalled);
  EXPECT_GT(int(s_SigUsr1Count), 0);
}

// Count open descriptors via /proc/self/fd on Linux (catches leaks at any fd
// number, even >= 1024) or a bounded fcntl scan elsewhere.
static int CountOpenDescriptors()
{
#if defined(TUNDRA_LINUX)
  if (DIR* d = opendir("/proc/self/fd"))
  {
    int dir_fd = dirfd(d);
    int count = 0;
    while (struct dirent* ent = readdir(d))
    {
      if (ent->d_name[0] >= '0' && ent->d_name[0] <= '9')
      {
        int fd = atoi(ent->d_name);
        if (fd != dir_fd)
          ++count;
      }
    }
    closedir(d);
    return count;
  }
#endif
  struct rlimit lim;
  int max_fd = 4096;
  if (0 == getrlimit(RLIMIT_NOFILE, &lim) && lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < 65536)
    max_fd = int(lim.rlim_cur);
  int count = 0;
  for (int fd = 0; fd < max_fd; ++fd)
  {
    if (-1 != fcntl(fd, F_GETFD))
      ++count;
  }
  return count;
}

struct RestoredStdioFd
{
  int m_Target;
  int m_Saved;
  RestoredStdioFd(int target, int saved) : m_Target(target), m_Saved(saved) {}
  ~RestoredStdioFd()
  {
    if (-1 != m_Saved)
    {
      dup2(m_Saved, m_Target);
      close(m_Saved);
    }
  }
};

// Exhaust RLIMIT_NOFILE to hit every pipe() and MoveAboveStdio() failure path
// in ExecuteProcess() and verify no file descriptors are leaked.
TEST_F(ExecTest, PipeAndMoveAboveStdioFailuresDoNotLeakDescriptors)
{
  fflush(stdout);
  fflush(stderr);

  const int initial_fds = CountOpenDescriptors();

  struct rlimit orig_lim;
  ASSERT_EQ(0, getrlimit(RLIMIT_NOFILE, &orig_lim));

  // Find a free descriptor number above stdio to pick a tight soft limit above it.
  int probe = open("/dev/null", O_RDONLY | O_CLOEXEC);
  ASSERT_NE(-1, probe);
  close(probe);

  // Use a soft limit with room for stdio + existing fds + small slack.
  const int kTightLimit = probe + 16;
  if (orig_lim.rlim_max != RLIM_INFINITY && orig_lim.rlim_max < rlim_t(kTightLimit))
  {
    printf("skipped: RLIMIT_NOFILE hard limit too low\n");
    return;
  }

  auto run_with_free_slots = [&](int free_above_stdio, bool close_in, bool close_out) {
    DescriptorHog hog;
    hog.m_OldLimit = orig_lim;

    struct rlimit tight = orig_lim;
    tight.rlim_cur = rlim_t(kTightLimit);
    ASSERT_EQ(0, setrlimit(RLIMIT_NOFILE, &tight));
    hog.m_RestoreLimit = true;

    // Fill descriptors up to kTightLimit, then release free_above_stdio of them.
    for (;;)
    {
      int fd = open("/dev/null", O_RDONLY | O_CLOEXEC);
      if (-1 == fd)
        break;
      hog.m_Fds.push_back(fd);
    }
    ASSERT_GE(int(hog.m_Fds.size()), free_above_stdio + 2);

    // Reserve slots for saving stdin/stdout via RAII before freeing test slots.
    int raw_in = -1, raw_out = -1;
    if (close_in)
    {
      close(hog.m_Fds.back());
      hog.m_Fds.pop_back();
      raw_in = dup(STDIN_FILENO);
    }
    RestoredStdioFd guard_in(STDIN_FILENO, raw_in);
    if (close_in)
      ASSERT_NE(-1, raw_in);

    if (close_out)
    {
      close(hog.m_Fds.back());
      hog.m_Fds.pop_back();
      raw_out = dup(STDOUT_FILENO);
    }
    RestoredStdioFd guard_out(STDOUT_FILENO, raw_out);
    if (close_out)
      ASSERT_NE(-1, raw_out);

    for (int i = 0; i < free_above_stdio; ++i)
    {
      close(hog.m_Fds.back());
      hog.m_Fds.pop_back();
    }

    if (close_in)
      close(STDIN_FILENO);
    if (close_out)
      close(STDOUT_FILENO);

    ExecResult r = ExecuteProcess("true", 0, nullptr, 0, 0, nullptr);

    EXPECT_EQ(1, r.m_ReturnCode);
    EXPECT_FALSE(r.m_WasSignalled);
  };

  // Silence expected "pipe failed: Too many open files" stderr output.
  ::testing::internal::CaptureStderr();
  // Case A: 0 free fds -> stdout pipe() fails.
  run_with_free_slots(0, false, false);
  // Case B: 2 free fds -> stdout pipe succeeds, stderr pipe() fails & cleans up stdout pipe.
  run_with_free_slots(2, false, false);
  // Case C: stdin closed + 1 free fd >= 3 -> pipe() returns (0, fd>=3), MoveAboveStdio(0) fails with EMFILE.
  run_with_free_slots(1, true, false);
  // Case D: stdin & stdout closed + 1 free fd >= 3 -> pipe() returns (0, 1),
  // MoveAboveStdio(0) succeeds, MoveAboveStdio(1) fails with EMFILE & cleans up r.
  run_with_free_slots(1, true, true);
  ::testing::internal::GetCapturedStderr();

  ASSERT_EQ(initial_fds, CountOpenDescriptors());
}

// A single argv string exceeding OS limits forces execve()/posix_spawn() to fail
// with E2BIG, exercising SpawnChild() error return + ExecuteProcess child==-1
// cleanup on posix_spawn builds and _exit(127) on fork builds.
TEST_F(ExecTest, HugeCommandLineFailsCleanlyWithoutLeakingDescriptors)
{
  const int initial_fds = CountOpenDescriptors();

  size_t oversized = 2 * 1024 * 1024;
  long arg_max = sysconf(_SC_ARG_MAX);
  if (arg_max > 0 && size_t(arg_max) <= 16 * 1024 * 1024)
    oversized = size_t(arg_max) + 4096;
#if defined(TUNDRA_LINUX)
  // Linux also enforces MAX_ARG_STRLEN = PAGE_SIZE * 32 per individual argv element.
  long page_sz = sysconf(_SC_PAGESIZE);
  if (page_sz > 0)
  {
    size_t max_arg_strlen = size_t(page_sz) * 32 + 4096;
    if (max_arg_strlen < oversized)
      oversized = max_arg_strlen;
  }
#endif

  std::string huge_cmd(oversized, ' ');

  ::testing::internal::CaptureStdout();
  ::testing::internal::CaptureStderr();
  ExecResult r = ExecuteProcess(huge_cmd.c_str(), 0, nullptr, 0, 0, nullptr);
  ::testing::internal::GetCapturedStdout();
  ::testing::internal::GetCapturedStderr();

  EXPECT_NE(0, r.m_ReturnCode);
  EXPECT_FALSE(r.m_WasSignalled);
  EXPECT_EQ(initial_fds, CountOpenDescriptors());
}

// ============================================================================
// Descriptor-closing fallback strategies (fork() path on Linux)
// ============================================================================

#if defined(TUNDRA_LINUX)
struct RestoreCloseMode
{
  ExecCloseMode m_Saved;
  RestoreCloseMode() : m_Saved(g_ExecCloseMode) {}
  ~RestoreCloseMode() { g_ExecCloseMode = m_Saved; }
};

TEST_F(ExecTest, DescriptorClosingFallbackStrategies)
{
  if (ExecInheritedDescriptorLimitForTest() < 0)
  {
    printf("skipped: posix_spawn build does not use fork() descriptor-closing fallbacks\n");
    return;
  }

  RestoreCloseMode restore_mode;

  // Test InheritedDescriptorLimit() both uncapped (<65536) and capped (>=65536).
  {
    DescriptorHog hog;
    ASSERT_EQ(0, getrlimit(RLIMIT_NOFILE, &hog.m_OldLimit));

    g_ExecCloseMode = kExecCloseProcFd;
    struct rlimit lim = hog.m_OldLimit;
    if (lim.rlim_max == RLIM_INFINITY || lim.rlim_max >= 1024)
    {
      lim.rlim_cur = 1024;
      ASSERT_EQ(0, setrlimit(RLIMIT_NOFILE, &lim));
      hog.m_RestoreLimit = true;
      EXPECT_EQ(1024, ExecInheritedDescriptorLimitForTest());
    }
    if (lim.rlim_max == RLIM_INFINITY || lim.rlim_max >= 70000)
    {
      lim.rlim_cur = 70000;
      ASSERT_EQ(0, setrlimit(RLIMIT_NOFILE, &lim));
      hog.m_RestoreLimit = true;
      EXPECT_EQ(65536, ExecInheritedDescriptorLimitForTest());
    }
  }

  std::set<int> baseline = CommandDescriptors(0);
  ASSERT_FALSE(baseline.empty());
  if (!CanDetectInheritedDescriptors(baseline))
  {
    printf("skipped: /dev/fd doesn't list inherited descriptors here\n");
    return;
  }

  // Open several non-CLOEXEC descriptors, including a high descriptor when RLIMIT_NOFILE allows.
  DescriptorHog opened;
  int f1 = open("/dev/null", O_RDONLY);
  ASSERT_NE(-1, f1);
  opened.m_Fds.push_back(f1);

  int f2 = open("/dev/null", O_RDONLY);
  ASSERT_NE(-1, f2);
  opened.m_Fds.push_back(f2);

  struct rlimit lim;
  if (0 == getrlimit(RLIMIT_NOFILE, &lim) && (lim.rlim_cur == RLIM_INFINITY || lim.rlim_cur > 305))
  {
    int f_high = fcntl(f2, F_DUPFD, 300);
    ASSERT_NE(-1, f_high);
    opened.m_Fds.push_back(f_high);
  }

  g_ExecCloseMode = kExecCloseProcFd;
  std::set<int> proc_fds = CommandDescriptors(0);

  g_ExecCloseMode = kExecCloseLoop;
  std::set<int> loop_fds = CommandDescriptors(0);

  EXPECT_EQ(baseline.size(), proc_fds.size());
  EXPECT_EQ(baseline.size(), loop_fds.size());
}

// Directly exercises CloseDescriptorsListedInProc() in a forked child with >200
// open descriptors (forcing multiple 4096-byte SYS_getdents64 buffer reads),
// verifying every opened descriptor >= 3 is closed while 0..2 remain open.
TEST_F(ExecTest, CloseDescriptorsListedInProcMultiBuffer)
{
  if (ExecInheritedDescriptorLimitForTest() < 0)
  {
    printf("skipped: posix_spawn build does not compile CloseDescriptorsListedInProc\n");
    return;
  }

  struct rlimit lim;
  ASSERT_EQ(0, getrlimit(RLIMIT_NOFILE, &lim));
  if (lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < 260)
  {
    printf("skipped: RLIMIT_NOFILE too low for multi-buffer /proc/self/fd test\n");
    return;
  }
  const bool can_dup_500 = (lim.rlim_cur == RLIM_INFINITY || lim.rlim_cur > 510);

  fflush(stdout);
  fflush(stderr);

  pid_t pid = fork();
  ASSERT_NE(-1, pid);

  if (0 == pid)
  {
    // Avoid heap allocation after fork().
    int opened[221];
    int opened_count = 0;
    for (int i = 0; i < 220; ++i)
    {
      int fd = open("/dev/null", O_RDONLY);
      if (-1 == fd)
        _exit(10);
      opened[opened_count++] = fd;
    }
    if (can_dup_500)
    {
      int high = fcntl(opened[0], F_DUPFD, 500);
      if (-1 != high)
        opened[opened_count++] = high;
    }

    bool ok = ExecCloseDescriptorsListedInProcForTest();
    if (!ok)
      _exit(20);

    // 0..2 must remain open.
    for (int fd = 0; fd <= 2; ++fd)
    {
      if (-1 == fcntl(fd, F_GETFD))
        _exit(30 + fd);
    }

    // Every opened fd >= 3 must now be closed.
    for (int i = 0; i < opened_count; ++i)
    {
      if (-1 != fcntl(opened[i], F_GETFD) || EBADF != errno)
        _exit(40);
    }

    _exit(0);
  }

  int status = 0;
  pid_t wp;
  do
  {
    wp = waitpid(pid, &status, 0);
  } while (-1 == wp && EINTR == errno);

  ASSERT_EQ(pid, wp);
  ASSERT_TRUE(WIFEXITED(status));
  ASSERT_EQ(0, WEXITSTATUS(status));
}
#endif

#endif
