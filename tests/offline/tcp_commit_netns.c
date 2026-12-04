/* SPDX-License-Identifier: GPL-3.0-or-later
 * Isolated 15-flow native commit benchmark. Never uses the host network.
 * Exit 77 means user/net namespaces unavailable, NOT a performance pass.
 */
#include "../../aether-proxy/src/native/tcp-observe.c"
#include <assert.h>
#include <sched.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <net/if.h>

static int proc_write(const char *path, const char *text)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0) return -1;
	ssize_t n = write(fd, text, strlen(text));
	int error = errno;
	close(fd);
	return n == (ssize_t)strlen(text) ? 0 : fail(error ? error : EIO);
}

static int enter_namespaces(void)
{
	uid_t uid = getuid();
	gid_t gid = getgid();
	if (unshare(CLONE_NEWUSER | CLONE_NEWNET)) {
		printf("NETNS_UNAVAILABLE: %s\n", strerror(errno));
		return 77;
	}
	char map[80];
	if (proc_write("/proc/self/setgroups", "deny\n")) {
		perror("setgroups"); return 1;
	}
	snprintf(map, sizeof(map), "0 %lu 1\n", (unsigned long)uid);
	if (proc_write("/proc/self/uid_map", map)) { perror("uid_map"); return 1; }
	snprintf(map, sizeof(map), "0 %lu 1\n", (unsigned long)gid);
	if (proc_write("/proc/self/gid_map", map)) { perror("gid_map"); return 1; }
	return 0;
}

static void check_runner_map(const char *path)
{
	FILE *file = fopen(path, "r");
	unsigned inner, outer, count;
	char extra;
	assert(file && fscanf(file, "%u %u %u %c", &inner, &outer, &count, &extra) == 3);
	assert(inner == 0 && outer != 0 && count == 1);
	fclose(file);
}

int main(int argc, char **argv)
{
	if (argc == 1) {
		int rc = enter_namespaces();
		if (rc) return rc;
	} else {
		/* CI's trusted unshare launcher maps just the runner into uid/gid 0.
		 * Never rely on a claimed network namespace: create one ourselves. */
		assert(argc == 2 && !strcmp(argv[1], "--mapped-user"));
		assert(getuid() == 0 && getgid() == 0 && getgroups(0, NULL) == 0);
		check_runner_map("/proc/self/uid_map");
		check_runner_map("/proc/self/gid_map");
		if (unshare(CLONE_NEWNET)) { perror("unshare net"); return 1; }
	}
	int control = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	assert(control >= 0);
	struct ifreq interface = { .ifr_name = "lo" };
	assert(ioctl(control, SIOCGIFFLAGS, &interface) == 0);
	interface.ifr_flags |= IFF_UP;
	assert(ioctl(control, SIOCSIFFLAGS, &interface) == 0);
	close(control);

	int listener = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), one = 1;
	assert(listener >= 0);
	assert(setsockopt(listener, SOL_IP, IP_TRANSPARENT, &one, sizeof(one)) == 0);
	struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	assert(bind(listener, (void *)&address, sizeof(address)) == 0);
	assert(listen(listener, 32) == 0);
	socklen_t length = sizeof(address);
	assert(getsockname(listener, (void *)&address, &length) == 0);
	int ready[2], release[2];
	assert(pipe(ready) == 0 && pipe(release) == 0);
	pid_t child = fork();
	assert(child >= 0);
	if (!child) {
		close(ready[0]); close(release[1]);
		int accepted[15];
		for (size_t i = 0; i < 15; i++) {
			accepted[i] = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
			assert(accepted[i] >= 0);
		}
		assert(write(ready[1], "!", 1) == 1);
		char byte;
		ssize_t n;
		do { n = read(release[0], &byte, 1); } while (n < 0 && errno == EINTR);
		_exit(n < 0 ? 1 : 0);
	}
	close(ready[1]); close(release[0]); close(listener);
	struct aether_tcp_owner *owner = NULL;
	assert(aether_tcp_owner_open(child, "/proc/self/exe", &owner) == 0);
	int clients[15];
	for (size_t i = 0; i < 15; i++) {
		clients[i] = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
		assert(clients[i] >= 0 && connect(clients[i], (void *)&address, sizeof(address)) == 0);
	}
	char byte;
	assert(read(ready[0], &byte, 1) == 1);
	close(ready[0]);
	struct aether_tcp_session *session = NULL;
	int64_t start = monotonic_ms();
	assert(aether_tcp_owner_capture(owner, &session) == 0);
	int64_t capture_ms = monotonic_ms() - start;
	assert(aether_tcp_candidate_count(session) == 15);
	size_t indices[15];
	for (size_t i = 0; i < 15; i++) indices[i] = i;
	struct aether_tcp_item_result items[15];
	struct aether_tcp_commit_result result;
	start = monotonic_ms();
	int rc = aether_tcp_commit(true, session, indices, 15, items, &result);
	int64_t commit_ms = monotonic_ms() - start;
	printf("NETNS_MEASURED: flows=15 tcp_capture=%lldms tcp_commit=%lldms destroyed=%zu gone=%zu uncertain=%zu error=%d\n",
	       (long long)capture_ms, (long long)commit_ms, result.destroyed, result.gone, result.uncertain, result.error);
	fflush(stdout);
	assert(rc == 0 && result.destroyed == 15 && !result.gone && !result.uncertain);
	assert(commit_ms < 2000);
	for (size_t i = 0; i < 15; i++) {
		assert(items[i].sent && items[i].acked && items[i].state == AETHER_TCP_DESTROYED);
		struct pollfd p = { .fd = clients[i], .events = POLLIN };
		assert(poll(&p, 1, 1000) == 1);
		assert(recv(clients[i], &byte, 1, MSG_DONTWAIT) == -1 && errno == ECONNRESET);
		close(clients[i]);
	}
	aether_tcp_session_free(session);
	aether_tcp_owner_free(owner);
	close(release[1]);
	int status;
	assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
	return 0;
}
