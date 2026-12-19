/* SPDX-License-Identifier: GPL-3.0-or-later */
#define _GNU_SOURCE
#include "tcp-observe.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/netlink.h>
#include <linux/sock_diag.h>
#include <linux/rtnetlink.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define COMMIT_BUDGET_MS 1500
#define COMMIT_ACK_WINDOW 64

static int64_t monotonic_ms(void)
{
	struct timespec ts;
	if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int budget_left(int64_t deadline)
{
	int64_t now = monotonic_ms();
	if (now < 0) return -1;
	if (now >= deadline) { errno = ETIMEDOUT; return -1; }
	return (int)(deadline - now);
}

/* Bound both work and memory. Overflow is an error, not a partial snapshot. */
#define MAX_SOCKETS 8192
#define MAX_SCANNED 65536
#define TCP_ESTABLISHED_STATE 1
struct proof {
	int fd;
	uint32_t inode;
};

static int fail(int error)
{
	errno = error;
	return -1;
}

static int start_ticks(int proc, uint64_t *ticks)
{
	char buf[4096], *p, *end;
	int fd = openat(proc, "stat", O_RDONLY | O_CLOEXEC);
	ssize_t n;
	if (fd < 0)
		return -1;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0 || n == (ssize_t)sizeof(buf) - 1)
		return fail(EPROTO);
	buf[n] = 0;
	p = strrchr(buf, ')');
	if (!p || p[1] != ' ')
		return fail(EPROTO);
	p += 2;
	/* p starts at field 3, comm may itself contain spaces and parentheses. */
	for (int field = 3; field < 22; field++) {
		p = strchr(p, ' ');
		if (!p)
			return fail(EPROTO);
		p++;
	}
	if (*p < '0' || *p > '9')
		return fail(EPROTO);
	errno = 0;
	*ticks = strtoull(p, &end, 10);
	if (errno || end == p || (*end != ' ' && *end != '\n'))
		return fail(EPROTO);
	return 0;
}

static int identity_ok(int proc, int pidfd, const struct aether_tcp_identity *id)
{
	struct stat exe, net, self;
	struct pollfd p = { .fd = pidfd, .events = POLLIN };
	uint64_t ticks;
	int rc = poll(&p, 1, 0);
	if (rc < 0)
		return -1;
	if (rc || start_ticks(proc, &ticks) < 0)
		return fail(ESTALE);
	if (fstatat(proc, "exe", &exe, 0) || fstatat(proc, "ns/net", &net, 0) ||
	    stat("/proc/self/ns/net", &self))
		return -1;
	if (ticks != id->start_ticks || exe.st_dev != id->exe_dev ||
	    exe.st_ino != id->exe_ino || net.st_dev != id->net_dev ||
	    net.st_ino != id->net_ino || self.st_dev != net.st_dev ||
	    self.st_ino != net.st_ino)
		return fail(ESTALE);
	return 0;
}

static int mapped(const void *address)
{
	static const unsigned char prefix[12] = {0,0,0,0,0,0,0,0,0,0,255,255};
	return !memcmp(address, prefix, sizeof(prefix));
}

/* 1 socket inode, 0 other fd, -1 malformed socket link. */
static int link_inode(const char *link, uint32_t *inode)
{
	char *end;
	if (strncmp(link, "socket:[", 8)) return 0;
	if (link[8] < '0' || link[8] > '9') return fail(EPROTO);
	errno = 0;
	unsigned long long value = strtoull(link + 8, &end, 10);
	if (errno || *end != ']' || end[1] || !value) return fail(EPROTO);
	/* diag inode is u32; do not compare a truncated proc inode. */
	if (value > UINT32_MAX) return fail(EOVERFLOW);
	*inode = value;
	return 1;
}

