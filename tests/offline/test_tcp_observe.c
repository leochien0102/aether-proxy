/* SPDX-License-Identifier: GPL-3.0-or-later
 * Pure local tests: no netlink, root, namespaces or Xray.
 * cc -std=c11 -Wall -Wextra -Werror -O2 tests/offline/test_tcp_observe.c -o /tmp/test-tcp-observe
 * /tmp/test-tcp-observe
 * Repeat optionally with -fsanitize=address,undefined -g.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <limits.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int fake_socket(int, int, int);
static int fake_bind(int, const struct sockaddr *, socklen_t);
static int fake_close(int);
static int fake_poll(struct pollfd *, nfds_t, int);
static int fake_clock_gettime(clockid_t, struct timespec *);
static ssize_t fake_sendto(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
static ssize_t fake_recvmsg(int, struct msghdr *, int);
#define socket fake_socket
#define bind fake_bind
#define close fake_close
#define poll fake_poll
#define clock_gettime fake_clock_gettime
#define sendto fake_sendto
#define recvmsg fake_recvmsg
#include "../../aether-proxy/src/native/tcp-observe.c"
#undef socket
#undef bind
#undef close
#undef poll
#undef clock_gettime
#undef sendto
#undef recvmsg

#define FAKE_NETLINK (INT_MAX - 1)
static struct {
	bool active;
	struct aether_tcp_row *rows;
	size_t count, sent, received, queued, peak, drains, send_calls, dump_next;
	uint32_t queue[64];
	unsigned dump_seq;
	bool dump_done;
	int fault, fail_after, ack_delay;
	int64_t now;
} sim;
enum { SIM_OK, SIM_ENOBUFS, SIM_MISSING, SIM_DUPLICATE, SIM_FOREIGN,
       SIM_SEND_FAIL, SIM_IDENTITY_FAIL, SIM_OWNER_FAIL, SIM_NEGATIVE,
       SIM_GAPS, SIM_BUDGET_FAIL, SIM_SEND_RECV_FAIL };
static int fixture_proc;

static int fake_socket(int domain, int type, int protocol)
{
	assert(sim.active && domain == AF_NETLINK && protocol == NETLINK_SOCK_DIAG);
	assert(type & SOCK_NONBLOCK);
	return FAKE_NETLINK;
}

static int fake_bind(int fd, const struct sockaddr *address, socklen_t length)
{
	assert(sim.active && fd == FAKE_NETLINK && address->sa_family == AF_NETLINK);
	assert(length == sizeof(struct sockaddr_nl));
	return 0;
}

static int fake_close(int fd)
{
	return fd == FAKE_NETLINK ? 0 : close(fd);
}

static int fake_clock_gettime(clockid_t clock, struct timespec *ts)
{
	if (!sim.active) return clock_gettime(clock, ts);
	assert(clock == CLOCK_MONOTONIC);
	ts->tv_sec = sim.now / 1000;
	ts->tv_nsec = sim.now % 1000 * 1000000;
	return 0;
}

static int fake_poll(struct pollfd *fds, nfds_t count, int timeout)
{
	if (!sim.active) return poll(fds, count, timeout);
	assert(count == 1);
	if (fds[0].fd != FAKE_NETLINK) {
		assert(timeout == 0);
		return sim.fault == SIM_IDENTITY_FAIL && sim.sent == (size_t)sim.fail_after;
	}
	assert(timeout > 0 && timeout <= 1500);
	if (sim.fault == SIM_MISSING && sim.sent && !sim.queued) {
		sim.now += timeout;
		return 0;
	}
	return 1;
}

static ssize_t fake_sendto(int fd, const void *data, size_t length, int flags,
                          const struct sockaddr *address, socklen_t address_length)
{
	assert(sim.active && fd == FAKE_NETLINK && address->sa_family == AF_NETLINK);
	assert(address_length == sizeof(struct sockaddr_nl));
	const struct nlmsghdr *h = data;
	assert(length == h->nlmsg_len);
	if (h->nlmsg_type == SOCK_DIAG_BY_FAMILY) {
		sim.dump_seq = h->nlmsg_seq;
		sim.dump_done = false;
		sim.dump_next = 0;
		return length;
	}
	assert(h->nlmsg_type == SOCK_DESTROY && flags == MSG_DONTWAIT);
	sim.send_calls++;
	if ((sim.fault == SIM_SEND_FAIL || sim.fault == SIM_SEND_RECV_FAIL) &&
	    sim.sent == (size_t)sim.fail_after)
		return fail(EIO);
	/* A strict simulated kernel queue exposes the old unbounded sender. */
	assert(sim.queued < 64);
	size_t index = h->nlmsg_seq - 1;
	assert(index < sim.count);
	if (sim.fault == SIM_GAPS) assert(index % 3 != 0);
	else assert(h->nlmsg_seq == sim.sent + 1);
	const struct inet_diag_req_v2 *req = NLMSG_DATA(h);
	assert(!memcmp(&req->id, &sim.rows[index].id, sizeof(req->id)));
	sim.queue[sim.queued++] = h->nlmsg_seq;
	sim.sent++;
	if (sim.fault == SIM_BUDGET_FAIL && sim.sent == (size_t)sim.fail_after) sim.now += 1500;
	if (sim.queued > sim.peak) sim.peak = sim.queued;
	if (sim.fault == SIM_OWNER_FAIL && sim.sent == (size_t)sim.fail_after) {
		char path[64];
		snprintf(path, sizeof(path), "fd/%zu", sim.sent + 10);
		assert(unlinkat(fixture_proc, path, 0) == 0);
		assert(symlinkat("socket:[999999]", fixture_proc, path) == 0);
	}
	return length;
}

