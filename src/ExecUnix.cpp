// ExecUnix.c -- subprocess spawning and output handling for unix-like systems

#include "Exec.hpp"
#include "Common.hpp"
#include "TerminalIo.hpp"

#if defined(TUNDRA_UNIX)

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <limits.h>

#include <unistd.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <sys/resource.h>
#include <poll.h>
#include <stdio.h>
#include <signal.h>
#include <unistd.h>
#include <stdlib.h>
#include <libgen.h>
#include <errno.h>

// On macOS commands are started with posix_spawn() rather than fork() and
// exec, because macOS has no call that closes every descriptor from 3 up
// (see CloseInheritedDescriptors()), but posix_spawn() can do it with
// POSIX_SPAWN_CLOEXEC_DEFAULT. Define T2_USE_POSIX_SPAWN to use this path
// elsewhere; there it needs posix_spawn_file_actions_addclosefrom_np()
// (glibc 2.34, FreeBSD 13.1).
#if defined(TUNDRA_APPLE) && !defined(T2_USE_POSIX_SPAWN)
#define T2_USE_POSIX_SPAWN 1
#endif

#if defined(T2_USE_POSIX_SPAWN)
#include <spawn.h>
#endif
#if defined(TUNDRA_LINUX)
#include <sys/syscall.h>
#endif

extern char** environ;