static int owned_fds(int proc, struct proof *proofs, size_t *count, int64_t deadline)
{
	int fd = openat(proc, "fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (fd < 0) return -1;
	DIR *dir = fdopendir(fd);
	if (!dir) { int error = errno; close(fd); return fail(error); }
	int result = -1;
	size_t scanned = 0;
	*count = 0;
	for (;;) {
		if (deadline && budget_left(deadline) < 0) break;
		errno = 0;
		struct dirent *entry = readdir(dir);
		if (!entry) { if (!errno) result = 0; break; }
		if (entry->d_name[0] == '.') continue;
		if (++scanned > MAX_SCANNED) { errno = E2BIG; break; }
		char *end, link[256];
		long number = strtol(entry->d_name, &end, 10);
		if (errno || end == entry->d_name || *end || number < 0 || number > INT_MAX) {
			errno = EPROTO; break;
		}
		ssize_t n = readlinkat(dirfd(dir), entry->d_name, link, sizeof(link) - 1);
		if (n < 0) { if (errno == ENOENT) continue; break; }
		if (n == (ssize_t)sizeof(link) - 1) { errno = EOVERFLOW; break; }
		link[n] = 0;
		uint32_t inode;
		int rc = link_inode(link, &inode);
		if (rc < 0) break;
		if (!rc) continue;
		if (*count == MAX_SOCKETS) { errno = E2BIG; break; }
		proofs[(*count)++] = (struct proof){ .fd = number, .inode = inode };
	}
	int error = errno;
	closedir(dir);
	return result ? fail(error) : 0;
}

/* INET_DIAG_SOCKOPT is a response-only extension (>8), automatically exported
 * by supporting kernels, not representable in req_v2.idiag_ext (see UAPI).
 * Use the UAPI bitfield layout, as ss does, rather than guessing byte masks.
 * Missing/duplicate/short/malformed attributes are never nontransparent proof. */
static int transparent_attr(const void *data, size_t length)
{
	int found = 0, transparent = 0;
	const unsigned char *at = data;
	while (length) {
		struct rtattr attr;
		if (length < sizeof(attr)) return fail(EPROTO);
		memcpy(&attr, at, sizeof(attr));
		if (attr.rta_len < sizeof(attr) || attr.rta_len > length ||
		    RTA_ALIGN(attr.rta_len) > length) return fail(EPROTO);
		if ((attr.rta_type & NLA_TYPE_MASK) == INET_DIAG_SOCKOPT) {
			struct inet_diag_sockopt options;
			if (found || attr.rta_type != INET_DIAG_SOCKOPT ||
			    attr.rta_len - sizeof(attr) < sizeof(options)) return fail(EPROTO);
			memcpy(&options, at + sizeof(attr), sizeof(options));
			transparent = options.transparent;
			found = 1;
		}
		length -= RTA_ALIGN(attr.rta_len);
		at += RTA_ALIGN(attr.rta_len);
	}
	return found ? transparent : fail(EOPNOTSUPP);
}

static int eligible(const struct inet_diag_msg *msg)
{
	return msg->idiag_state == TCP_ESTABLISHED_STATE && msg->idiag_inode &&
	       !msg->id.idiag_if &&
	       !(msg->id.idiag_cookie[0] == INET_DIAG_NOCOOKIE &&
	         msg->id.idiag_cookie[1] == INET_DIAG_NOCOOKIE) &&
	       (msg->idiag_family == AF_INET ||
	        (msg->idiag_family == AF_INET6 && mapped(msg->id.idiag_src) && mapped(msg->id.idiag_dst)));
}

static int same_row(const struct aether_tcp_row *a, const struct aether_tcp_row *b)
{
	return a->family == b->family && a->inode == b->inode &&
	       !memcmp(&a->id, &b->id, sizeof(a->id));
}

static int still_owned(const struct aether_tcp_row *row, const struct proof *proofs, size_t count)
{
	for (size_t i = 0; i < count; i++)
		if (proofs[i].fd == row->fd && proofs[i].inode == row->inode) return 1;
	return 0;
}

static int dump(int fd, int family, const struct proof *proofs, size_t count,
                struct aether_tcp_snapshot *out, int *saw_sockopt, int64_t deadline)
{
	struct { struct nlmsghdr h; struct inet_diag_req_v2 req; } request = {
		.h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct inet_diag_req_v2)),
		       .nlmsg_type = SOCK_DIAG_BY_FAMILY, .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP,
		       .nlmsg_seq = (unsigned)family },
		.req = { .sdiag_family = family, .sdiag_protocol = IPPROTO_TCP,
		         .idiag_states = 1U << TCP_ESTABLISHED_STATE }
	};
	struct sockaddr_nl kernel = { .nl_family = AF_NETLINK };
	size_t scanned = 0;
	request.req.id.idiag_cookie[0] = request.req.id.idiag_cookie[1] = INET_DIAG_NOCOOKIE;
	ssize_t sent = sendto(fd, &request, request.h.nlmsg_len, 0, (void *)&kernel, sizeof(kernel));
	if (sent < 0) return -1;
	if (sent != (ssize_t)request.h.nlmsg_len) return fail(EIO);
	for (;;) {
		/* Aligned storage: netlink headers/records must not use byte-array alignment. */
		union { struct nlmsghdr align; unsigned char data[65536]; } buffer;
		struct sockaddr_nl sender = {0};
		struct iovec iov = { buffer.data, sizeof(buffer.data) };
		struct msghdr hdr = { .msg_name = &sender, .msg_namelen = sizeof(sender),
		                     .msg_iov = &iov, .msg_iovlen = 1 };
		if (deadline) {
			int left = budget_left(deadline);
			struct pollfd p = { .fd = fd, .events = POLLIN };
			if (left < 0) return -1;
			int rc = poll(&p, 1, left);
			if (rc < 0 && errno == EINTR) continue;
			if (rc <= 0) return rc ? -1 : fail(ETIMEDOUT);
		}
		ssize_t n = recvmsg(fd, &hdr, deadline ? MSG_DONTWAIT : 0);
		if (n < 0)
			return -1;
		if (!n || hdr.msg_flags & (MSG_TRUNC | MSG_CTRUNC) ||
		    hdr.msg_namelen != sizeof(sender) || sender.nl_family != AF_NETLINK ||
		    sender.nl_pid || sender.nl_groups)
			return fail(EPROTO);
		int remaining = n;
		for (struct nlmsghdr *h = (void *)buffer.data; NLMSG_OK(h, remaining);
		     h = NLMSG_NEXT(h, remaining)) {
			if (deadline && budget_left(deadline) < 0) return -1;
			if (h->nlmsg_seq != (unsigned)family || h->nlmsg_flags & NLM_F_DUMP_INTR)
				return fail(EPROTO);
			if (h->nlmsg_type == NLMSG_DONE) {
				int error;
				if (NLMSG_PAYLOAD(h, 0) < sizeof(error)) return fail(EPROTO);
				memcpy(&error, NLMSG_DATA(h), sizeof(error));
				if (remaining != (int)NLMSG_ALIGN(h->nlmsg_len)) return fail(EPROTO);
				return error < 0 && error >= -4095 ? fail(-error) : error ? fail(EPROTO) : 0;
			}
			if (h->nlmsg_type == NLMSG_ERROR) {
				struct nlmsgerr error;
				if (NLMSG_PAYLOAD(h, 0) < sizeof(error)) return fail(EPROTO);
				memcpy(&error, NLMSG_DATA(h), sizeof(error));
				return fail(error.error < 0 && error.error >= -4095 ? -error.error : EPROTO);
			}
			if (h->nlmsg_type != SOCK_DIAG_BY_FAMILY ||
			    NLMSG_PAYLOAD(h, 0) < sizeof(struct inet_diag_msg))
				return fail(EPROTO);
			if (++scanned > MAX_SCANNED) return fail(E2BIG);
			const struct inet_diag_msg *msg = NLMSG_DATA(h);
			if (msg->idiag_family != family || msg->idiag_state != TCP_ESTABLISHED_STATE)
				return fail(EPROTO);
			int transparent = transparent_attr((const unsigned char *)msg + NLMSG_ALIGN(sizeof(*msg)),
			                                  NLMSG_PAYLOAD(h, 0) - NLMSG_ALIGN(sizeof(*msg)));
			if (transparent < 0) return -1;
			*saw_sockopt = 1;
			if (!transparent || !eligible(msg)) continue;
			for (size_t i = 0; i < count; i++) {
				if (msg->idiag_inode != proofs[i].inode) continue;
				/* Duplicate descriptors are one socket, not multiple candidates. */
				int seen = 0;
				for (size_t j = 0; j < out->count; j++)
					if (out->rows[j].family == family && out->rows[j].inode == msg->idiag_inode &&
					    !memcmp(&out->rows[j].id, &msg->id, sizeof(msg->id))) seen = 1;
				if (seen) break;
				if (out->count == MAX_SOCKETS) return fail(E2BIG);
				out->rows[out->count++] = (struct aether_tcp_row){
					.family = family, .inode = msg->idiag_inode, .fd = proofs[i].fd, .id = msg->id
				};
				break;
			}
		}
		if (remaining) return fail(EPROTO);
	}
}