static ssize_t fake_recvmsg(int fd, struct msghdr *hdr, int flags)
{
	assert(sim.active && fd == FAKE_NETLINK && flags == MSG_DONTWAIT);
	struct sockaddr_nl sender = { .nl_family = AF_NETLINK };
	memcpy(hdr->msg_name, &sender, sizeof(sender));
	hdr->msg_namelen = sizeof(sender);
	hdr->msg_flags = 0;
	unsigned char *data = hdr->msg_iov[0].iov_base;
	size_t used = 0;
	if (!sim.sent) {
		if (!sim.dump_done && sim.dump_seq == AF_INET) {
			for (size_t i = sim.dump_next; i < sim.count; i++) {
				if (sim.fault == SIM_GAPS && i % 3 == 0) { sim.dump_next++; continue; }
				struct {
					struct nlmsghdr h;
					struct inet_diag_msg msg;
					struct rtattr attr;
					struct inet_diag_sockopt opt;
					unsigned char pad[RTA_ALIGN(sizeof(struct inet_diag_sockopt)) - sizeof(struct inet_diag_sockopt)];
				} packet = {
					.h = { .nlmsg_len = sizeof(packet), .nlmsg_type = SOCK_DIAG_BY_FAMILY,
					       .nlmsg_seq = sim.dump_seq },
					.msg = { .idiag_family = AF_INET, .idiag_state = TCP_ESTABLISHED_STATE,
					         .idiag_inode = sim.rows[i].inode, .id = sim.rows[i].id },
					.attr = { .rta_type = INET_DIAG_SOCKOPT,
					          .rta_len = RTA_LENGTH(sizeof(struct inet_diag_sockopt)) },
					.opt = { .transparent = 1 }
				};
				if (used + sizeof(packet) > hdr->msg_iov[0].iov_len) break;
				memcpy(data + used, &packet, sizeof(packet));
				used += sizeof(packet);
				sim.dump_next++;
			}
			sim.dump_done = sim.dump_next == sim.count;
			if (used) return used;
		}
		struct { struct nlmsghdr h; int error; } done = {
			.h = { .nlmsg_len = sizeof(done), .nlmsg_type = NLMSG_DONE, .nlmsg_seq = sim.dump_seq }
		};
		memcpy(data, &done, sizeof(done));
		return sizeof(done);
	}
	sim.drains++;
	sim.now += sim.ack_delay;
	if ((sim.fault == SIM_ENOBUFS && sim.sent > 64) ||
	    (sim.fault == SIM_SEND_RECV_FAIL && sim.sent == (size_t)sim.fail_after))
		return fail(ENOBUFS);
	assert(sim.queued);
	/* Reverse each window, split across datagrams, retain global sequences. */
	size_t take = sim.queued > 17 ? 17 : sim.queued;
	if (sim.fault == SIM_MISSING && take == sim.queued) take--;
	for (size_t i = 0; i < take; i++) {
		uint32_t seq = sim.queue[--sim.queued];
		struct { struct nlmsghdr h; struct nlmsgerr ack; } packet = {
			.h = { .nlmsg_len = sizeof(packet), .nlmsg_type = NLMSG_ERROR, .nlmsg_seq = seq },
			.ack = { .msg = destroy_header(seq - 1) }
		};
		if (sim.fault == SIM_NEGATIVE && seq == 65) packet.ack.error = -ENOENT;
		if (sim.fault == SIM_DUPLICATE && sim.sent > 64) {
			packet.h.nlmsg_seq = 1;
			packet.ack.msg = destroy_header(0);
		}
		if (sim.fault == SIM_FOREIGN && sim.sent > 64) packet.h.nlmsg_seq = sim.count + 1;
		memcpy(data + used, &packet, sizeof(packet));
		used += sizeof(packet);
		sim.received++;
	}
	if (sim.fault == SIM_MISSING && sim.queued == 1) sim.queued = 0;
	return used;
}

