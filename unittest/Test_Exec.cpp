#include "Config.hpp"

#if defined(TUNDRA_UNIX)

#include "Exec.hpp"
#include "TestHarness.hpp"

#include <stdlib.h>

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

#endif
