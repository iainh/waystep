/*
 * wlworkspaces: an ext-workspace-v1 client, to check what a compositor
 * tells pagers and taskbars about its workspaces.
 *
 * Usage: wlworkspaces [CMD [ARG]]...  where CMD is
 *   list             print "POSITION NAME [active]" per workspace, sorted by
 *                    the first coordinate (the default with no command)
 *   activate NAME    activate the workspace named NAME
 *   create NAME      create a workspace named NAME in the first group
 *   remove NAME      remove the workspace named NAME
 *   deactivate NAME  deactivate the workspace named NAME
 *   assign NAME      assign the workspace named NAME to the first group
 * Each command is committed and followed by two roundtrips. Exit status 1
 * for an unknown NAME or a failure, 2 for a bad command.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>

#include "ext-workspace-v1-client-protocol.h"

struct ws {
	struct ext_workspace_handle_v1 *handle;
	char *name;
	long coord;
	uint32_t state;
	int removed;
	struct ws *next;
};

static struct ext_workspace_manager_v1 *manager;
static struct ext_workspace_group_handle_v1 *group;
static struct ws *list;

static void ws_id(void *data, struct ext_workspace_handle_v1 *h, const char *id)
{
	(void)data, (void)h, (void)id;
}

static void ws_name(void *data, struct ext_workspace_handle_v1 *h, const char *name)
{
	struct ws *w = data;
	(void)h;
	free(w->name);
	w->name = strdup(name);
}

static void ws_coordinates(void *data, struct ext_workspace_handle_v1 *h, struct wl_array *coords)
{
	struct ws *w = data;
	(void)h;
	w->coord = coords->size >= sizeof(uint32_t) ? (long)*(uint32_t *)coords->data : -1;
}

static void ws_state(void *data, struct ext_workspace_handle_v1 *h, uint32_t state)
{
	struct ws *w = data;
	(void)h;
	w->state = state;
}

static void ws_capabilities(void *data, struct ext_workspace_handle_v1 *h, uint32_t caps)
{
	(void)data, (void)h, (void)caps;
}

static void ws_removed(void *data, struct ext_workspace_handle_v1 *h)
{
	struct ws *w = data;
	w->removed = 1;
	ext_workspace_handle_v1_destroy(h);
	w->handle = NULL;
}

static const struct ext_workspace_handle_v1_listener ws_listener = {
	.id = ws_id,
	.name = ws_name,
	.coordinates = ws_coordinates,
	.state = ws_state,
	.capabilities = ws_capabilities,
	.removed = ws_removed,
};

static void group_capabilities(void *d, struct ext_workspace_group_handle_v1 *g, uint32_t caps)
{
	(void)d, (void)g, (void)caps;
}
static void group_output_enter(void *d, struct ext_workspace_group_handle_v1 *g, struct wl_output *o)
{
	(void)d, (void)g, (void)o;
}
static void group_output_leave(void *d, struct ext_workspace_group_handle_v1 *g, struct wl_output *o)
{
	(void)d, (void)g, (void)o;
}
static void group_workspace_enter(void *d, struct ext_workspace_group_handle_v1 *g, struct ext_workspace_handle_v1 *w)
{
	(void)d, (void)g, (void)w;
}
static void group_workspace_leave(void *d, struct ext_workspace_group_handle_v1 *g, struct ext_workspace_handle_v1 *w)
{
	(void)d, (void)g, (void)w;
}
static void group_removed(void *d, struct ext_workspace_group_handle_v1 *g)
{
	(void)d;
	if (g == group)
		group = NULL;
	ext_workspace_group_handle_v1_destroy(g);
}

static const struct ext_workspace_group_handle_v1_listener group_listener = {
	.capabilities = group_capabilities,
	.output_enter = group_output_enter,
	.output_leave = group_output_leave,
	.workspace_enter = group_workspace_enter,
	.workspace_leave = group_workspace_leave,
	.removed = group_removed,
};

static void mgr_group(void *d, struct ext_workspace_manager_v1 *m, struct ext_workspace_group_handle_v1 *g)
{
	(void)d, (void)m;
	ext_workspace_group_handle_v1_add_listener(g, &group_listener, NULL);
	if (!group)
		group = g;
}

static void mgr_workspace(void *d, struct ext_workspace_manager_v1 *m, struct ext_workspace_handle_v1 *h)
{
	(void)d, (void)m;
	struct ws *w = calloc(1, sizeof(*w));
	w->handle = h;
	w->coord = -1;
	w->next = list;
	list = w;
	ext_workspace_handle_v1_add_listener(h, &ws_listener, w);
}

static void mgr_done(void *d, struct ext_workspace_manager_v1 *m)
{
	(void)d, (void)m;
}

static void mgr_finished(void *d, struct ext_workspace_manager_v1 *m)
{
	(void)d;
	ext_workspace_manager_v1_destroy(m);
	manager = NULL;
}

static const struct ext_workspace_manager_v1_listener mgr_listener = {
	.workspace_group = mgr_group,
	.workspace = mgr_workspace,
	.done = mgr_done,
	.finished = mgr_finished,
};

static void global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t version)
{
	(void)d, (void)version;
	if (strcmp(iface, ext_workspace_manager_v1_interface.name) == 0) {
		manager = wl_registry_bind(r, name, &ext_workspace_manager_v1_interface, 1);
		ext_workspace_manager_v1_add_listener(manager, &mgr_listener, NULL);
	}
}

static void global_remove(void *d, struct wl_registry *r, uint32_t name)
{
	(void)d, (void)r, (void)name;
}

static const struct wl_registry_listener registry_listener = { global, global_remove };

static struct ws *find(const char *name)
{
	for (struct ws *w = list; w; w = w->next)
		if (!w->removed && w->name && strcmp(w->name, name) == 0)
			return w;
	fprintf(stderr, "wlworkspaces: no workspace named %s\n", name);
	exit(1);
}

static int by_coord(const void *a, const void *b)
{
	const struct ws *x = *(struct ws *const *)a, *y = *(struct ws *const *)b;
	return (x->coord > y->coord) - (x->coord < y->coord);
}

static void print_list(void)
{
	size_t n = 0;
	for (struct ws *w = list; w; w = w->next)
		n += !w->removed;
	struct ws **v = calloc(n ? n : 1, sizeof(*v));
	n = 0;
	for (struct ws *w = list; w; w = w->next)
		if (!w->removed)
			v[n++] = w;
	qsort(v, n, sizeof(*v), by_coord);
	for (size_t i = 0; i < n; i++)
		printf("%ld %s%s\n", v[i]->coord, v[i]->name ? v[i]->name : "",
		       v[i]->state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE ? " [active]" : "");
	free(v);
	fflush(stdout);
}

int main(int argc, char **argv)
{
	struct wl_display *dpy = wl_display_connect(NULL);
	if (!dpy) {
		fprintf(stderr, "wlworkspaces: cannot connect\n");
		return 1;
	}
	struct wl_registry *reg = wl_display_get_registry(dpy);
	wl_registry_add_listener(reg, &registry_listener, NULL);
	wl_display_roundtrip(dpy);
	if (!manager) {
		fprintf(stderr, "wlworkspaces: no ext_workspace_manager_v1\n");
		return 1;
	}
	wl_display_roundtrip(dpy);
	wl_display_roundtrip(dpy);

	if (argc == 1)
		print_list();
	for (int i = 1; i < argc; i++) {
		const char *cmd = argv[i];
		if (strcmp(cmd, "list") == 0) {
			print_list();
			continue;
		}
		if (i + 1 >= argc) {
			fprintf(stderr, "wlworkspaces: %s needs a name\n", cmd);
			return 2;
		}
		const char *arg = argv[++i];
		if (strcmp(cmd, "activate") == 0) {
			ext_workspace_handle_v1_activate(find(arg)->handle);
		} else if (strcmp(cmd, "remove") == 0) {
			ext_workspace_handle_v1_remove(find(arg)->handle);
		} else if (strcmp(cmd, "deactivate") == 0) {
			ext_workspace_handle_v1_deactivate(find(arg)->handle);
		} else if (strcmp(cmd, "assign") == 0) {
			if (!group) {
				fprintf(stderr, "wlworkspaces: no workspace group\n");
				return 1;
			}
			ext_workspace_handle_v1_assign(find(arg)->handle, group);
		} else if (strcmp(cmd, "create") == 0) {
			if (!group) {
				fprintf(stderr, "wlworkspaces: no workspace group\n");
				return 1;
			}
			ext_workspace_group_handle_v1_create_workspace(group, arg);
		} else {
			fprintf(stderr, "wlworkspaces: unknown command %s\n", cmd);
			return 2;
		}
		ext_workspace_manager_v1_commit(manager);
		wl_display_roundtrip(dpy);
		wl_display_roundtrip(dpy);
	}
	wl_display_disconnect(dpy);
	return 0;
}