static void attr_tests(void)
{
	struct {
		struct rtattr attr;
		struct inet_diag_sockopt opt;
		unsigned char pad[RTA_ALIGN(sizeof(struct inet_diag_sockopt)) - sizeof(struct inet_diag_sockopt)];
	} packet = { .attr = { .rta_type = INET_DIAG_SOCKOPT,
	                      .rta_len = RTA_LENGTH(sizeof(struct inet_diag_sockopt)) } };
	assert(transparent_attr(&packet, sizeof(packet)) == 0);
	packet.opt.transparent = 1;
	assert(transparent_attr(&packet, sizeof(packet)) == 1);
	assert(transparent_attr(NULL, 0) == -1 && errno == EOPNOTSUPP);
	packet.attr.rta_type = INET_DIAG_MARK;
	assert(transparent_attr(&packet, sizeof(packet)) == -1 && errno == EOPNOTSUPP);
	packet.attr.rta_type = INET_DIAG_SOCKOPT;
	packet.attr.rta_len = RTA_LENGTH(1);
	assert(transparent_attr(&packet, sizeof(packet)) == -1 && errno == EPROTO);
	packet.attr.rta_len = RTA_LENGTH(sizeof(packet.opt));
	assert(transparent_attr(&packet, sizeof(packet) - 1) == -1 && errno == EPROTO);
	packet.attr.rta_len = 1;
	assert(transparent_attr(&packet, sizeof(packet)) == -1 && errno == EPROTO);
	packet.attr.rta_len = RTA_LENGTH(sizeof(packet.opt));
	packet.attr.rta_type |= NLA_F_NESTED;
	assert(transparent_attr(&packet, sizeof(packet)) == -1 && errno == EPROTO);
	packet.attr.rta_type = INET_DIAG_SOCKOPT;
	unsigned char duplicate[2 * sizeof(packet)];
	memcpy(duplicate, &packet, sizeof(packet));
	memcpy(duplicate + sizeof(packet), &packet, sizeof(packet));
	assert(transparent_attr(duplicate, sizeof(duplicate)) == -1 && errno == EPROTO);
}

static void selection_tests(int family)
{
	struct inet_diag_msg msg = { .idiag_family = family, .idiag_state = TCP_ESTABLISHED_STATE,
	                            .idiag_inode = 123 };
	msg.id.idiag_cookie[0] = 0x87654321;
	msg.id.idiag_cookie[1] = 0x12345678;
	if (family == AF_INET6) {
		assert(inet_pton(family, "::ffff:203.0.113.19", msg.id.idiag_src) == 1);
		assert(inet_pton(family, "::ffff:10.77.0.2", msg.id.idiag_dst) == 1);
	}
	assert(eligible(&msg));
	struct inet_diag_msg bad;
#define REJECT(change) do { bad = msg; change; assert(!eligible(&bad)); } while (0)
	REJECT(bad.idiag_family = AF_UNIX);
	REJECT(bad.idiag_state = 10);
	REJECT(bad.idiag_state = 8);
	REJECT(bad.idiag_inode = 0);
	REJECT(bad.id.idiag_if = 2);
	REJECT(bad.id.idiag_cookie[0] = bad.id.idiag_cookie[1] = INET_DIAG_NOCOOKIE);
	if (family == AF_INET6) {
		REJECT(bad.id.idiag_src[0] ^= 1);
		REJECT(bad.id.idiag_dst[0] ^= 1);
	}
#undef REJECT
	struct aether_tcp_row row = { .family = family, .inode = 123, .fd = 7, .id = msg.id }, changed;
	assert(same_row(&row, &row));
#define DIFFER(change) do { changed = row; change; assert(!same_row(&row, &changed)); } while (0)
	DIFFER(changed.family = AF_UNIX);
	DIFFER(changed.inode++);
	DIFFER(changed.id.idiag_sport++);
	DIFFER(changed.id.idiag_dport++);
	DIFFER(changed.id.idiag_src[0] ^= 1);
	DIFFER(changed.id.idiag_dst[3] ^= 1); /* also preserve IPv4 unused words */
	DIFFER(changed.id.idiag_cookie[0]++);
	DIFFER(changed.id.idiag_cookie[1]++);
	DIFFER(changed.id.idiag_if++);
#undef DIFFER
	struct proof owners[] = { { .fd = 7, .inode = 123 }, { .fd = 8, .inode = 124 } };
	assert(still_owned(&row, owners, 2));
	owners[0].fd++;
	assert(!still_owned(&row, owners, 2));
	owners[0].fd = 7;
	owners[0].inode++;
	assert(!still_owned(&row, owners, 2));
}

