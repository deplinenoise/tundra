#include "Config.hpp"

#if defined(TUNDRA_UNIX)

#include "Exec.hpp"
#include "MemoryMappedFile.hpp"
#include "TestHarness.hpp"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <set>
#include <string>
#include <thread>
#include <unistd.h>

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

#endif