static int observe(bool enabled, const struct aether_tcp_identity *id,
                   struct aether_tcp_snapshot *out, bool allow_empty)
{
	int proc = -1, pidfd = -1, netlink = -1, result = -1, error;
	struct proof *proofs = NULL;
	struct aether_tcp_snapshot again = {0};
	size_t count = 0;
	int saw_sockopt = 0;
	char path[64];
	if (!out) return fail(EINVAL);
	*out = (struct aether_tcp_snapshot){0};
	if (!enabled) return 0;
	if (!id || id->pid <= 0 || !id->start_ticks || !id->exe_ino || !id->net_ino)
		return fail(EINVAL);
#ifdef SYS_pidfd_open
	pidfd = syscall(SYS_pidfd_open, id->pid, 0);
#else
	return fail(ENOSYS);
#endif
	if (pidfd < 0) goto done;
	snprintf(path, sizeof(path), "/proc/%ld", (long)id->pid);
	proc = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (proc < 0 || identity_ok(proc, pidfd, id)) goto done;
	proofs = calloc(MAX_SOCKETS, sizeof(*proofs));
	out->rows = calloc(MAX_SOCKETS, sizeof(*out->rows));
	again.rows = calloc(MAX_SOCKETS, sizeof(*again.rows));
	if (!proofs || !out->rows || !again.rows) goto done;
	if (owned_fds(proc, proofs, &count, 0) || identity_ok(proc, pidfd, id)) goto done;
	netlink = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_SOCK_DIAG);
	if (netlink < 0) goto done;
	struct timeval timeout = { .tv_sec = 3 };
	struct sockaddr_nl local = { .nl_family = AF_NETLINK };
	if (setsockopt(netlink, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
	    setsockopt(netlink, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) ||
	    bind(netlink, (void *)&local, sizeof(local)) ||
	    dump(netlink, AF_INET, proofs, count, out, &saw_sockopt, 0) ||
	    dump(netlink, AF_INET6, proofs, count, out, &saw_sockopt, 0)) goto done;
	/* A captured session already proved SOCKOPT support; an empty recheck
	 * can then mean all candidates are gone. Nonempty missing attrs still fail. */
	if (!saw_sockopt && !allow_empty) { errno = EOPNOTSUPP; goto done; }
	if (identity_ok(proc, pidfd, id) || owned_fds(proc, proofs, &count, 0)) goto done;
	for (size_t i = 0; i < out->count; i++)
		if (!still_owned(&out->rows[i], proofs, count)) { errno = ESTALE; goto done; }
	saw_sockopt = 0;
	if (dump(netlink, AF_INET, proofs, count, &again, &saw_sockopt, 0) ||
	    dump(netlink, AF_INET6, proofs, count, &again, &saw_sockopt, 0)) goto done;
	if (!saw_sockopt && !allow_empty) { errno = EOPNOTSUPP; goto done; }
	if (out->count != again.count) { errno = ESTALE; goto done; }
	for (size_t i = 0; i < out->count; i++) {
		int found = 0;
		for (size_t j = 0; j < again.count; j++)
			if (same_row(&out->rows[i], &again.rows[j])) found = 1;
		if (!found) { errno = ESTALE; goto done; }
	}
	if (owned_fds(proc, proofs, &count, 0) || identity_ok(proc, pidfd, id)) goto done;
	for (size_t i = 0; i < out->count; i++)
		if (!still_owned(&out->rows[i], proofs, count)) { errno = ESTALE; goto done; }
	result = 0;
done:
	error = errno;
	free(again.rows);
	if (netlink >= 0) close(netlink);
	if (proc >= 0) close(proc);
	if (pidfd >= 0) close(pidfd);
	free(proofs);
	if (result) { free(out->rows); *out = (struct aether_tcp_snapshot){0}; }
	errno = error;
	return result;
}

