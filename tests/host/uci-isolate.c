/* Test-host interposer: libuci's default delta paths ignore confdir and TMPDIR. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <uci.h>

struct uci_context *uci_alloc_context(void)
{
	void *library = dlopen("libuci.so", RTLD_NOW | RTLD_LOCAL);
	struct uci_context *(*allocate)(void) = library ? dlsym(library, "uci_alloc_context") : NULL;
	const char *directory = getenv("AETHER_PROXY_TEST_UCI_DIR");
	struct uci_context *ctx = allocate ? allocate() : NULL;
	if (!ctx)
		abort();
	if (!directory || !*directory)
		abort();

	/* set_savedir() appends a path; it does not remove /tmp/.uci from reads. */
	while (ctx->delta_path.next != &ctx->delta_path) {
		struct uci_list *entry = ctx->delta_path.next;
		struct uci_element *element = list_to_element(entry);
		entry->next->prev = entry->prev;
		entry->prev->next = entry->next;
		free(element->name);
		free(element);
	}
	if (uci_set_savedir(ctx, directory) || uci_set_conf2dir(ctx, ""))
		abort();
	dlclose(library);
	return ctx;
}