static void proc_tests(void)
{
	uint32_t inode;
	assert(link_inode("socket:[123]", &inode) == 1 && inode == 123);
	assert(link_inode("/some/file", &inode) == 0);
	assert(link_inode("anon_inode:[eventpoll]", &inode) == 0);
	const char *bad[] = { "socket:[]", "socket:[-1]", "socket:[0]", "socket:[1]x", "socket:[1" };
	for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++)
		assert(link_inode(bad[i], &inode) == -1 && errno == EPROTO);
	assert(link_inode("socket:[4294967296]", &inode) == -1 && errno == EOVERFLOW);
	char directory[] = "/tmp/aether-observe-test-XXXXXX";
	assert(mkdtemp(directory));
	int dir = open(directory, O_DIRECTORY | O_RDONLY | O_CLOEXEC);
	assert(dir >= 0);
	int file = openat(dir, "stat", O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
	assert(file >= 0);
	assert(dprintf(file, "123 (xray ) worker) S") > 0);
	for (int field = 4; field < 22; field++) assert(dprintf(file, " %d", field) > 0);
	assert(dprintf(file, " 987654321 23\n") > 0);
	close(file);
	uint64_t ticks = 0;
	assert(start_ticks(dir, &ticks) == 0 && ticks == 987654321);
	file = openat(dir, "stat", O_TRUNC | O_WRONLY | O_CLOEXEC);
	assert(file >= 0 && write(file, "bad\n", 4) == 4);
	close(file);
	assert(start_ticks(dir, &ticks) == -1 && errno == EPROTO);
	assert(mkdirat(dir, "fd", 0700) == 0);
	assert(symlinkat("socket:[123]", dir, "fd/7") == 0);
	assert(symlinkat("socket:[123]", dir, "fd/8") == 0); /* duplicate descriptors */
	assert(symlinkat("/nonexistent/file", dir, "fd/9") == 0);
	struct proof proofs[4];
	size_t count = 0;
	assert(owned_fds(dir, proofs, &count, 0) == 0 && count == 2);
	assert(owned_fds(dir, proofs, &count, monotonic_ms() - 1) == -1 && errno == ETIMEDOUT);
	assert(owned_fds(dir, proofs, &count, 0) == 0 && count == 2);
	struct aether_tcp_row row = { .fd = 7, .inode = 123 };
	assert(still_owned(&row, proofs, count));
	assert(owner_row_ok(dir, &row, proofs, count) == 0);
	assert(unlinkat(dir, "fd/7", 0) == 0);
	assert(symlinkat("socket:[124]", dir, "fd/7") == 0);
	/* Cached enumeration must not authorize a reused fd. */
	assert(owner_row_ok(dir, &row, proofs, count) == -1 && errno == ESTALE);
	assert(owned_fds(dir, proofs, &count, 0) == 0 && count == 2);
	assert(!still_owned(&row, proofs, count));
	assert(unlinkat(dir, "fd/7", 0) == 0);
	assert(unlinkat(dir, "fd/8", 0) == 0);
	assert(unlinkat(dir, "fd/9", 0) == 0);
	assert(unlinkat(dir, "fd", AT_REMOVEDIR) == 0);
	assert(unlinkat(dir, "stat", 0) == 0);
	close(dir);
	assert(rmdir(directory) == 0);
}