int aether_tcp_observe(bool enabled, const struct aether_tcp_identity *id,
                       struct aether_tcp_snapshot *out)
{
	return observe(enabled, id, out, false);
}

struct aether_tcp_session {
	struct aether_tcp_identity identity;
	struct aether_tcp_snapshot captured;
	int proc, pidfd;
	bool consumed;
};

void aether_tcp_session_free(struct aether_tcp_session *session)
{
	if (!session) return;
	if (session->proc >= 0) close(session->proc);
	if (session->pidfd >= 0) close(session->pidfd);
	free(session->captured.rows);
	free(session);
}

int aether_tcp_capture(bool enabled, const struct aether_tcp_identity *id,
                       struct aether_tcp_session **out)
{
	if (!out) return fail(EINVAL);
	*out = NULL;
	if (!enabled) return 0;
	if (!id || id->pid <= 0 || !id->start_ticks || !id->exe_ino || !id->net_ino)
		return fail(EINVAL);
	struct aether_tcp_session *s = calloc(1, sizeof(*s));
	if (!s) return -1;
	s->proc = s->pidfd = -1;
	s->identity = *id;
#ifdef SYS_pidfd_open
	s->pidfd = syscall(SYS_pidfd_open, id->pid, 0);
#else
	errno = ENOSYS;
#endif
	char path[64];
	snprintf(path, sizeof(path), "/proc/%ld", (long)id->pid);
	if (s->pidfd >= 0) s->proc = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (s->pidfd < 0 || s->proc < 0 || identity_ok(s->proc, s->pidfd, id) ||
	    observe(true, id, &s->captured, false) || identity_ok(s->proc, s->pidfd, id)) {
		int error = errno;
		aether_tcp_session_free(s);
		return fail(error);
	}
	*out = s;
	return 0;
}

