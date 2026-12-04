/* SPDX-License-Identifier: GPL-3.0-or-later
 * LAB-ONLY session adapter, never installed. No PID/host/tuple destroy CLI.
 * The existing isolated controller supplies its own Xray launch identity via
 * an inherited private FIFO, checks the captured rows against its oracle, then
 * submits indices on stdin. EOF/ABORT does not destroy anything.
 * cc -std=c11 -Wall -Wextra -Werror -O2 tests/offline/tcp_observe_harness.c \
 *   aether-proxy/src/native/tcp-observe.c -o /tmp/tcp-observe-harness
 * TCP_OBSERVE_HARNESS=/tmp/tcp-observe-harness XRAY=/path/to/stock/xray \
 *   python3 tests/offline/t128_stock_netns.py
 */
#define _GNU_SOURCE
#include "../../aether-proxy/src/native/tcp-observe.h"
#include <arpa/inet.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int number(const char *text, uint64_t *out)
{
	char *end;
	if (*text < '0' || *text > '9') return -1;
	errno = 0;
	*out = strtoull(text, &end, 10);
	return errno || *end ? -1 : 0;
}

static void hex(const void *data, size_t size)
{
	const unsigned char *p = data;
	for (size_t i = 0; i < size; i++) printf("%02x", p[i]);
}

static int rows(struct aether_tcp_session *session)
{
	printf("{\"rows\":[");
	for (size_t i = 0; i < aether_tcp_candidate_count(session); i++) {
		struct aether_tcp_row row;
		if (aether_tcp_candidate(session, i, &row)) return -1;
		char local[INET6_ADDRSTRLEN], peer[INET6_ADDRSTRLEN];
		if (!inet_ntop(row.family, row.id.idiag_src, local, sizeof(local)) ||
		    !inet_ntop(row.family, row.id.idiag_dst, peer, sizeof(peer))) return -1;
		printf("%s{\"index\":%zu,\"family\":%u,\"inode\":%" PRIu32 ",\"fd\":%d,"
		       "\"local\":[\"%s\",%u],\"peer\":[\"%s\",%u],\"cookie\":\"",
		       i ? "," : "", i, (unsigned)row.family, row.inode, row.fd,
		       local, (unsigned)ntohs(row.id.idiag_sport), peer, (unsigned)ntohs(row.id.idiag_dport));
		hex(row.id.idiag_cookie, sizeof(row.id.idiag_cookie));
		printf("\",\"sockid\":\"");
		hex(&row.id, sizeof(row.id));
		printf("\"}");
	}
	printf("]}\n");
	return fflush(stdout) ? -1 : 0;
}

static const char *item_name(enum aether_tcp_item_state state)
{
	switch (state) {
	case AETHER_TCP_NOT_ATTEMPTED: return "not_attempted";
	case AETHER_TCP_DESTROYED: return "destroyed";
	case AETHER_TCP_GONE: return "gone";
	case AETHER_TCP_UNSUPPORTED: return "unsupported";
	case AETHER_TCP_FAILED: return "failed";
	}
	return "invalid";
}

static const char *batch_name(enum aether_tcp_batch_state state)
{
	switch (state) {
	case AETHER_TCP_DISABLED: return "disabled";
	case AETHER_TCP_COMPLETE: return "complete";
	case AETHER_TCP_BATCH_UNSUPPORTED: return "unsupported";
	case AETHER_TCP_BATCH_FAILED: return "failed";
	case AETHER_TCP_PARTIAL: return "partial";
	}
	return "invalid";
}

int main(int argc, char **argv)
{
	uint64_t descriptor;
	struct stat st;
	if (argc != 3 || strcmp(argv[1], "--lab") || number(argv[2], &descriptor) ||
	    descriptor <= 2 || descriptor > INT_MAX || fstat(descriptor, &st) || !S_ISFIFO(st.st_mode))
		return 2;
	FILE *proof = fdopen(descriptor, "r");
	if (!proof) return 2;
	uint64_t v[6];
	int fields = fscanf(proof, "%" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64,
	                    &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]);
	int tail = fgetc(proof);
	int read_error = ferror(proof);
	fclose(proof);
	if (fields != 6 || tail != EOF || read_error || !v[0] || v[0] > INT_MAX) return 2;
	struct aether_tcp_identity identity = { .pid = v[0], .start_ticks = v[1],
		.exe_dev = v[2], .exe_ino = v[3], .net_dev = v[4], .net_ino = v[5] };
	if ((uint64_t)identity.exe_dev != v[2] || (uint64_t)identity.exe_ino != v[3] ||
	    (uint64_t)identity.net_dev != v[4] || (uint64_t)identity.net_ino != v[5]) return 2;
	struct aether_tcp_session *session = NULL;
	if (aether_tcp_capture(true, &identity, &session)) {
		printf("{\"capture_error\":%d}\n", errno);
		return 1;
	}
	int status = 1;
	if (rows(session)) goto done;
	char command[4096];
	if (!fgets(command, sizeof(command), stdin) || !strcmp(command, "ABORT\n")) {
		status = 0;
		goto done;
	}
	/* This laboratory has 3 selections; bound the private protocol, no raw IDs. */
	size_t indices[32], count;
	struct aether_tcp_item_result items[32];
	if (strncmp(command, "COMMIT ", 7) || !strchr(command, '\n')) goto done;
	char *save, *token = strtok_r(command + 7, " \n", &save);
	uint64_t value;
	if (!token || number(token, &value) || value > 32) goto done;
	count = value;
	for (size_t i = 0; i < count; i++) {
		token = strtok_r(NULL, " \n", &save);
		if (!token || number(token, &value) || value >= aether_tcp_candidate_count(session)) goto done;
		indices[i] = value;
	}
	if (strtok_r(NULL, " \n", &save)) goto done;
	memset(items, 0, sizeof(items));
	struct aether_tcp_commit_result result;
	status = aether_tcp_commit(true, session, indices, count, items, &result) ? 1 : 0;
	printf("{\"state\":\"%s\",\"destroyed\":%zu,\"gone\":%zu,\"uncertain\":%zu,\"error\":%d,\"items\":[",
	       batch_name(result.state), result.destroyed, result.gone, result.uncertain, result.error);
	for (size_t i = 0; i < count; i++)
		printf("%s{\"index\":%zu,\"state\":\"%s\",\"error\":%d,\"sent\":%s,\"acked\":%s}",
		       i ? "," : "", indices[i], item_name(items[i].state), items[i].error,
		       items[i].sent ? "true" : "false", items[i].acked ? "true" : "false");
	printf("]}\n");
	if (fflush(stdout)) status = 1;
done:
	aether_tcp_session_free(session);
	return status;
}