static void owner_tests(void)
{
	int channel[2];
	assert(pipe(channel) == 0);
	pid_t child = fork();
	assert(child >= 0);
	if (!child) {
		close(channel[1]);
		char byte;
		ssize_t n;
		do { n = read(channel[0], &byte, 1); } while (n < 0 && errno == EINTR);
		_exit(n < 0 ? 1 : 0);
	}
	close(channel[0]);
	struct aether_tcp_owner *owner = NULL, *denied = NULL;
	int rc = aether_tcp_owner_open(child, "/proc/self/exe", &owner);
	if (rc < 0 && (errno == ENOSYS || errno == EOPNOTSUPP)) {
		close(channel[1]);
		assert(waitpid(child, NULL, 0) == child);
		puts("owner identity test: SKIP (pidfd unavailable)");
		return;
	}
	assert(rc == 0 && owner && owner->identity.pid == child);
	assert(identity_ok(owner->proc, owner->pidfd, &owner->identity) == 0);
	assert(aether_tcp_owner_open(getpid(), "/proc/self/exe", &denied) == -1 && errno == EPERM && !denied);
	struct aether_tcp_session *session = NULL;
	owner->identity.exe_ino ^= 1;
	assert(aether_tcp_owner_capture(owner, &session) == -1 && errno == ESTALE && !session);
	owner->identity.exe_ino ^= 1;
	owner->identity.start_ticks++;
	assert(aether_tcp_owner_capture(owner, &session) == -1 && errno == ESTALE && !session);
	owner->identity.start_ticks--;
	close(channel[1]);
	assert(waitpid(child, NULL, 0) == child);
	assert(aether_tcp_owner_capture(owner, &session) == -1 && errno == ESTALE && !session);
	aether_tcp_owner_free(owner);
}

static void revoke_tests(void)
{
	struct aether_tcp_commit_result result;
	assert(aether_tcp_commit(false, (void *)1, (void *)1, SIZE_MAX, (void *)1, &result) == 0);
	assert(result.state == AETHER_TCP_DISABLED && !result.destroyed && !result.gone);
	struct aether_tcp_session *disabled = (void *)1;
	assert(aether_tcp_capture(false, (void *)1, &disabled) == 0 && disabled == NULL);
	struct aether_tcp_session s = { .proc = -1, .pidfd = -1 };
	assert(selection_ok(&s, NULL, 0) == 0);
	struct aether_tcp_row stored[3] = { { .inode = 123 }, {0}, {0} }, copy;
	s.captured.rows = stored;
	s.captured.count = 3;
	assert(aether_tcp_candidate(&s, 0, &copy) == 0);
	copy.inode = 456;
	assert(s.captured.rows[0].inode == 123);
	assert(aether_tcp_candidate(&s, 3, &copy) == -1 && errno == EINVAL);
	size_t good[] = {2, 0}, duplicate[] = {1, 1}, invalid[] = {3};
	assert(selection_ok(&s, good, 2) == 0);
	assert(selection_ok(&s, duplicate, 2) == -1 && errno == EINVAL);
	assert(selection_ok(&s, invalid, 1) == -1 && errno == EINVAL);
	assert(selection_ok(&s, NULL, 1) == -1 && errno == EINVAL);
	struct aether_tcp_item_result items[2];
	assert(aether_tcp_commit(true, &s, duplicate, 2, items, &result) == -1);
	assert(!s.consumed && result.state == AETHER_TCP_BATCH_FAILED);
	assert(aether_tcp_commit(true, &s, NULL, 0, NULL, &result) == 0 && s.consumed);
	assert(aether_tcp_commit(true, &s, NULL, 0, NULL, &result) == -1 && errno == EINVAL);
	assert(error_state(ENOENT) == AETHER_TCP_GONE);
	assert(error_state(ESRCH) == AETHER_TCP_GONE);
	assert(error_state(EOPNOTSUPP) == AETHER_TCP_UNSUPPORTED);
	assert(error_state(ENOSYS) == AETHER_TCP_UNSUPPORTED);
	assert(error_state(EPERM) == AETHER_TCP_FAILED);
	assert(error_state(EAGAIN) == AETHER_TCP_FAILED);
	result = (struct aether_tcp_commit_result){0};
	assert(batch_failure(&result, EOPNOTSUPP, true) == -1);
	assert(result.state == AETHER_TCP_BATCH_UNSUPPORTED);
	result.destroyed = 1;
	assert(batch_failure(&result, EPERM, false) == -1 && result.state == AETHER_TCP_PARTIAL);
	result.destroyed = 0;
	result.uncertain = 1;
	assert(batch_failure(&result, EAGAIN, false) == -1 && result.state == AETHER_TCP_PARTIAL);

	struct nlmsghdr request = { .nlmsg_type = SOCK_DESTROY, .nlmsg_seq = 1,
	                           .nlmsg_len = NLMSG_LENGTH(sizeof(struct inet_diag_req_v2)) };
	struct { struct nlmsghdr h; struct nlmsgerr ack; } packet = {
		.h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct nlmsgerr)),
		       .nlmsg_type = NLMSG_ERROR, .nlmsg_seq = 1 }
	};
	packet.ack.msg = request;
	bool valid;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == 0 && valid);
	packet.ack.error = -EOPNOTSUPP;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && valid && errno == EOPNOTSUPP);
	packet.ack.error = -ENOENT;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && valid && errno == ENOENT);
	packet.ack.error = -EPERM;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && valid && errno == EPERM);
	packet.ack.error = INT_MIN;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && !valid && errno == EPROTO);
	packet.ack.error = 0;
	packet.h.nlmsg_seq++;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && !valid);
	packet.h.nlmsg_seq--;
	packet.ack.msg.nlmsg_type = SOCK_DIAG_BY_FAMILY;
	assert(ack_error(&packet, sizeof(packet), &request, &valid) == -1 && !valid);
	packet.ack.msg = request;
	assert(ack_error(&packet, sizeof(packet) - 1, &request, &valid) == -1 && !valid);
}