struct aether_tcp_owner {
	struct aether_tcp_identity identity;
	int proc, pidfd;
};

void aether_tcp_owner_free(struct aether_tcp_owner *owner)
{
	if (!owner) return;
	if (owner->proc >= 0) close(owner->proc);
	if (owner->pidfd >= 0) close(owner->pidfd);
	free(owner);
}

/* Pin before the exec/readiness wait; never rediscover an identity at reload. */
int aether_tcp_owner_open(pid_t child, const char *binary, struct aether_tcp_owner **out)
{
	if (!out) return fail(EINVAL);
	*out = NULL;
	if (child <= 0 || !binary || binary[0] != '/') return fail(EINVAL);
	struct aether_tcp_owner *owner = calloc(1, sizeof(*owner));
	if (!owner) return -1;
	owner->proc = owner->pidfd = -1;
#ifdef SYS_pidfd_open
	owner->pidfd = syscall(SYS_pidfd_open, child, 0);
#else
	errno = ENOSYS;
#endif
	char path[64], buf[4096];
	struct stat exe, net, self;
	uint64_t after;
	snprintf(path, sizeof(path), "/proc/%ld", (long)child);
	if (owner->pidfd >= 0) owner->proc = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (owner->pidfd < 0 || owner->proc < 0) goto failed;
	struct pollfd p = { .fd = owner->pidfd, .events = POLLIN };
	if (poll(&p, 1, 0) != 0) { errno = ESTALE; goto failed; }
	if (start_ticks(owner->proc, &owner->identity.start_ticks)) goto failed;
	int fd = openat(owner->proc, "stat", O_RDONLY | O_CLOEXEC);
	if (fd < 0) goto failed;
	ssize_t n = read(fd, buf, sizeof(buf) - 1);
	int error = errno;
	close(fd);
	if (n < 0) { errno = error; goto failed; }
	if (!n || n == (ssize_t)sizeof(buf) - 1) { errno = EPROTO; goto failed; }
	buf[n] = 0;
	char *tail = strrchr(buf, ')'), state;
	long parent;
	if (!tail || sscanf(tail + 1, " %c %ld", &state, &parent) != 2 || parent != (long)getpid()) {
		errno = EPERM; goto failed;
	}
	if (stat(binary, &exe) || fstatat(owner->proc, "ns/net", &net, 0) ||
	    stat("/proc/self/ns/net", &self) || start_ticks(owner->proc, &after)) goto failed;
	if (!S_ISREG(exe.st_mode) || net.st_dev != self.st_dev || net.st_ino != self.st_ino ||
	    after != owner->identity.start_ticks || poll(&p, 1, 0) != 0) {
		errno = ESTALE; goto failed;
	}
	owner->identity.pid = child;
	owner->identity.exe_dev = exe.st_dev;
	owner->identity.exe_ino = exe.st_ino;
	owner->identity.net_dev = net.st_dev;
	owner->identity.net_ino = net.st_ino;
	*out = owner;
	return 0;
failed:
	{
		int saved = errno;
		aether_tcp_owner_free(owner);
		return fail(saved);
	}
}

