/* SPDX-License-Identifier: GPL-3.0-or-later
 * Pure local tests: no netlink, root, namespaces or Xray.
 * cc -std=c11 -Wall -Wextra -Werror -O2 tests/offline/test_tcp_observe.c -o /tmp/test-tcp-observe
 * /tmp/test-tcp-observe
 * Repeat optionally with -fsanitize=address,undefined -g.
 */
#include "../../aether-proxy/src/native/tcp-observe.c"
#include <assert.h>
#include <sys/wait.h>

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
	puts("tcp-observe unit predicates: PASS (not a kernel integration test)");
	return 0;
}
