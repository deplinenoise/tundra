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
#include <spawn.h>
#if defined(TUNDRA_LINUX)
#include <sys/syscall.h>
#endif

#include <algorithm>

extern char** environ;

namespace t2
{

// Compares a variable name with the name part of an environment entry
// ("NAME=value"), ordering them as strcmp() would order the two names.
static int CompareNameToEntry(const char* name, const char* entry)
{
	for (;; ++name, ++entry)
	{
		const bool name_end  = '\0' == *name;
		const bool entry_end = '\0' == *entry || '=' == *entry;
		if (name_end || entry_end)
			return name_end == entry_end ? 0 : (name_end ? -1 : 1);
		if (*name != *entry)
			return (unsigned char) *name < (unsigned char) *entry ? -1 : 1;
	}
}

// True if environment entry "NAME=value" sets one of the names, which are sorted.
static bool IsReplacedVariable(const char* entry, const char* const* sorted_names, int count)
{
	int lo = 0, hi = count;
	while (lo < hi)
	{
		int mid = lo + (hi - lo) / 2;
		int c   = CompareNameToEntry(sorted_names[mid], entry);
		if (0 == c)
			return true;
		if (c < 0)
			lo = mid + 1;
		else
			hi = mid;
	}
	return false;
}

// Builds the environment for a child process: this process's environment,
// with env_vars added or replaced. It is built before fork(), because the
// child of a multithreaded process may only call async-signal-safe functions
// until it execs - setenv() allocates, and would deadlock if another thread
// held the allocator's lock when fork() was called.
//
// Returns a single malloc()ed block, for the caller to free(): the
// NULL-terminated array of entries, followed by the "NAME=value" strings for
// env_vars. Inherited entries point into this process's environment.
static char** BuildChildEnvironment(int env_count, const EnvVariable* env_vars)
{
	// Sort the names of env_vars, so that checking whether an inherited entry
	// is replaced is a binary search rather than a pass over all of them.
	const char** sorted_names = (const char**) alloca(env_count * sizeof(const char*));
	for (int i = 0; i < env_count; ++i)
		sorted_names[i] = env_vars[i].m_Name;
	std::sort(sorted_names, sorted_names + env_count, [](const char* l, const char* r) { return strcmp(l, r) < 0; });

	size_t entry_count  = env_count;
	size_t string_bytes = 0;

	for (char** e = environ; e && *e; ++e)
	{
		if (!IsReplacedVariable(*e, sorted_names, env_count))
			++entry_count;
	}

	for (int i = 0; i < env_count; ++i)
		string_bytes += strlen(env_vars[i].m_Name) + 1 + strlen(env_vars[i].m_Value) + 1;

	char** entries = (char**) malloc((entry_count + 1) * sizeof(char*) + string_bytes);
	if (!entries)
		Croak("couldn't allocate environment for child process");

	char** out     = entries;
	char*  strings = (char*) (entries + entry_count + 1);

	for (char** e = environ; e && *e; ++e)
	{
		if (!IsReplacedVariable(*e, sorted_names, env_count))
			*out++ = *e;
	}

	for (int i = 0; i < env_count; ++i)
	{
		*out++ = strings;
		strings += sprintf(strings, "%s=%s", env_vars[i].m_Name, env_vars[i].m_Value) + 1;
	}

	*out = nullptr;
	return entries;
}

static void SetFdNonBlocking(int fd)
{
	int flags;

	flags = fcntl(fd, F_GETFL);
	flags |= O_NONBLOCK;
	if (-1 == fcntl(fd, F_SETFL, flags))
		CroakErrno("couldn't unblock fd %d", fd);
}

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
	for (;;)
	{
		long count = syscall(SYS_getdents64, dir, buf, sizeof buf);
		if (count <= 0)
			break;

		for (long offset = 0; offset < count; )
		{
			unsigned short reclen;
			memcpy(&reclen, buf + offset + 16, sizeof reclen);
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
	return true;
}
#endif

static void CloseInheritedDescriptors(int fd_limit)
{
#if defined(TUNDRA_LINUX)
#if defined(SYS_close_range)
	if (0 == syscall(SYS_close_range, 3u, ~0u, 0u))
		return;
#endif
	/* close_range() is missing before Linux 5.9 (ENOSYS), and may be blocked
	 * by a seccomp filter: close what /proc/self/fd lists instead. */
	if (CloseDescriptorsListedInProc())
		return;
#elif defined(TUNDRA_FREEBSD) || defined(__NetBSD__) || defined(__OpenBSD__)
	closefrom(3);
	return;
#endif
	/* Last resort (e.g. no /proc): close them one by one. */
	for (int fd = 3; fd < fd_limit; ++fd)
		close(fd);
}

// How many descriptors CloseInheritedDescriptors() closes one by one: the
// open file limit, capped so that a huge limit doesn't make every command
// start slowly. (Only used as a last resort, e.g. on Linux without /proc.)
static int InheritedDescriptorLimit()
{
	const int kMaxLimit = 65536;
	struct rlimit lim;
	if (0 == getrlimit(RLIMIT_NOFILE, &lim) && lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < rlim_t(kMaxLimit))
		return int(lim.rlim_cur);
	return kMaxLimit;
}
#endif

static int DefaultPoll(struct pollfd* fds, int count, int timeout_ms)
{
	return poll(fds, count, timeout_ms);
}

ExecPollFunction g_ExecPoll = DefaultPoll;

void ExecInit(int thread_count)
{
	TerminalIoInit();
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
  ExecResult result;

  result.m_ReturnCode   = 1;
  result.m_WasSignalled = false;

	pid_t child;
	const int pipe_read = 0;
	const int pipe_write = 1;

	/* Create a pair of pipes to read back stdout, stderr */
	int stdout_pipe[2], stderr_pipe[2];

	if (-1 == pipe(stdout_pipe))
	{
		perror("pipe failed");
		return result;
	}

	if (-1 == pipe(stderr_pipe))
	{
		perror("pipe failed");
		close(stdout_pipe[0]);
		close(stdout_pipe[1]);
		return result;
	}

	char** child_env = BuildChildEnvironment(env_count, env_vars);

#if defined(T2_USE_POSIX_SPAWN)
	child = SpawnChild(cmd_line, child_env, stdout_pipe[pipe_write], stderr_pipe[pipe_write]);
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

		execve("/bin/sh", (char **) args, child_env);

		/* exec failed. Use _exit() rather than exit(): exit() would run this
		 * process's atexit handlers and flush stdio buffers copied from the
		 * parent, printing their contents a second time. */
		_exit(127);
	}
#endif

	/* The child has its own copy now (or, with posix_spawn(), is done with it). */
	free(child_env);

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

