/*
 * xprimary: prints the name of the X server's RandR primary output, or
 * "none", for the output tests.
 *
 * Usage: xprimary
 */
#include <xcb/randr.h>
#include <stdio.h>
#include <stdlib.h>

int main(void)
{
	xcb_connection_t *xc = xcb_connect(NULL, NULL);
	if (xcb_connection_has_error(xc)) {
		fprintf(stderr, "xprimary: cannot open display\n");
		return 1;
	}
	xcb_window_t root = xcb_setup_roots_iterator(xcb_get_setup(xc)).data->root;
	free(xcb_randr_query_version_reply(xc, xcb_randr_query_version(xc, 1, 6), NULL));
	xcb_randr_get_output_primary_reply_t *p =
		xcb_randr_get_output_primary_reply(xc, xcb_randr_get_output_primary(xc, root), NULL);
	if (!p || p->output == XCB_NONE) {
		puts("none");
		return 0;
	}
	xcb_randr_get_output_info_reply_t *info =
		xcb_randr_get_output_info_reply(xc, xcb_randr_get_output_info(xc, p->output, XCB_CURRENT_TIME), NULL);
	if (!info) {
		puts("none");
		return 0;
	}
	printf("%.*s\n", xcb_randr_get_output_info_name_length(info), (char *)xcb_randr_get_output_info_name(info));
	free(info);
	free(p);
	xcb_disconnect(xc);
	return 0;
}
