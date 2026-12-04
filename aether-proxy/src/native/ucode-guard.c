#include <errno.h>
#include <arpa/inet.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <ucode/lib.h>
#include <ucode/module.h>

#include "fd-guard.h"
#include "tcp-observe.h"

static uc_value_t *guard(uc_vm_t *vm, size_t nargs)
{
	struct aether_fd_result result;
	uc_value_t *reply;

	if (nargs) {
		uc_vm_raise_exception(vm, EXCEPTION_TYPE, "guard takes no arguments");
		return NULL;
	}
	if (aether_fd_guard("/usr/share/rpcd/ucode/aetherproxy.uc",
	                    "/usr/share/ucode/aetherproxy/", &result) < 0) {
		int error = errno;
		uc_vm_raise_exception(vm, EXCEPTION_RUNTIME,
		                      "aether-proxy rpcd guard: %s (errno=%d)",
		                      strerror(error), error);
		return NULL;
	}
	reply = ucv_object_new(vm);
	ucv_object_add(reply, "matched", ucv_uint64_new(result.matched));
	ucv_object_add(reply, "changed", ucv_uint64_new(result.changed));
	return reply;
}

/* One supervised Xray and one serialized reload transaction per daemon VM.
 * Bounded private state; tokens cannot supply or modify a captured sockid.
 * Supervisor forgets on exit; policy releases on every transaction outcome. */
static struct aether_tcp_owner *tcp_owner;
static struct aether_tcp_session *tcp_session;
static uint64_t tcp_serial, owner_token, session_token;

static const char *tcp_error_state(int error)
{
	if (error == ESTALE) return "identity_mismatch";
	if (error == ENOSYS || error == EOPNOTSUPP || error == EAFNOSUPPORT || error == EPROTONOSUPPORT)
		return "unsupported";
	return "failed";
}

static uc_value_t *tcp_error(uc_vm_t *vm, int error)
{
	uc_value_t *out = ucv_object_new(vm);
	ucv_object_add(out, "ok", ucv_boolean_new(false));
	ucv_object_add(out, "state", ucv_string_new(tcp_error_state(error)));
	ucv_object_add(out, "error", ucv_int64_new(error));
	ucv_object_add(out, "detail", ucv_string_new(strerror(error)));
	return out;
}

static bool token_is(uc_value_t *value, uint64_t expected)
{
	return expected && ucv_type(value) == UC_INTEGER && ucv_int64_get(value) > 0 &&
	       ucv_uint64_get(value) == expected;
}

static void tcp_drop_session(void)
{
	aether_tcp_session_free(tcp_session);
	tcp_session = NULL;
	session_token = 0;
}

static uc_value_t *tcp_track(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *pid = uc_fn_arg(0), *binary = uc_fn_arg(1);
	if (nargs != 2 || ucv_type(pid) != UC_INTEGER || ucv_int64_get(pid) <= 0 ||
	    ucv_uint64_get(pid) > INT_MAX || ucv_type(binary) != UC_STRING)
		return tcp_error(vm, EINVAL);
	if (tcp_serial == INT64_MAX) return tcp_error(vm, EOVERFLOW);
	/* Invalidate the old generation even when the new pin fails. */
	tcp_drop_session();
	aether_tcp_owner_free(tcp_owner);
	tcp_owner = NULL;
	owner_token = 0;
	if (aether_tcp_owner_open(ucv_int64_get(pid), ucv_string_get(binary), &tcp_owner))
		return tcp_error(vm, errno);
	owner_token = ++tcp_serial;
	uc_value_t *out = ucv_object_new(vm);
	ucv_object_add(out, "ok", ucv_boolean_new(true));
	ucv_object_add(out, "token", ucv_uint64_new(owner_token));
	return out;
}

static uc_value_t *tcp_forget(uc_vm_t *vm, size_t nargs)
{
	(void)vm;
	if (nargs != 1 || !token_is(uc_fn_arg(0), owner_token)) return ucv_boolean_new(false);
	tcp_drop_session();
	aether_tcp_owner_free(tcp_owner);
	tcp_owner = NULL;
	owner_token = 0;
	return ucv_boolean_new(true);
}

static void tcp_timing(uc_value_t *out, const char *step, const struct timespec *start)
{
	struct timespec end;
	if (clock_gettime(CLOCK_MONOTONIC, &end)) return;
	int64_t ms = (int64_t)(end.tv_sec - start->tv_sec) * 1000 +
	             (end.tv_nsec - start->tv_nsec) / 1000000;
	char detail[256];
	uc_value_t *previous = ucv_object_get(out, "detail", NULL);
	snprintf(detail, sizeof(detail), "%s=%lldms%s%s", step, (long long)ms,
	         previous ? "; " : "", previous ? ucv_string_get(previous) : "");
	ucv_object_add(out, "detail", ucv_string_new(detail));
}