namespace t2
{

struct EnvHashSlot
{
	uint32_t m_Hash;  // 0 = empty; non-zero 32-bit DJB-2 hash of variable name
	int      m_Index; // index into ChildEnvItem[]
};

struct ChildEnvItem
{
	const char* m_Name;
	const char* m_Value;
	size_t      m_NameLen;
	size_t      m_ValueLen;
	size_t      m_StringOffset;
};

// Compute non-zero 32-bit DJB-2 hash and length of a NUL-terminated variable name.
static uint32_t HashEnvName(const char* name, size_t* out_len)
{
	const uint8_t* p = (const uint8_t*) name;
	uint32_t hash = 5381;
	while (uint8_t c = *p)
	{
		hash = (hash * 33) + c;
		++p;
	}
	*out_len = (size_t) (p - (const uint8_t*) name);
	return hash ? hash : 1;
}

// Compute non-zero 32-bit DJB-2 hash and name length of an environ entry ("NAME=value").
static uint32_t HashEnvironEntryName(const char* entry, size_t* out_len)
{
	const uint8_t* p = (const uint8_t*) entry;
	uint32_t hash = 5381;
	for (;;)
	{
		uint8_t c = *p;
		if ('\0' == c || '=' == c)
			break;
		hash = (hash * 33) + c;
		++p;
	}
	*out_len = (size_t) (p - (const uint8_t*) entry);
	return hash ? hash : 1;
}

// True if environment entry "NAME=value" sets one of the variables in the hash table.
static bool IsReplacedVariable(
		const char*         entry,
		const EnvHashSlot*  slots,
		uint32_t            mask,
		const ChildEnvItem* items)
{
	size_t name_len = 0;
	const uint32_t hash = HashEnvironEntryName(entry, &name_len);

	for (uint32_t pos = hash & mask; ; pos = (pos + 1) & mask)
	{
		const uint32_t slot_hash = slots[pos].m_Hash;
		if (0 == slot_hash)
			return false;
		if (slot_hash == hash)
		{
			const ChildEnvItem& item = items[slots[pos].m_Index];
			if (item.m_NameLen == name_len && 0 == memcmp(item.m_Name, entry, name_len))
				return true;
		}
	}
}

struct ExecEnv
{
	char** m_Entries;
};
static_assert(sizeof(ExecEnv) % alignof(char*) == 0, "ExecEnv alignment");

// Builds the environment for a child process: base_env with env_vars added or
// replaced. Built before fork(), because the child of a multithreaded process
// may only call async-signal-safe functions until it execs - setenv()
// allocates, and would deadlock if another thread held the allocator's lock
// when fork() was called.
//
// Returns a single malloc()ed block, for the caller to free(): header_bytes of
// leading space, followed by the NULL-terminated char* array, followed by the
// "NAME=value" strings for env_vars. Inherited entries point into base_env.
// Returns nullptr when env_count <= 0, so the caller can pass environ directly.
static void* BuildChildEnvironmentBlock(
		char* const*       base_env,
		int                env_count,
		const EnvVariable* env_vars,
		size_t             header_bytes)
{
	if (env_count <= 0)
		return nullptr;

	if (env_count > (1 << 20))
		Croak("too many environment variables for child process");

	// Index env_vars into a <= 50%-load open-addressed hash table so filtering
	// base_env is O(1) per entry without sorting or binary-searching strings,
	// and store name/value lengths + output offsets to copy with memcpy().
	static const int      kStackItems = 64;
	static const uint32_t kStackSlots = 128;
	static_assert(kStackSlots == kStackItems * 2 && (kStackSlots & (kStackSlots - 1)) == 0,
	              "kStackSlots must hold a <=50% load power-of-two table for kStackItems");

	ChildEnvItem stack_items[kStackItems];
	EnvHashSlot  stack_slots[kStackSlots];

	const uint32_t table_size = NextPowerOfTwo(uint32_t(env_count) * 2);
	const uint32_t mask       = table_size - 1;

	ChildEnvItem* items        = stack_items;
	EnvHashSlot*  slots        = stack_slots;
	void*         heap_scratch = nullptr;

	if (env_count > kStackItems)
	{
		const size_t items_bytes = size_t(env_count) * sizeof(ChildEnvItem);
		const size_t slots_bytes = size_t(table_size) * sizeof(EnvHashSlot);
		heap_scratch = malloc(items_bytes + slots_bytes);
		if (!heap_scratch)
			Croak("couldn't allocate scratch table for child environment");
		items = (ChildEnvItem*) heap_scratch;
		slots = (EnvHashSlot*) ((char*) heap_scratch + items_bytes);
	}

	memset(slots, 0, size_t(table_size) * sizeof(EnvHashSlot));

	int unique_count = 0;
	for (int i = 0; i < env_count; ++i)
	{
		const char* name  = env_vars[i].m_Name;
		const char* value = env_vars[i].m_Value;
		size_t name_len = 0;
		const uint32_t hash      = HashEnvName(name, &name_len);
		const size_t   value_len = strlen(value);

		for (uint32_t pos = hash & mask; ; pos = (pos + 1) & mask)
		{
			if (0 == slots[pos].m_Hash)
			{
				const int idx = unique_count++;
				slots[pos].m_Hash         = hash;
				slots[pos].m_Index        = idx;
				items[idx].m_Name         = name;
				items[idx].m_Value        = value;
				items[idx].m_NameLen      = name_len;
				items[idx].m_ValueLen     = value_len;
				items[idx].m_StringOffset = 0;
				break;
			}
			if (slots[pos].m_Hash == hash)
			{
				ChildEnvItem& existing = items[slots[pos].m_Index];
				if (existing.m_NameLen == name_len && 0 == memcmp(existing.m_Name, name, name_len))
				{
					// Duplicate name: last value wins, matching setenv(..., overwrite=1).
					existing.m_Value    = value;
					existing.m_ValueLen = value_len;
					break;
				}
			}
		}
	}

	size_t string_bytes = 0;
	for (int i = 0; i < unique_count; ++i)
	{
		items[i].m_StringOffset = string_bytes;
		const size_t entry_bytes = items[i].m_NameLen + 1 + items[i].m_ValueLen + 1;
		if (entry_bytes > SIZE_MAX - string_bytes)
		{
			free(heap_scratch);
			Croak("environment strings too large for child process");
		}
		string_bytes += entry_bytes;
	}

	// Count inherited entries with a pointer-only scan, then filter in one pass.
	size_t parent_count = 0;
	for (char* const* e = base_env; e && *e; ++e)
		++parent_count;

	const size_t ptr_slots = parent_count + size_t(unique_count) + 1;
	if (ptr_slots > (SIZE_MAX - header_bytes - string_bytes) / sizeof(char*))
	{
		free(heap_scratch);
		Croak("environment block too large for child process");
	}
	void* block = malloc(header_bytes + ptr_slots * sizeof(char*) + string_bytes);
	if (!block)
	{
		free(heap_scratch);
		Croak("couldn't allocate environment for child process");
	}

	char** entries = (char**) ((char*) block + header_bytes);
	char** out     = entries;
	char*  strings = (char*) (entries + ptr_slots);

	for (char* const* e = base_env; e && *e; ++e)
	{
		if (!IsReplacedVariable(*e, slots, mask, items))
			*out++ = *e;
	}

	for (int i = 0; i < unique_count; ++i)
	{
		const ChildEnvItem& item = items[i];
		char* dst = strings + item.m_StringOffset;
		*out++ = dst;
		memcpy(dst, item.m_Name, item.m_NameLen);
		dst[item.m_NameLen] = '=';
		memcpy(dst + item.m_NameLen + 1, item.m_Value, item.m_ValueLen + 1);
	}

	*out = nullptr;
	free(heap_scratch);
	return block;
}

ExecEnv* ExecCreateEnv(int env_count, const EnvVariable* env_vars)
{
	ExecEnv* env = (ExecEnv*) BuildChildEnvironmentBlock(environ, env_count, env_vars, sizeof(ExecEnv));
	if (env)
		env->m_Entries = (char**) (env + 1);
	return env;
}

void ExecDestroyEnv(ExecEnv* env)
{
	free(env);
}

char** ExecBuildChildEnvironmentForTest(char* const* base_env, int env_count, const EnvVariable* env_vars)
{
	return (char**) BuildChildEnvironmentBlock(base_env, env_count, env_vars, 0);
}

// Moves a descriptor out of 0..2 so pipe ends never collide with
// STDIN_FILENO / STDOUT_FILENO / STDERR_FILENO when tundra is started with
// any standard descriptor closed. Zero syscalls in the common case (fd >= 3).
static int MoveAboveStdio(int fd)
{
	if (fd >= 3)
		return fd;
	int moved = fcntl(fd, F_DUPFD, 3);
	int saved = errno;
	close(fd);
	errno = saved;
	return moved;
}

static bool CreatePipeAboveStdio(int fds[2])
{
	if (-1 == pipe(fds))
		return false;

	int r = MoveAboveStdio(fds[0]);
	if (-1 == r)
	{
		int saved = errno;
		close(fds[1]);
		errno = saved;
		return false;
	}

	int w = MoveAboveStdio(fds[1]);
	if (-1 == w)
	{
		int saved = errno;
		close(r);
		errno = saved;
		return false;
	}

	fds[0] = r;
	fds[1] = w;
	return true;
}

static void SetFdNonBlocking(int fd)
{
	int flags;

	flags = fcntl(fd, F_GETFL);
	flags |= O_NONBLOCK;
	if (-1 == fcntl(fd, F_SETFL, flags))
		CroakErrno("couldn't unblock fd %d", fd);
}

#if defined(T2_USE_POSIX_SPAWN)
// Starts "/bin/sh -c cmd_line" with stdout and stderr going to the given pipe
// ends, stdin inherited, every other descriptor closed, and no signals
// blocked. Returns the child's pid, or -1 with errno set.
static pid_t SpawnChild(const char* cmd_line, char** envp, int stdout_fd, int stderr_fd)
{
	const char *args[] = { "/bin/sh", "-c", cmd_line, NULL };

	posix_spawn_file_actions_t actions;
	posix_spawnattr_t attr;
	posix_spawn_file_actions_init(&actions);
	posix_spawnattr_init(&attr);

	int rc = 0;

	if (0 == rc) rc = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO);
	if (0 == rc) rc = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO);

	short flags = POSIX_SPAWN_SETSIGMASK;