static void batch_tests(void)
{
	struct { struct nlmsghdr h; struct nlmsgerr ack; } packets[3] = {0};
	struct aether_tcp_item_result items[4] = {0};
	/* Out-of-order multi-message ACK, followed by another datagram. */
	unsigned order[] = {2, 0, 1};
	for (size_t i = 0; i < 3; i++) {
		packets[i].h = (struct nlmsghdr){ .nlmsg_len = sizeof(packets[i]),
			.nlmsg_type = NLMSG_ERROR, .nlmsg_seq = order[i] + 1 };
		packets[i].ack.msg = destroy_header(order[i]);
		items[i].sent = true;
	}
	packets[0].ack.error = -ENOENT;
	packets[2].ack.error = -EPERM;
	size_t pending = 3;
	assert(batch_acks(packets, 2 * sizeof(packets[0]), items, 4, &pending) == 0);
	assert(pending == 1 && items[0].state == AETHER_TCP_DESTROYED && items[2].state == AETHER_TCP_GONE);
	assert(batch_acks(&packets[2], sizeof(packets[2]), items, 4, &pending) == 0);
	assert(!pending && items[1].state == AETHER_TCP_FAILED && items[1].error == EPERM);
	struct aether_tcp_commit_result result = { .state = AETHER_TCP_COMPLETE };
	items[3].state = AETHER_TCP_GONE;
	assert(finish_batch(items, 4, &result, 0) == -1 && errno == EPERM);
	assert(result.destroyed == 1 && result.gone == 2 && !result.uncertain && result.state == AETHER_TCP_PARTIAL);
	assert(batch_acks(packets, sizeof(packets[0]), items, 4, &pending) == -1 && errno == EPROTO);
	packets[0].h.nlmsg_seq = 99;
	assert(batch_acks(packets, sizeof(packets[0]), items, 4, &pending) == -1 && errno == EPROTO);
	packets[0].h.nlmsg_seq = 4; /* never sent */
	assert(batch_acks(packets, sizeof(packets[0]), items, 4, &pending) == -1 && errno == EPROTO);
	assert(batch_acks(packets, 3, items, 4, &pending) == -1 && errno == EPROTO);
	memset(items, 0, sizeof(items));
	for (size_t i = 0; i < 3; i++) {
		packets[i].h.nlmsg_seq = order[i] + 1;
		packets[i].ack.error = 0;
		items[i].sent = true;
	}
	pending = 3;
	assert(batch_acks(packets, sizeof(packets), items, 4, &pending) == 0 && !pending);
	result = (struct aether_tcp_commit_result){ .state = AETHER_TCP_COMPLETE };
	assert(finish_batch(items, 3, &result, 0) == 0 && result.destroyed == 3);

	/* A silent peer must consume only the batch budget, not N timeouts. */
	int channel[2];
	assert(pipe(channel) == 0);
	memset(items, 0, sizeof(items));
	for (size_t i = 0; i < 3; i++) items[i].sent = true;
	int64_t start = monotonic_ms();
	assert(collect_acks(channel[0], items, 4, 3, start + 20) == -1 && errno == ETIMEDOUT);
	assert(monotonic_ms() - start < 1000);
	result = (struct aether_tcp_commit_result){ .state = AETHER_TCP_COMPLETE };
	assert(finish_batch(items, 4, &result, ETIMEDOUT) == -1 && errno == ETIMEDOUT);
	assert(result.uncertain == 3 && !result.destroyed && !result.gone && result.state == AETHER_TCP_PARTIAL);
	assert(items[3].state == AETHER_TCP_NOT_ATTEMPTED && !items[3].sent);
	/* ACKs already confirmed before expiry remain confirmed. */
	items[0] = (struct aether_tcp_item_result){ .state = AETHER_TCP_DESTROYED, .sent = true, .acked = true };
	result = (struct aether_tcp_commit_result){ .state = AETHER_TCP_COMPLETE };
	assert(finish_batch(items, 4, &result, ETIMEDOUT) == -1);
	assert(result.destroyed == 1 && result.uncertain == 2 && result.state == AETHER_TCP_PARTIAL);
	close(channel[0]); close(channel[1]);
	assert(budget_left(monotonic_ms() - 1) == -1 && errno == ETIMEDOUT);
}