int aether_tcp_owner_capture(struct aether_tcp_owner *owner, struct aether_tcp_session **out)
{
	if (!out) return fail(EINVAL);
	*out = NULL;
	if (!owner) return fail(ESTALE);
	if (identity_ok(owner->proc, owner->pidfd, &owner->identity)) return -1;
	if (aether_tcp_capture(true, &owner->identity, out)) return -1;
	if (identity_ok(owner->proc, owner->pidfd, &owner->identity)) {
		int error = errno;
		aether_tcp_session_free(*out);
		*out = NULL;
		return fail(error);
	}
	return 0;
}

size_t aether_tcp_candidate_count(const struct aether_tcp_session *s)
{
	return s ? s->captured.count : 0;
}

int aether_tcp_candidate(const struct aether_tcp_session *s, size_t index,
                         struct aether_tcp_row *out)
{
	if (!s || !out || index >= s->captured.count) return fail(EINVAL);
	*out = s->captured.rows[index];
	return 0;
}

static enum aether_tcp_item_state error_state(int error)
{
	if (error == ENOENT || error == ESRCH) return AETHER_TCP_GONE;
	if (error == EOPNOTSUPP || error == ENOSYS || error == EPROTONOSUPPORT || error == EAFNOSUPPORT)
		return AETHER_TCP_UNSUPPORTED;
	return AETHER_TCP_FAILED;
}

static int selection_ok(const struct aether_tcp_session *s, const size_t *indices, size_t count)
{
	if (!s || s->consumed || count > s->captured.count || (count && !indices))
		return fail(EINVAL);
	for (size_t i = 0; i < count; i++) {
		if (indices[i] >= s->captured.count) return fail(EINVAL);
		for (size_t j = 0; j < i; j++)
			if (indices[i] == indices[j]) return fail(EINVAL);
	}
	return 0;
}

/* ACK parser kept independent for malformed/unsupported/gone unit fixtures. */
static int ack_error(const void *data, size_t size, const struct nlmsghdr *request, bool *valid)
{
	*valid = false;
	struct nlmsghdr h;
	struct nlmsgerr ack;
	if (size < NLMSG_LENGTH(sizeof(ack))) return fail(EPROTO);
	memcpy(&h, data, sizeof(h));
	if (h.nlmsg_len < NLMSG_LENGTH(sizeof(ack)) || h.nlmsg_len > size || NLMSG_ALIGN(h.nlmsg_len) != size ||
	    h.nlmsg_type != NLMSG_ERROR || h.nlmsg_seq != request->nlmsg_seq ||
	    h.nlmsg_flags & NLM_F_DUMP_INTR) return fail(EPROTO);
	memcpy(&ack, (const unsigned char *)data + NLMSG_HDRLEN, sizeof(ack));
	if (ack.msg.nlmsg_type != request->nlmsg_type || ack.msg.nlmsg_seq != request->nlmsg_seq ||
	    ack.msg.nlmsg_len != request->nlmsg_len || ack.error > 0 || ack.error < -4095)
		return fail(EPROTO);
	*valid = true;
	return ack.error ? fail(-ack.error) : 0;
}

static struct nlmsghdr destroy_header(size_t index)
{
	return (struct nlmsghdr){
		.nlmsg_len = NLMSG_LENGTH(sizeof(struct inet_diag_req_v2)),
		.nlmsg_type = SOCK_DESTROY, .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK,
		.nlmsg_seq = (uint32_t)index + 1
	};
}

/* Reuse the enumeration, but re-read this fd immediately before sending. */
static int owner_row_ok(int proc, const struct aether_tcp_row *row,
                        const struct proof *proofs, size_t count)
{
	char path[64], link[256];
	uint32_t inode;
	if (!still_owned(row, proofs, count)) return fail(ESTALE);
	snprintf(path, sizeof(path), "fd/%d", row->fd);
	ssize_t n = readlinkat(proc, path, link, sizeof(link) - 1);
	if (n < 0) return errno == ENOENT ? fail(ESTALE) : -1;
	if (n == (ssize_t)sizeof(link) - 1) return fail(EOVERFLOW);
	link[n] = 0;
	return link_inode(link, &inode) == 1 && inode == row->inode ? 0 : fail(ESTALE);
}

/* One datagram can contain several ACKs; one batch can span many datagrams.
 * A bad/duplicate/foreign ACK never confirms a pending request. */