#if defined(POSIX_SPAWN_CLOEXEC_DEFAULT)
	/* Close every descriptor the file actions don't mention - so stdin must be
	 * mentioned to be kept. Only if it is open, though: tundra may have been
	 * started with stdin closed, and an action on a closed descriptor would
	 * make every spawn fail. */
	flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
	if (0 == rc && -1 != fcntl(STDIN_FILENO, F_GETFD))
		rc = posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
#else
	if (0 == rc) rc = posix_spawn_file_actions_addclosefrom_np(&actions, 3);
#endif

	sigset_t no_signals;
	sigemptyset(&no_signals);
	if (0 == rc) rc = posix_spawnattr_setsigmask(&attr, &no_signals);
	if (0 == rc) rc = posix_spawnattr_setflags(&attr, flags);

	pid_t pid = -1;
	if (0 == rc) rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, (char* const*) args, envp);

	posix_spawnattr_destroy(&attr);
	posix_spawn_file_actions_destroy(&actions);

	if (0 != rc)
	{
		errno = rc;
		return -1;
	}
	return pid;
}
#else
// Closes every descriptor from 3 up, so that a command inherits only stdin,
// stdout and stderr - not the pipes of other commands started at the same
// time (which long-lived processes a command starts, such as compiler servers,
// would otherwise hold open), nor files tundra has open (the mapped state
// files, and files being read or written on other threads).
//
// Called in the child between fork() and exec, so it may only make
// async-signal-safe calls. fd_limit, the number of descriptors to close one by
// one where there is no better way, comes from the parent.
#if defined(TUNDRA_LINUX)
// Closes the descriptors from 3 up that /proc/self/fd lists, reading it with
// the getdents64 system call (opendir() and readdir() may allocate, which
// isn't allowed here). Returns false if /proc/self/fd can't be read.
static bool CloseDescriptorsListedInProc()
{
	int dir = open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (-1 == dir)
		return false;

	/* Entries are struct linux_dirent64: d_ino (8 bytes), d_off (8),
	 * d_reclen (2), d_type (1), then the NUL-terminated name. */
	alignas(8) char buf[4096];
	long count;
	for (;;)
	{
		do
		{
			count = syscall(SYS_getdents64, dir, buf, sizeof buf);
		} while (count < 0 && EINTR == errno);

		if (count <= 0)
			break;

		for (long offset = 0; offset < count; )
		{
			unsigned short reclen;
			memcpy(&reclen, buf + offset + 16, sizeof reclen);
			if (0 == reclen)
			{
				close(dir);
				return false;
			}
			const char* name = buf + offset + 19;

			int fd = 0;
			bool is_number = '\0' != name[0];
			for (const char* c = name; *c; ++c)
			{
				if (*c < '0' || *c > '9')
				{
					is_number = false;
					break;
				}
				fd = fd * 10 + (*c - '0');
			}

			/* Closing descriptors while reading the listing is fine: it is
			 * read in descriptor order, from where the last read left off. */
			if (is_number && fd >= 3 && fd != dir)
				close(fd);

			offset += reclen;
		}
	}

	close(dir);
	return 0 == count;
}