static void window_case(size_t count, int fault, int delay)
{
	struct aether_tcp_row *rows = calloc(count + 1, sizeof(*rows));
	size_t *indices = calloc(count + 1, sizeof(*indices));
	struct aether_tcp_item_result *items = calloc(count + 1, sizeof(*items));
	assert(rows && indices && items);
	char directory[] = "/tmp/aether-window-test-XXXXXX";
	assert(mkdtemp(directory));
	fixture_proc = open(directory, O_DIRECTORY | O_RDONLY | O_CLOEXEC);
	assert(fixture_proc >= 0);
	assert(mkdirat(fixture_proc, "fd", 0700) == 0);
	assert(mkdirat(fixture_proc, "ns", 0700) == 0);
	assert(symlinkat("/proc/self/exe", fixture_proc, "exe") == 0);
	assert(symlinkat("/proc/self/ns/net", fixture_proc, "ns/net") == 0);
	int file = openat(fixture_proc, "stat", O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
	assert(file >= 0 && dprintf(file, "123 (offline) S") > 0);
	for (int field = 4; field < 22; field++) assert(dprintf(file, " %d", field) > 0);
	assert(dprintf(file, " 100 23\n") > 0);
	close(file);
	struct stat exe, net;
	assert(stat("/proc/self/exe", &exe) == 0 && stat("/proc/self/ns/net", &net) == 0);
	struct aether_tcp_session session = {
		.proc = fixture_proc, .pidfd = -1,
		.identity = { .pid = 123, .start_ticks = 100, .exe_dev = exe.st_dev,
		              .exe_ino = exe.st_ino, .net_dev = net.st_dev, .net_ino = net.st_ino },
		.captured = { .rows = rows, .count = count }
	};
	for (size_t i = 0; i < count; i++) {
		rows[i] = (struct aether_tcp_row){ .family = AF_INET, .inode = i + 1000, .fd = i + 10 };
		rows[i].id.idiag_cookie[0] = i + 1;
		indices[i] = i;
		char path[64], link[64];
		snprintf(path, sizeof(path), "fd/%zu", i + 10);
		snprintf(link, sizeof(link), "socket:[%zu]", i + 1000);
		assert(symlinkat(link, fixture_proc, path) == 0);
	}
	memset(&sim, 0, sizeof(sim));
	sim.active = true;
	sim.rows = rows;
	sim.count = count;
	sim.fault = fault;
	sim.fail_after = 67;
	sim.ack_delay = delay;
	sim.now = 10000;
	struct aether_tcp_commit_result result;
	int rc = aether_tcp_commit(true, &session, indices, count, items, &result);
	int error = errno;
	sim.active = false;
	assert(session.consumed && sim.peak <= 64);
	if (fault == SIM_OK && !delay) {
		assert(rc == 0 && result.state == AETHER_TCP_COMPLETE);
		assert(result.destroyed == count && !result.uncertain && sim.sent == count);
	} else if (fault == SIM_NEGATIVE) {
		assert(rc == 0 && result.gone == 1 && result.destroyed == count - 1);
	} else if (fault == SIM_GAPS) {
		assert(rc == 0 && result.gone == (count + 2) / 3);
		assert(result.destroyed == count - result.gone && sim.sent == result.destroyed);
		assert(sim.peak == 64 && !result.uncertain);
	} else {
		int expected = delay || fault == SIM_MISSING || fault == SIM_BUDGET_FAIL ? ETIMEDOUT :
		               fault == SIM_ENOBUFS ? ENOBUFS :
		               fault == SIM_SEND_FAIL || fault == SIM_SEND_RECV_FAIL ? EIO :
		               fault == SIM_IDENTITY_FAIL || fault == SIM_OWNER_FAIL ? ESTALE : EPROTO;
		assert(rc == -1 && error == expected && result.error == expected);
		assert(sim.sent <= (fault == SIM_MISSING ? 64U : 128U));
		if (fault == SIM_SEND_FAIL || fault == SIM_IDENTITY_FAIL || fault == SIM_OWNER_FAIL) {
			assert(sim.sent == 67 && result.destroyed == 67 && !result.uncertain);
			assert(sim.drains == 5); /* Four first-window fragments, one tail drain. */
		} else {
			assert(result.uncertain && sim.drains ==
			       (fault == SIM_MISSING || fault == SIM_BUDGET_FAIL ? 4U : 5U));
			if (fault == SIM_BUDGET_FAIL || fault == SIM_SEND_RECV_FAIL)
				assert(sim.sent == 67 && result.destroyed == 64 && result.uncertain == 3);
		}
	}
	size_t uncertain = 0;
	for (size_t i = 0; i < count; i++) {
		if (!items[i].sent)
			assert(items[i].state == (fault == SIM_GAPS && i % 3 == 0 ?
			                         AETHER_TCP_GONE : AETHER_TCP_NOT_ATTEMPTED));
		if (items[i].sent && !items[i].acked) uncertain++;
	}
	assert(uncertain == result.uncertain);
	assert(sim.send_calls == sim.sent +
	       (fault == SIM_SEND_FAIL || fault == SIM_SEND_RECV_FAIL ? 1U : 0U));
	for (size_t i = 0; i < count; i++) {
		char path[64];
		snprintf(path, sizeof(path), "fd/%zu", i + 10);
		assert(unlinkat(fixture_proc, path, 0) == 0);
	}
	assert(unlinkat(fixture_proc, "fd", AT_REMOVEDIR) == 0);
	assert(unlinkat(fixture_proc, "ns/net", 0) == 0);
	assert(unlinkat(fixture_proc, "ns", AT_REMOVEDIR) == 0);
	assert(unlinkat(fixture_proc, "exe", 0) == 0);
	assert(unlinkat(fixture_proc, "stat", 0) == 0);
	close(fixture_proc);
	assert(rmdir(directory) == 0);
	free(rows);
	free(indices);
	free(items);
}

static void window_tests(void)
{
	const size_t counts[] = {0, 1, 63, 64, 65, 128, 129, 1024};
	for (size_t i = 0; i < sizeof(counts) / sizeof(*counts); i++) window_case(counts[i], SIM_OK, 0);
	for (int fault = SIM_ENOBUFS; fault <= SIM_NEGATIVE; fault++) window_case(129, fault, 0);
	window_case(129, SIM_OK, 300);
	window_case(129, SIM_GAPS, 0);
	window_case(129, SIM_BUDGET_FAIL, 0);
	window_case(129, SIM_SEND_RECV_FAIL, 0);
	puts("tcp ACK window: PASS (0/1/63/64/65/128/129/1024, reordered fragments, gaps, failures, shared deadline)");
}

int main(void)
{
	struct aether_tcp_snapshot out = {0};
	assert(aether_tcp_observe(false, (const void *)1, &out) == 0);
	assert(out.rows == NULL && out.count == 0);
	assert(aether_tcp_observe(true, NULL, &out) == -1 && errno == EINVAL);
	struct aether_tcp_identity invalid = {0};
	assert(aether_tcp_observe(true, &invalid, &out) == -1 && errno == EINVAL);
	assert(aether_tcp_observe(false, NULL, NULL) == -1 && errno == EINVAL);
	attr_tests();
	selection_tests(AF_INET);
	selection_tests(AF_INET6);
	proc_tests();
	revoke_tests();
	batch_tests();
	owner_tests();
	window_tests();
	puts("tcp-observe unit predicates: PASS (not a kernel integration test)");
	return 0;
}