static int batch_acks(void *data, int length, struct aether_tcp_item_result *items,
                       size_t count, size_t *pending)
{
	int remaining = length;
	for (struct nlmsghdr *h = data; NLMSG_OK(h, remaining); h = NLMSG_NEXT(h, remaining)) {
		if (!h->nlmsg_seq || h->nlmsg_seq > count) return fail(EPROTO);
		size_t i = h->nlmsg_seq - 1;
		if (!items[i].sent || items[i].acked) return fail(EPROTO);
		struct nlmsghdr request = destroy_header(i);
		bool valid;
		int rc = ack_error(h, NLMSG_ALIGN(h->nlmsg_len), &request, &valid);
		if (!valid) return -1;
		items[i].acked = true;
		items[i].error = rc ? errno : 0;
		items[i].state = rc ? error_state(errno) : AETHER_TCP_DESTROYED;
		(*pending)--;
	}
	return remaining ? fail(EPROTO) : 0;
}

static int collect_acks(int fd, struct aether_tcp_item_result *items, size_t count,
                         size_t pending, int64_t deadline)
{
	while (pending) {
		int left = budget_left(deadline);
		if (left < 0) return -1;
		struct pollfd p = { .fd = fd, .events = POLLIN };
		/* Short waits, but a single deadline across all fragments/interrupts. */
		int rc = poll(&p, 1, left < 100 ? left : 100);
		if (rc < 0) { if (errno == EINTR) continue; return -1; }
		if (!rc) continue;
		union { struct nlmsghdr align; unsigned char data[65536]; } buffer;
		struct sockaddr_nl sender = {0};
		struct iovec iov = { buffer.data, sizeof(buffer.data) };
		struct msghdr hdr = { .msg_name = &sender, .msg_namelen = sizeof(sender),
		                     .msg_iov = &iov, .msg_iovlen = 1 };
		ssize_t n = recvmsg(fd, &hdr, MSG_DONTWAIT);
		if (n < 0) {
			if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
			return -1;
		}
		if (!n || hdr.msg_flags & (MSG_TRUNC | MSG_CTRUNC) ||
		    hdr.msg_namelen != sizeof(sender) || sender.nl_family != AF_NETLINK ||
		    sender.nl_pid || sender.nl_groups) return fail(EPROTO);
		if (batch_acks(buffer.data, n, items, count, &pending)) return -1;
	}
	return 0;
}

static int batch_failure(struct aether_tcp_commit_result *out, int error, bool unsupported)
{
	out->error = error;
	out->state = out->destroyed || out->uncertain ? AETHER_TCP_PARTIAL :
	             unsupported ? AETHER_TCP_BATCH_UNSUPPORTED : AETHER_TCP_BATCH_FAILED;
	return fail(error);
}

static int finish_batch(struct aether_tcp_item_result *items, size_t count,
                         struct aether_tcp_commit_result *out, int error)
{
	for (size_t i = 0; i < count; i++) {
		if (items[i].sent && !items[i].acked) {
			out->uncertain++;
			items[i].state = AETHER_TCP_FAILED;
			items[i].error = error ? error : ETIMEDOUT;
		}
		if (items[i].state == AETHER_TCP_DESTROYED) out->destroyed++;
		else if (items[i].state == AETHER_TCP_GONE) out->gone++;
		else if (!error) error = items[i].error ? items[i].error : EIO;
	}
	return error ? batch_failure(out, error, error_state(error) == AETHER_TCP_UNSUPPORTED) : 0;
}