#if defined(SYS_close_range)
static bool s_CloseRangeAvailable = false;
#endif
#endif

static void CloseInheritedDescriptors(int fd_limit)
{
#if defined(TUNDRA_LINUX)
#if defined(SYS_close_range)
	if (kExecCloseAuto == g_ExecCloseMode && 0 == syscall(SYS_close_range, 3u, ~0u, 0u))
		return;
#endif
	/* close_range() is missing before Linux 5.9 (ENOSYS), and may be blocked
	 * by a seccomp filter: close what /proc/self/fd lists instead. */
	if (kExecCloseLoop != g_ExecCloseMode && CloseDescriptorsListedInProc())
		return;
	/* Last resort (e.g. no /proc): close them one by one. */
	for (int fd = 3; fd < fd_limit; ++fd)
		close(fd);
#elif defined(TUNDRA_FREEBSD) || defined(TUNDRA_NETBSD) || defined(TUNDRA_OPENBSD)
	(void) fd_limit;
	closefrom(3);
#else
	/* Last resort: close them one by one. */
	for (int fd = 3; fd < fd_limit; ++fd)
		close(fd);
#endif
}

// How many descriptors CloseInheritedDescriptors() closes one by one: the
// open file limit, capped so that a huge limit doesn't make every command
// start slowly. (Only used as a last resort, e.g. on Linux without /proc.)
static int InheritedDescriptorLimit()
{
#if defined(TUNDRA_FREEBSD) || defined(TUNDRA_NETBSD) || defined(TUNDRA_OPENBSD)
	return 0;
#else
#if defined(TUNDRA_LINUX) && defined(SYS_close_range)
	if (kExecCloseAuto == g_ExecCloseMode && s_CloseRangeAvailable)
		return 0;
#endif
	const int kMaxLimit = 65536;
	struct rlimit lim;
	if (0 == getrlimit(RLIMIT_NOFILE, &lim) && lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < rlim_t(kMaxLimit))
		return int(lim.rlim_cur);
	return kMaxLimit;
#endif
}

