/* SPDX-License-Identifier: GPL-3.0-or-later */
#ifndef AETHER_TCP_OBSERVE_H
#define AETHER_TCP_OBSERVE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <linux/inet_diag.h>

/* Supplied by the trusted process launcher, NOT discovered by PID/name here.
 * start_ticks is field 22 of /proc/PID/stat. Namespace/exe identities are stat(2).
 * This API does not establish that the supplied process is managed Xray. */
struct aether_tcp_identity {
	pid_t pid;
	uint64_t start_ticks;
	dev_t exe_dev, net_dev;
	ino_t exe_ino, net_ino;
};

struct aether_tcp_row {
	uint8_t family;
	uint32_t inode;
	/* Observed remote fd number only: never opened, copied or borrowed. */
	int fd;
	/* Original, unmodified kernel sockid, including ifindex and both cookies. */
	struct inet_diag_sockid id;
};

struct aether_tcp_snapshot {
	struct aether_tcp_row *rows;
	size_t count;
};

/* Read only: proc fd readlink + inet_diag SOCKOPT, no target socket access.
 * No setns, SOCK_DESTROY, process signals or network packets.
 * Disabled: return empty without inspecting identity, /proc or sockets.
 * Enabled: 0 = complete snapshot; -1 = errno, empty snapshot (never partial).
 * ENOSYS/EOPNOTSUPP/EPERM are failures, not proof of kernel destroy support.
 * Caller must pass an empty output and free(out->rows) after success.
 * Results are evidence, NOT authorization to close: revalidate at close time.
 * Returns ALL managed transparent IPv4/mapped IPv6 sockets, not policy targets.
 * Native IPv6 and bound-interface sockets are skipped. The caller must prove
 * policy selection separately (e.g. lab A filter must not exclude B ownership).
 * Missing INET_DIAG_SOCKOPT (including entirely empty dumps): EOPNOTSUPP.
 * Two complete dumps must agree on family/inode/full sockid; fd ownership is
 * read before, between and after, identity before and after. Races: ESTALE.
 */
int aether_tcp_observe(bool enabled, const struct aether_tcp_identity *identity,
                       struct aether_tcp_snapshot *out);

/* Opaque, single-use capture. Only indices into its private snapshot can be
 * selected by the trusted policy layer (old allowed, new denied). No caller
 * supplied PID/sockid/tuple is accepted by commit. Not thread-safe; serialize
 * capture/selection/commit/free and retain launcher identity independently. */
struct aether_tcp_session;
/* Launcher-only identity pin. Must be a direct child at spawn; expected_binary
 * is the supervised argv[0]. Allows the shell -> Xray exec gap, but capture
 * later requires that exact executable. Does NOT enumerate sockets, even off. */
struct aether_tcp_owner;
int aether_tcp_owner_open(pid_t child, const char *expected_binary, struct aether_tcp_owner **out);
int aether_tcp_owner_capture(struct aether_tcp_owner *owner, struct aether_tcp_session **out);
void aether_tcp_owner_free(struct aether_tcp_owner *owner);
enum aether_tcp_item_state {
	AETHER_TCP_NOT_ATTEMPTED,
	AETHER_TCP_DESTROYED, /* kernel success ACK, not an application RST oracle */
	AETHER_TCP_GONE,      /* no longer an eligible owned flow, or kernel ENOENT */
	AETHER_TCP_UNSUPPORTED,
	AETHER_TCP_FAILED
};
enum aether_tcp_batch_state {
	AETHER_TCP_DISABLED,
	AETHER_TCP_COMPLETE, /* all selections destroyed or gone; inspect counts */
	AETHER_TCP_BATCH_UNSUPPORTED,
	AETHER_TCP_BATCH_FAILED,
	AETHER_TCP_PARTIAL /* failure after success ACK or an unacknowledged send */
};
struct aether_tcp_item_result {
	enum aether_tcp_item_state state;
	int error;
	bool sent; /* ACK/receive failure after send may have unknown side effects */
	bool acked; /* structurally validated positive OR negative kernel ACK */
};
struct aether_tcp_commit_result {
	enum aether_tcp_batch_state state;
	size_t destroyed, gone, uncertain; /* sent without a validated ACK */
	int error; /* first failure, including validation/preflight */
};

/* Disabled capture does not inspect identity or allocate/open/enumerate. */
int aether_tcp_capture(bool enabled, const struct aether_tcp_identity *identity,
                       struct aether_tcp_session **out);
size_t aether_tcp_candidate_count(const struct aether_tcp_session *session);
/* Return a COPY for policy inspection; modifying it cannot alter capture. */
int aether_tcp_candidate(const struct aether_tcp_session *session, size_t index,
                         struct aether_tcp_row *out);
void aether_tcp_session_free(struct aether_tcp_session *session);
/* Disabled: does not dereference session/indices/items, no syscalls. Enabled:
 * items has count entries, result required. 0 means COMPLETE or DISABLED only;
 * -1 means unsupported/failed/partial with errno and structured details.
 * Validate all indices/duplicates before sending; session is consumed on valid
 * enabled submission, including failure. One full preflight (two diag dumps,
 * one fd enumeration), then per-send fd/inode and identity checks. Requests
 * share one nonblocking netlink session; ACKs are correlated by sequence across
 * datagrams. No retries/fallback; a send/identity failure stops further sends,
 * but earlier ACKs are still collected. The 1500ms total budget includes
 * preflight and ACK collection; sent without valid ACK counts as uncertain.
 * Kernel cookies prevent replacement targeting, not atomic policy or ownership
 * changes. No rollback of already ACKed destruction possible.
 */
int aether_tcp_commit(bool enabled, struct aether_tcp_session *session,
                      const size_t *indices, size_t count,
                      struct aether_tcp_item_result *items,
                      struct aether_tcp_commit_result *result);
#endif