static uc_value_t *tcp_capture(uc_vm_t *vm, size_t nargs)
{
	if (nargs != 1 || !token_is(uc_fn_arg(0), owner_token)) return tcp_error(vm, ESTALE);
	if (tcp_session) return tcp_error(vm, EBUSY);
	if (tcp_serial == INT64_MAX) return tcp_error(vm, EOVERFLOW);
	struct timespec start = {0};
	bool timed = clock_gettime(CLOCK_MONOTONIC, &start) == 0;
	if (aether_tcp_owner_capture(tcp_owner, &tcp_session)) {
		uc_value_t *error = tcp_error(vm, errno);
		if (timed) tcp_timing(error, "tcp_capture", &start);
		return error;
	}
	session_token = ++tcp_serial;
	uc_value_t *out = ucv_object_new(vm), *rows = ucv_array_new(vm);
	for (size_t i = 0; i < aether_tcp_candidate_count(tcp_session); i++) {
		struct aether_tcp_row row;
		char source[INET_ADDRSTRLEN], destination[INET_ADDRSTRLEN];
		if (aether_tcp_candidate(tcp_session, i, &row)) {
			int error = errno;
			ucv_put(rows); ucv_put(out); tcp_drop_session();
			return tcp_error(vm, error);
		}
		const void *src = row.family == AF_INET ? (void *)row.id.idiag_dst : (void *)&row.id.idiag_dst[3];
		const void *dst = row.family == AF_INET ? (void *)row.id.idiag_src : (void *)&row.id.idiag_src[3];
		if (!inet_ntop(AF_INET, src, source, sizeof(source)) ||
		    !inet_ntop(AF_INET, dst, destination, sizeof(destination))) {
			int error = errno;
			ucv_put(rows); ucv_put(out); tcp_drop_session();
			return tcp_error(vm, error);
		}
		uc_value_t *item = ucv_object_new(vm);
		ucv_object_add(item, "index", ucv_uint64_new(i));
		ucv_object_add(item, "source", ucv_string_new(source));
		ucv_object_add(item, "destination", ucv_string_new(destination));
		ucv_object_add(item, "port", ucv_uint64_new(ntohs(row.id.idiag_sport)));
		ucv_array_push(rows, item);
	}
	ucv_object_add(out, "ok", ucv_boolean_new(true));
	ucv_object_add(out, "token", ucv_uint64_new(session_token));
	ucv_object_add(out, "rows", rows);
	if (timed) tcp_timing(out, "tcp_capture", &start);
	return out;
}

static uc_value_t *tcp_release(uc_vm_t *vm, size_t nargs)
{
	(void)vm;
	if (nargs != 1 || !token_is(uc_fn_arg(0), session_token)) return ucv_boolean_new(false);
	tcp_drop_session();
	return ucv_boolean_new(true);
}

static uc_value_t *tcp_commit(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *array = uc_fn_arg(1);
	if (nargs != 2 || !token_is(uc_fn_arg(0), session_token) || !tcp_owner)
		return tcp_error(vm, ESTALE);
	if (ucv_type(array) != UC_ARRAY) return tcp_error(vm, EINVAL);
	size_t count = ucv_array_length(array);
	if (count > aether_tcp_candidate_count(tcp_session)) return tcp_error(vm, EINVAL);
	size_t *indices = calloc(count ? count : 1, sizeof(*indices));
	struct aether_tcp_item_result *items = calloc(count ? count : 1, sizeof(*items));
	if (!indices || !items) { free(indices); free(items); return tcp_error(vm, ENOMEM); }
	for (size_t i = 0; i < count; i++) {
		uc_value_t *value = ucv_array_get(array, i);
		if (ucv_type(value) != UC_INTEGER || ucv_int64_get(value) < 0 ||
		    ucv_uint64_get(value) >= aether_tcp_candidate_count(tcp_session)) {
			free(indices); free(items); return tcp_error(vm, EINVAL);
		}
		indices[i] = ucv_uint64_get(value);
	}
	struct aether_tcp_commit_result result;
	struct timespec start = {0};
	bool timed = clock_gettime(CLOCK_MONOTONIC, &start) == 0;
	int rc = aether_tcp_commit(true, tcp_session, indices, count, items, &result);
	static const char *states[] = { "disabled", "complete", "unsupported", "failed", "partial" };
	static const char *item_states[] = { "not_attempted", "destroyed", "gone", "unsupported", "failed" };
	uc_value_t *out = ucv_object_new(vm), *details = ucv_array_new(vm);
	ucv_object_add(out, "ok", ucv_boolean_new(rc == 0));
	ucv_object_add(out, "state", ucv_string_new(result.error == ESTALE && result.state == AETHER_TCP_BATCH_FAILED
	                                         ? "identity_mismatch" : states[result.state]));
	ucv_object_add(out, "error", ucv_int64_new(result.error));
	ucv_object_add(out, "destroyed", ucv_uint64_new(result.destroyed));
	ucv_object_add(out, "gone", ucv_uint64_new(result.gone));
	ucv_object_add(out, "uncertain", ucv_uint64_new(result.uncertain));
	for (size_t i = 0; i < count; i++) {
		uc_value_t *item = ucv_object_new(vm);
		ucv_object_add(item, "state", ucv_string_new(item_states[items[i].state]));
		ucv_object_add(item, "error", ucv_int64_new(items[i].error));
		ucv_object_add(item, "sent", ucv_boolean_new(items[i].sent));
		ucv_object_add(item, "acked", ucv_boolean_new(items[i].acked));
		ucv_array_push(details, item);
	}
	ucv_object_add(out, "items", details);
	if (timed) tcp_timing(out, "tcp_commit", &start);
	free(indices); free(items); tcp_drop_session();
	return out;
}

void uc_module_init(uc_vm_t *vm, uc_value_t *scope);

void uc_module_init(uc_vm_t *vm, uc_value_t *scope)
{
	(void)vm;
	uc_function_register(scope, "guard", guard);
	uc_function_register(scope, "tcp_track", tcp_track);
	uc_function_register(scope, "tcp_forget", tcp_forget);
	uc_function_register(scope, "tcp_capture", tcp_capture);
	uc_function_register(scope, "tcp_commit", tcp_commit);
	uc_function_register(scope, "tcp_release", tcp_release);
}