int ExecInheritedDescriptorLimitForTest()
{
	return InheritedDescriptorLimit();
}

bool ExecCloseDescriptorsListedInProcForTest()
{
#if defined(TUNDRA_LINUX)
	return CloseDescriptorsListedInProc();
#else
	return false;
#endif
}
#endif

#if defined(T2_USE_POSIX_SPAWN)
int ExecInheritedDescriptorLimitForTest()
{
	return -1;
}

bool ExecCloseDescriptorsListedInProcForTest()
{
	return false;
}
#endif

static int DefaultPoll(struct pollfd* fds, int count, int timeout_ms)
{
	return poll(fds, count, timeout_ms);
}

ExecPollFunction g_ExecPoll = DefaultPoll;
ExecCloseMode    g_ExecCloseMode = kExecCloseAuto;

// Ensure descriptors 0..2 are occupied so concurrent pipe() calls in
// ExecuteProcess() can never transiently land on stdin/stdout/stderr and race
// with fork(), posix_spawn(), or TerminalIoEmit() on other threads.
static void EnsureStdioDescriptorsOpen()
{
	for (int fd = 0; fd <= 2; ++fd)
	{
		if (-1 == fcntl(fd, F_GETFD) && EBADF == errno)
		{
			int devnull = open("/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY);
			if (-1 != devnull && devnull != fd)
			{
				dup2(devnull, fd);
				close(devnull);
			}
		}
	}
}

void ExecInit(int thread_count)
{
	EnsureStdioDescriptorsOpen();
#if !defined(T2_USE_POSIX_SPAWN) && defined(TUNDRA_LINUX) && defined(SYS_close_range)
	// Probe whether close_range() is supported and allowed without closing
	// anything: first > last yields EINVAL when supported, ENOSYS/EPERM otherwise.
	s_CloseRangeAvailable = (-1 == syscall(SYS_close_range, 1u, 0u, 0u) && EINVAL == errno);
#endif
	static bool s_TerminalInitialized = false;
	if (!s_TerminalInitialized)
	{
		TerminalIoInit();
		s_TerminalInitialized = true;
	}
}

enum ReadStatus
{
	kReadData,    // Read some output.
	kReadAgain,   // Nothing to read right now.
	kReadClosed   // The pipe is closed (or broken); nothing more will come.
};

static ReadStatus
EmitData(int job_id, int is_stderr, int sort_key, int fd)
{
	char text[8192];
	ssize_t count;

	do
	{
		count = read(fd, text, sizeof(text)-1);
	} while (count < 0 && EINTR == errno);

	if (count > 0)
	{
		text[count] = '\0';
		TerminalIoEmit(job_id, is_stderr, sort_key, text, count);
		return kReadData;
	}

	/* End of file. read() doesn't set errno in this case, so it must not be
	 * looked at: it may still hold EAGAIN from an earlier call. */
	if (0 == count)
		return kReadClosed;

	if (EAGAIN == errno || EWOULDBLOCK == errno)
		return kReadAgain;

	return kReadClosed;
}

ExecResult
ExecuteProcess(
		const char* cmd_line,
		int env_count,
		const EnvVariable *env_vars,
		int job_id,
		int echo_cmdline,
		const char *annotation)
{
	ExecEnv* env = ExecCreateEnv(env_count, env_vars);
	ExecResult result = ExecuteProcess(cmd_line, env, job_id, echo_cmdline, annotation);
	ExecDestroyEnv(env);
	return result;
}

ExecResult
ExecuteProcess(
		const char* cmd_line,
		const ExecEnv *env,
		int job_id,
		int echo_cmdline,
		const char *annotation)
{
  ExecResult result;

  result.m_ReturnCode   = 1;
  result.m_WasSignalled = false;

	pid_t child;
	const int pipe_read = 0;
	const int pipe_write = 1;

	/* Create a pair of pipes to read back stdout, stderr */
	int stdout_pipe[2], stderr_pipe[2];

	if (!CreatePipeAboveStdio(stdout_pipe))
	{
		perror("pipe failed");
		return result;
	}

	if (!CreatePipeAboveStdio(stderr_pipe))
	{
		perror("pipe failed");
		close(stdout_pipe[0]);
		close(stdout_pipe[1]);
		return result;
	}

	char** exec_env = env ? env->m_Entries : environ;

#if defined(T2_USE_POSIX_SPAWN)
	child = SpawnChild(cmd_line, exec_env, stdout_pipe[pipe_write], stderr_pipe[pipe_write]);
#else
	const int fd_limit = InheritedDescriptorLimit();

	child = fork();

	if (0 == child)
	{
		/* Only async-signal-safe calls from here on; see BuildChildEnvironment(). */
		const char *args[] = { "/bin/sh", "-c", cmd_line, NULL };

		close(stdout_pipe[pipe_read]);
		close(stderr_pipe[pipe_read]);

		if (-1 == dup2(stdout_pipe[pipe_write], STDOUT_FILENO) ||
		    -1 == dup2(stderr_pipe[pipe_write], STDERR_FILENO))
		{
			/* write() is async-signal-safe, unlike perror(). Without a message
			 * this would look like the shell reporting "command not found". */
			static const char kMessage[] = "tundra: couldn't redirect output of child process\n";
			if (write(STDERR_FILENO, kMessage, sizeof(kMessage) - 1)) {}
			_exit(127);
		}

		close(stdout_pipe[pipe_write]);
		close(stderr_pipe[pipe_write]);

		CloseInheritedDescriptors(fd_limit);

		sigset_t sigs;
		sigfillset(&sigs);
		sigprocmask(SIG_UNBLOCK, &sigs, 0);

		execve("/bin/sh", (char **) args, exec_env);

		/* exec failed. Use _exit() rather than exit(): exit() would run this
		 * process's atexit handlers and flush stdio buffers copied from the
		 * parent, printing their contents a second time. */
		_exit(127);
	}
#endif

	if (-1 == child)
	{
		perror("couldn't start child process");
		close(stdout_pipe[pipe_read]);
		close(stderr_pipe[pipe_read]);
		close(stdout_pipe[pipe_write]);
		close(stderr_pipe[pipe_write]);
		return result;
	}
	else
	{
		pid_t p;
		int return_code = 0;
		int sort_key = 0;
		int rfd_count = 2;
		int rfds[2];
		bool rfd_open[2] = { true, true };
		bool wait_failed = false;
		bool closed_pipes = false;

		rfds[0] = stdout_pipe[pipe_read];
		rfds[1] = stderr_pipe[pipe_read];

		SetFdNonBlocking(rfds[0]);
		SetFdNonBlocking(rfds[1]);

		/* Close write end of the pipe, we're just going to be reading */
		close(stdout_pipe[pipe_write]);
		close(stderr_pipe[pipe_write]);

		if (annotation)
			TerminalIoPrintf(job_id, -200, "%s\n", annotation);

		if (echo_cmdline)
			TerminalIoPrintf(job_id, -199, "%s\n", cmd_line);

		/* Sit in a poll loop over the two fds. (Not select(): it can't handle
		 * descriptor numbers of FD_SETSIZE or more, which a build with many
		 * open files reaches.) */

		for (;;)
		{
			/* don't poll if we know both pipes are closed */
			if (rfd_count > 0)
			{
				struct pollfd pfds[2];
				int pfd_index[2];
				int pfd_count = 0;

				for (int i = 0; i < 2; ++i)
				{
					if (rfd_open[i])
					{
						pfds[pfd_count].fd      = rfds[i];
						pfds[pfd_count].events  = POLLIN;
						pfds[pfd_count].revents = 0;
						pfd_index[pfd_count]     = i;
						++pfd_count;
					}
				}

				int count = g_ExecPoll(pfds, pfd_count, 500);

				if (-1 == count)
				{
					if (EINTR != errno)
					{
						/* Can't read output any more; just wait for the process to exit.
						 * Close the pipes first: if they stayed open, a command that is
						 * still writing would fill them and block forever, and so would
						 * the waitpid() below. Closed, its writes fail with EPIPE. */
						perror("poll failed");
						closed_pipes = true;
						for (int i = 0; i < 2; ++i)
						{
							close(rfds[i]);
							rfds[i] = -1;
							rfd_open[i] = false;
						}
						rfd_count = 0;
					}
				}
				else
				{
					for (int k = 0; k < pfd_count; ++k)
					{
						/* POLLHUP/POLLERR/POLLNVAL: the pipe was closed or failed; read()
						 * reports which, and treats an invalid descriptor as closed. */
						if (pfds[k].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))
						{
							int i = pfd_index[k];
							if (kReadClosed == EmitData(job_id, /*is_stderr:*/ 1 == i, sort_key++, rfds[i]))
							{
								/* Done with this FD. */
								rfd_open[i] = false;
								--rfd_count;
							}
						}
					}
				}
			}

			return_code = 0;
			p = waitpid(child, &return_code, rfd_count > 0 ? WNOHANG : 0);

			if (0 == p)
			{
				/* child still running */
				continue;
			}
			else if (-1 == p && EINTR == errno)
			{
				continue;
			}
			else if (p != child)
			{
				perror("waitpid failed");
				wait_failed = true;
				break;
			}
			else
			{
				/* process has exited */
				break;
			}
		}

		/* The process has exited, but output it wrote just before exiting can
		 * still be in the pipes. Read what is there now. Don't wait for the pipes
		 * to close: a background process the command started may keep them open.
		 * (The read limit only guards against such a process writing endlessly;
		 * a full 64KB pipe needs 8 reads.) */
		for (int i = 0; i < 2; ++i)
		{
			for (int reads = 0; rfd_open[i] && reads < 64; ++reads)
			{
				if (kReadData != EmitData(job_id, /*is_stderr:*/ 1 == i, sort_key++, rfds[i]))
					break;
			}
		}

		for (int i = 0; i < 2; ++i)
		{
			if (-1 != rfds[i])
				close(rfds[i]);
		}

		if (wait_failed)
		{
			/* The exit status is unknown; report a failure, not a signal. */
			result.m_ReturnCode   = 1;
			TerminalIoPrintf(job_id, INT_MAX, "couldn't get exit status of child process: %s\n", cmd_line);
		}
		else if (WIFSIGNALED(return_code) && closed_pipes && SIGPIPE == WTERMSIG(return_code))
		{
			/* The pipes were closed above, so this SIGPIPE is tundra's doing: a
			 * failure of the command, not a signal that should stop the build. */
			result.m_ReturnCode   = 1;
			TerminalIoPrintf(job_id, INT_MAX, "child process failed: its output could not be read: %s\n", cmd_line);
		}
		else if (WIFSIGNALED(return_code))
    {
			result.m_ReturnCode   = 1;
			result.m_WasSignalled = true;

			int sig = WTERMSIG(return_code);
			TerminalIoPrintf(job_id, INT_MAX, "child process exited on signal %d: %s\n", sig, cmd_line);
		}
		else
    {
			result.m_ReturnCode   = WEXITSTATUS(return_code);

			if (0 != result.m_ReturnCode && !echo_cmdline)
			{
				TerminalIoPrintf(job_id, INT_MAX, "child process failed with exit code %d: %s\n", result.m_ReturnCode, cmd_line);
			}
    }

		TerminalIoJobExit(job_id);

		return result;
	}
}

}
#endif /* TUNDRA_UNIX */