int aether_tcp_commit(bool enabled, struct aether_tcp_session *s,
                      const size_t *indices, size_t count,
                      struct aether_tcp_item_result *items,
                      struct aether_tcp_commit_result *out)
{
	if (!out) return fail(EINVAL);
	*out = (struct aether_tcp_commit_result){ .state = AETHER_TCP_DISABLED };
	if (!enabled) return 0;
	if (selection_ok(s, indices, count) || (count && !items))
		return batch_failure(out, EINVAL, false);
	for (size_t i = 0; i < count; i++) items[i] = (struct aether_tcp_item_result){0};
	s->consumed = true;
	out->state = AETHER_TCP_COMPLETE;
	if (!count) return 0;
	int64_t started = monotonic_ms();
	if (started < 0) return batch_failure(out, errno, false);
	int64_t deadline = started + COMMIT_BUDGET_MS;
	struct aether_tcp_snapshot snapshot = {0}, again = {0};
	struct proof *proofs = calloc(MAX_SOCKETS, sizeof(*proofs));
	snapshot.rows = calloc(MAX_SOCKETS, sizeof(*snapshot.rows));
	again.rows = calloc(MAX_SOCKETS, sizeof(*again.rows));
	int fd = -1, error = 0, saw_sockopt = 0;
	size_t owners = 0, pending = 0;
	if (!proofs || !snapshot.rows || !again.rows) { error = ENOMEM; goto done; }
	if (identity_ok(s->proc, s->pidfd, &s->identity) ||
	    owned_fds(s->proc, proofs, &owners, deadline) || budget_left(deadline) < 0) {
		error = errno; goto done;
	}
	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_SOCK_DIAG);
	struct sockaddr_nl local = { .nl_family = AF_NETLINK }, kernel = { .nl_family = AF_NETLINK };
	if (fd < 0 || bind(fd, (void *)&local, sizeof(local))) { error = errno; goto done; }
	/* Two complete diag snapshots, but only one proc fd enumeration. */
	if (dump(fd, AF_INET, proofs, owners, &snapshot, &saw_sockopt, deadline) ||
	    dump(fd, AF_INET6, proofs, owners, &snapshot, &saw_sockopt, deadline) ||
	    dump(fd, AF_INET, proofs, owners, &again, &saw_sockopt, deadline) ||
	    dump(fd, AF_INET6, proofs, owners, &again, &saw_sockopt, deadline) ||
	    identity_ok(s->proc, s->pidfd, &s->identity)) { error = errno; goto done; }
	if (snapshot.count != again.count) { error = ESTALE; goto done; }
	for (size_t j = 0; j < snapshot.count; j++) {
		if (budget_left(deadline) < 0) { error = errno; goto done; }
		bool found = false;
		for (size_t k = 0; k < again.count; k++)
			if (same_row(&snapshot.rows[j], &again.rows[k])) found = true;
		if (!found) { error = ESTALE; goto done; }
	}
	/* Validate all selected live rows before the first destructive request. */
	for (size_t i = 0; i < count; i++) {
		if (budget_left(deadline) < 0) { error = errno; goto done; }
		const struct aether_tcp_row *row = &s->captured.rows[indices[i]];
		items[i].state = AETHER_TCP_GONE;
		for (size_t j = 0; j < snapshot.count; j++) {
			if (!same_row(row, &snapshot.rows[j])) continue;
			items[i].state = AETHER_TCP_NOT_ATTEMPTED;
			int rc = row->fd != snapshot.rows[j].fd ? fail(ESTALE) :
			         owner_row_ok(s->proc, row, proofs, owners);
			if (rc) {
				items[i].error = error = errno;
				goto done;
			}
		}
	}
	for (size_t i = 0; i < count; i++) {
		if (items[i].state == AETHER_TCP_GONE) continue;
		const struct aether_tcp_row *row = &s->captured.rows[indices[i]];
		if (budget_left(deadline) < 0 || owner_row_ok(s->proc, row, proofs, owners) ||
		    identity_ok(s->proc, s->pidfd, &s->identity)) {
			error = items[i].error = errno;
			break;
		}
		struct { struct nlmsghdr h; struct inet_diag_req_v2 req; } request = {
			.h = destroy_header(i),
			.req = { .sdiag_family = row->family, .sdiag_protocol = IPPROTO_TCP,
			         .idiag_states = 1U << TCP_ESTABLISHED_STATE, .id = row->id }
		};
		ssize_t n = sendto(fd, &request, request.h.nlmsg_len, MSG_DONTWAIT,
		                   (void *)&kernel, sizeof(kernel));
		items[i].sent = n > 0;
		if (items[i].sent) pending++;
		if (n != (ssize_t)request.h.nlmsg_len) {
			error = items[i].error = n < 0 ? errno : EIO;
			if (items[i].sent) items[i].state = AETHER_TCP_FAILED;
			break;
		}
		if (pending == COMMIT_ACK_WINDOW) {
			/* Keep global sequence numbers and the original deadline across windows. */
			if (collect_acks(fd, items, count, pending, deadline)) {
				error = errno;
				goto done; /* A failed drain is terminal: no second receive or resend. */
			}
			pending = 0;
		}
	}
	/* Even after a send/identity failure, account for every earlier send. */
	if (collect_acks(fd, items, count, pending, deadline) && !error) error = errno;
done:
	free(proofs);
	free(snapshot.rows);
	free(again.rows);
	if (fd >= 0) close(fd);
	return finish_batch(items, count, out, error);
}
