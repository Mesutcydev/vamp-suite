#define _GNU_SOURCE
#include "wayland_backend.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>

#include "wayland/gen/ext-foreign-toplevel-list-v1.h"
#include "wayland/gen/ext-image-capture-source-v1.h"
#include "wayland/gen/ext-image-copy-capture-v1.h"
#include "wayland/gen/virtual-keyboard-unstable-v1.h"
#include "wayland/gen/wlr-virtual-pointer-unstable-v1.h"

static uint32_t monotonic_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint32_t)(ts.tv_sec * 1000u + ts.tv_nsec / 1000000u);
}

static int wait_event(struct wl_display *display, int timeout_ms) {
	while (wl_display_prepare_read(display) != 0) {
		if (wl_display_dispatch_pending(display) < 0) return -1;
	}
	if (wl_display_flush(display) < 0 && errno != EAGAIN) {
		wl_display_cancel_read(display);
		return -1;
	}
	struct pollfd fd = { .fd = wl_display_get_fd(display), .events = POLLIN };
	int ready = poll(&fd, 1, timeout_ms);
	if (ready > 0) {
		if (wl_display_read_events(display) < 0) return -1;
	} else {
		wl_display_cancel_read(display);
		if (ready == 0) return 0;
		return -1;
	}
	return wl_display_dispatch_pending(display) < 0 ? -1 : 1;
}

static int flush_display(struct wl_display *display) {
	if (!display) return -1;
	if (wl_display_flush(display) < 0 && errno != EAGAIN) return -1;
	return 0;
}

/* ------------------------------------------------------------------------- */
/* Input: virtual pointer and virtual keyboard                               */

struct vamp_wl_input {
	struct wl_display *display;
	struct wl_registry *registry;
	struct wl_seat *seat;
	struct zwlr_virtual_pointer_manager_v1 *pointer_manager;
	struct zwp_virtual_keyboard_manager_v1 *keyboard_manager;
	struct zwlr_virtual_pointer_v1 *pointer;
	struct zwp_virtual_keyboard_v1 *keyboard;
	struct xkb_context *xkb_context;
	struct xkb_keymap *keymap;
	uint32_t mask_shift;
	uint32_t mask_ctrl;
	uint32_t mask_alt;
	int shift, ctrl, alt;
};

static const char fallback_keymap[] =
	"xkb_keymap {\n"
	"xkb_keycodes \"(unnamed)\" { include \"evdev+aliases(qwerty)\" };\n"
	"xkb_types \"(unnamed)\" { include \"complete\" };\n"
	"xkb_compatibility \"(unnamed)\" { include \"complete\" };\n"
	"xkb_symbols \"(unnamed)\" { include \"pc+us+inet(evdev)\" };\n"
	"};\n";

static uint32_t modifier_mask(struct xkb_keymap *keymap, const char *name) {
	xkb_mod_index_t index = xkb_keymap_mod_get_index(keymap, name);
	return index == XKB_MOD_INVALID ? 0 : (1u << index);
}

static void input_global(void *data, struct wl_registry *registry, uint32_t name,
                         const char *interface, uint32_t version) {
	struct vamp_wl_input *ctx = data;
	if (!strcmp(interface, wl_seat_interface.name)) {
		ctx->seat = wl_registry_bind(registry, name, &wl_seat_interface, version < 5 ? version : 5);
	} else if (!strcmp(interface, zwlr_virtual_pointer_manager_v1_interface.name)) {
		ctx->pointer_manager = wl_registry_bind(registry, name,
			&zwlr_virtual_pointer_manager_v1_interface, version < 2 ? version : 2);
	} else if (!strcmp(interface, zwp_virtual_keyboard_manager_v1_interface.name)) {
		ctx->keyboard_manager = wl_registry_bind(registry, name,
			&zwp_virtual_keyboard_manager_v1_interface, 1);
	}
}

static void input_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
	(void)data;
	(void)registry;
	(void)name;
}

static const struct wl_registry_listener input_registry_listener = {
	.global = input_global,
	.global_remove = input_global_remove,
};

static int install_keymap(struct vamp_wl_input *ctx) {
	const char *text = NULL;
	char *allocated = NULL;
	struct xkb_rule_names names = {0};
	ctx->xkb_context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
	if (ctx->xkb_context) {
		ctx->keymap = xkb_keymap_new_from_names(ctx->xkb_context, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
		if (ctx->keymap) {
			allocated = xkb_keymap_get_as_string(ctx->keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
			if (allocated && *allocated) text = allocated;
		}
	}
	if (!text) {
		if (ctx->keymap) xkb_keymap_unref(ctx->keymap);
		if (ctx->xkb_context) xkb_context_unref(ctx->xkb_context);
		ctx->xkb_context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
		ctx->keymap = ctx->xkb_context ? xkb_keymap_new_from_string(ctx->xkb_context,
			fallback_keymap, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
		text = fallback_keymap;
	}
	if (!ctx->xkb_context || !ctx->keymap) {
		free(allocated);
		return -1;
	}
	ctx->mask_shift = modifier_mask(ctx->keymap, XKB_MOD_NAME_SHIFT);
	ctx->mask_ctrl = modifier_mask(ctx->keymap, XKB_MOD_NAME_CTRL);
	ctx->mask_alt = modifier_mask(ctx->keymap, XKB_MOD_NAME_ALT);

	size_t size = strlen(text);
	int fd = memfd_create("vamp-keymap", MFD_CLOEXEC);
	if (fd < 0) {
		free(allocated);
		return -1;
	}
	size_t written = 0;
	while (written < size) {
		ssize_t n = write(fd, text + written, size - written);
		if (n <= 0) {
			if (n < 0 && errno == EINTR) continue;
			close(fd);
			free(allocated);
			return -1;
		}
		written += (size_t)n;
	}
	zwp_virtual_keyboard_v1_keymap(ctx->keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)size);
	close(fd);
	free(allocated);
	return 0;
}

vamp_wl_input *vamp_wl_input_open(void) {
	struct vamp_wl_input *ctx = calloc(1, sizeof(*ctx));
	if (!ctx) return NULL;
	ctx->display = wl_display_connect(NULL);
	if (!ctx->display) goto fail;
	ctx->registry = wl_display_get_registry(ctx->display);
	if (!ctx->registry) goto fail;
	wl_registry_add_listener(ctx->registry, &input_registry_listener, ctx);
	if (wl_display_roundtrip(ctx->display) < 0) goto fail;
	if (wl_display_roundtrip(ctx->display) < 0) goto fail;
	if (!ctx->seat || !ctx->pointer_manager || !ctx->keyboard_manager) goto fail;
	ctx->pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(ctx->pointer_manager, ctx->seat);
	ctx->keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(ctx->keyboard_manager, ctx->seat);
	if (!ctx->pointer || !ctx->keyboard) goto fail;
	if (install_keymap(ctx) != 0) goto fail;
	if (flush_display(ctx->display) != 0) goto fail;
	return ctx;

fail:
	vamp_wl_input_close(ctx);
	return NULL;
}

void vamp_wl_input_close(vamp_wl_input *ctx) {
	if (!ctx) return;
	if (ctx->pointer) zwlr_virtual_pointer_v1_destroy(ctx->pointer);
	if (ctx->keyboard) zwp_virtual_keyboard_v1_destroy(ctx->keyboard);
	if (ctx->keymap) xkb_keymap_unref(ctx->keymap);
	if (ctx->xkb_context) xkb_context_unref(ctx->xkb_context);
	if (ctx->pointer_manager) zwlr_virtual_pointer_manager_v1_destroy(ctx->pointer_manager);
	if (ctx->keyboard_manager) zwp_virtual_keyboard_manager_v1_destroy(ctx->keyboard_manager);
	if (ctx->seat) wl_seat_destroy(ctx->seat);
	if (ctx->registry) wl_registry_destroy(ctx->registry);
	if (ctx->display) {
		flush_display(ctx->display);
		wl_display_disconnect(ctx->display);
	}
	free(ctx);
}

static uint32_t apply_mask(struct vamp_wl_input *ctx) {
	uint32_t mask = 0;
	if (ctx->shift) mask |= ctx->mask_shift;
	if (ctx->ctrl) mask |= ctx->mask_ctrl;
	if (ctx->alt) mask |= ctx->mask_alt;
	return mask;
}

int vamp_wl_input_flush(vamp_wl_input *ctx) {
	return ctx ? flush_display(ctx->display) : -1;
}

int vamp_wl_input_pointer_abs(vamp_wl_input *ctx, double x, double y,
                              double extent_w, double extent_h) {
	if (!ctx || !ctx->pointer || extent_w <= 0 || extent_h <= 0) return -1;
	if (x < 0) x = 0;
	if (y < 0) y = 0;
	if (x > extent_w) x = extent_w;
	if (y > extent_h) y = extent_h;
	uint32_t ix = (uint32_t)(x + 0.5);
	uint32_t iy = (uint32_t)(y + 0.5);
	uint32_t ew = (uint32_t)(extent_w + 0.5);
	uint32_t eh = (uint32_t)(extent_h + 0.5);
	zwlr_virtual_pointer_v1_motion_absolute(ctx->pointer, monotonic_ms(), ix, iy, ew, eh);
	zwlr_virtual_pointer_v1_frame(ctx->pointer);
	return flush_display(ctx->display);
}

int vamp_wl_input_pointer_rel(vamp_wl_input *ctx, double dx, double dy) {
	if (!ctx || !ctx->pointer) return -1;
	zwlr_virtual_pointer_v1_motion(ctx->pointer, monotonic_ms(),
		wl_fixed_from_double(dx), wl_fixed_from_double(dy));
	zwlr_virtual_pointer_v1_frame(ctx->pointer);
	return flush_display(ctx->display);
}

int vamp_wl_input_pointer_button(vamp_wl_input *ctx, uint32_t button, int down) {
	if (!ctx || !ctx->pointer) return -1;
	zwlr_virtual_pointer_v1_button(ctx->pointer, monotonic_ms(), button, down ? 1u : 0u);
	zwlr_virtual_pointer_v1_frame(ctx->pointer);
	return flush_display(ctx->display);
}

int vamp_wl_input_pointer_scroll(vamp_wl_input *ctx, double dx, double dy, int precise) {
	if (!ctx || !ctx->pointer) return -1;
	uint32_t source = precise ? 1u : 0u; /* finger vs wheel */
	if (dy != 0) {
		/* Wayland positive vertical axis scrolls down; Vamp uses positive deltaY for up. */
		zwlr_virtual_pointer_v1_axis(ctx->pointer, monotonic_ms(), 0,
			wl_fixed_from_double(-dy));
		zwlr_virtual_pointer_v1_axis_source(ctx->pointer, source);
	}
	if (dx != 0) {
		zwlr_virtual_pointer_v1_axis(ctx->pointer, monotonic_ms(), 1,
			wl_fixed_from_double(-dx));
		zwlr_virtual_pointer_v1_axis_source(ctx->pointer, source);
	}
	zwlr_virtual_pointer_v1_frame(ctx->pointer);
	return flush_display(ctx->display);
}

int vamp_wl_input_key(vamp_wl_input *ctx, uint32_t key, int down) {
	if (!ctx || !ctx->keyboard) return -1;
	zwp_virtual_keyboard_v1_key(ctx->keyboard, monotonic_ms(), key, down ? 1u : 0u);
	return flush_display(ctx->display);
}

int vamp_wl_input_modifiers(vamp_wl_input *ctx, int shift, int ctrl, int alt) {
	if (!ctx || !ctx->keyboard || !ctx->keymap) return -1;
	ctx->shift = shift != 0;
	ctx->ctrl = ctrl != 0;
	ctx->alt = alt != 0;
	zwp_virtual_keyboard_v1_modifiers(ctx->keyboard, apply_mask(ctx), 0, 0, 0);
	return flush_display(ctx->display);
}

struct key_chord {
	uint32_t keycode;
	int shift;
};

static int find_chord(struct xkb_keymap *keymap, xkb_keysym_t wanted, struct key_chord *out) {
	for (uint32_t keycode = 9; keycode <= 255; keycode++) {
		for (int level = 0; level < 2; level++) {
			const xkb_keysym_t *syms = NULL;
			int count = xkb_keymap_key_get_syms_by_level(keymap, keycode, 0, level, &syms);
			if (count <= 0) continue;
			for (int i = 0; i < count; i++) {
				if (syms[i] == wanted) {
					/* XKB keycodes include the +8 evdev offset; the virtual
					 * keyboard protocol takes raw Linux evdev key codes. */
					out->keycode = keycode - 8;
					out->shift = level;
					return 0;
				}
			}
		}
	}
	return -1;
}

int vamp_wl_input_text(vamp_wl_input *ctx, const char *utf8, int length) {
	if (!ctx || !ctx->keyboard || !ctx->keymap || !utf8 || length <= 0 || length > 16384) return -1;
	/* Decode and resolve every code point before sending anything, so an
	 * unsupported character never leaves a half-typed string behind. */
	struct key_chord *chords = calloc((size_t)length, sizeof(*chords));
	if (!chords) return -1;
	int count = 0;
	const unsigned char *bytes = (const unsigned char *)utf8;
	int index = 0;
	while (index < length) {
		uint32_t cp = 0;
		unsigned char first = bytes[index];
		int extra = 0;
		if (first < 0x80) { cp = first; extra = 0; }
		else if ((first & 0xE0) == 0xC0) { cp = first & 0x1F; extra = 1; }
		else if ((first & 0xF0) == 0xE0) { cp = first & 0x0F; extra = 2; }
		else if ((first & 0xF8) == 0xF0) { cp = first & 0x07; extra = 3; }
		else { free(chords); return -1; }
		if (index + extra >= length) { free(chords); return -1; }
		for (int i = 1; i <= extra; i++) {
			unsigned char c = bytes[index + i];
			if ((c & 0xC0) != 0x80) { free(chords); return -1; }
			cp = (cp << 6) | (c & 0x3F);
		}
		index += extra + 1;
		if (cp == '\r') continue;
		xkb_keysym_t sym;
		if (cp == '\n') sym = XKB_KEY_Return;
		else if (cp == '\t') sym = XKB_KEY_Tab;
		else sym = xkb_utf32_to_keysym(cp);
		if (sym == XKB_KEY_NoSymbol || count >= length) { free(chords); return -1; }
		if (find_chord(ctx->keymap, sym, &chords[count]) != 0) { free(chords); return -1; }
		count++;
	}
	for (int i = 0; i < count; i++) {
		int shift = ctx->shift || chords[i].shift;
		zwp_virtual_keyboard_v1_modifiers(ctx->keyboard, apply_mask(ctx) | (shift ? ctx->mask_shift : 0), 0, 0, 0);
		zwp_virtual_keyboard_v1_key(ctx->keyboard, monotonic_ms(), chords[i].keycode, 1);
		zwp_virtual_keyboard_v1_key(ctx->keyboard, monotonic_ms(), chords[i].keycode, 0);
	}
	zwp_virtual_keyboard_v1_modifiers(ctx->keyboard, apply_mask(ctx), 0, 0, 0);
	free(chords);
	return flush_display(ctx->display);
}

/* ------------------------------------------------------------------------- */
/* Capture: ext-image-copy-capture over wl_shm                               */

#define MAX_OUTPUTS 16
#define MAX_TOPLEVELS 128

struct output_info {
	struct wl_output *output;
	char name[64];
	int width, height;
};

struct toplevel_entry {
	struct ext_foreign_toplevel_handle_v1 *handle;
	char identifier[64];
	int closed;
};

struct vamp_wl_capture {
	struct wl_display *display;
	struct wl_registry *registry;
	struct wl_shm *shm;
	struct ext_output_image_capture_source_manager_v1 *output_sources;
	struct ext_foreign_toplevel_image_capture_source_manager_v1 *toplevel_sources;
	struct ext_image_copy_capture_manager_v1 *capture_manager;
	struct ext_foreign_toplevel_list_v1 *toplevel_list;
	struct output_info outputs[MAX_OUTPUTS];
	int output_count;
	struct wl_output *selected_output;
	struct toplevel_entry toplevels[MAX_TOPLEVELS];
	int toplevel_count;
	struct ext_foreign_toplevel_handle_v1 *selected_toplevel;
	struct ext_image_capture_source_v1 *source;
	struct ext_image_copy_capture_session_v1 *session;

	int session_done;
	int session_stopped;
	int width, height;
	uint32_t chosen_format;
	int have_format;
	int resized;
	int stopped;

	int frame_ready;
	int frame_failed;
	int frame_damaged;
	int frames_delivered;
	uint32_t frame_transform;

	int fd;
	void *mapping;
	size_t mapping_size;
	struct wl_shm_pool *pool;
	struct wl_buffer *buffer;
};

static void output_geometry(void *data, struct wl_output *output, int32_t x, int32_t y,
                            int32_t physical_width, int32_t physical_height,
                            int32_t subpixel, const char *make, const char *model,
                            int32_t transform) {
	(void)data; (void)output; (void)x; (void)y; (void)physical_width; (void)physical_height;
	(void)subpixel; (void)make; (void)model; (void)transform;
}

static void output_mode(void *data, struct wl_output *output, uint32_t flags,
                        int32_t width, int32_t height, int32_t refresh) {
	(void)output; (void)refresh;
	struct output_info *info = data;
	if (flags & WL_OUTPUT_MODE_CURRENT) {
		info->width = width;
		info->height = height;
	}
}

static void output_done(void *data, struct wl_output *output) { (void)data; (void)output; }
static void output_scale(void *data, struct wl_output *output, int32_t factor) {
	(void)data; (void)output; (void)factor;
}
static void output_name(void *data, struct wl_output *output, const char *name) {
	struct output_info *info = data;
	snprintf(info->name, sizeof(info->name), "%s", name ? name : "");
}
static void output_description(void *data, struct wl_output *output, const char *description) {
	(void)data; (void)output; (void)description;
}

static const struct wl_output_listener output_listener = {
	.geometry = output_geometry,
	.mode = output_mode,
	.done = output_done,
	.scale = output_scale,
	.name = output_name,
	.description = output_description,
};

static void handle_closed(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
	struct toplevel_entry *entry = data;
	(void)handle;
	entry->closed = 1;
}
static void handle_done(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
	(void)data; (void)handle;
}
static void handle_title(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *title) {
	(void)data; (void)handle; (void)title;
}
static void handle_app_id(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *app_id) {
	(void)data; (void)handle; (void)app_id;
}
static void handle_identifier(void *data, struct ext_foreign_toplevel_handle_v1 *handle,
                              const char *identifier) {
	struct toplevel_entry *entry = data;
	(void)handle;
	snprintf(entry->identifier, sizeof(entry->identifier), "%s", identifier ? identifier : "");
}
static const struct ext_foreign_toplevel_handle_v1_listener toplevel_handle_listener = {
	.closed = handle_closed,
	.done = handle_done,
	.title = handle_title,
	.app_id = handle_app_id,
	.identifier = handle_identifier,
};

static void list_toplevel(void *data, struct ext_foreign_toplevel_list_v1 *list,
                          struct ext_foreign_toplevel_handle_v1 *handle) {
	struct vamp_wl_capture *ctx = data;
	(void)list;
	if (ctx->toplevel_count >= MAX_TOPLEVELS) return;
	struct toplevel_entry *entry = &ctx->toplevels[ctx->toplevel_count++];
	memset(entry, 0, sizeof(*entry));
	entry->handle = handle;
	ext_foreign_toplevel_handle_v1_add_listener(handle, &toplevel_handle_listener, entry);
}
static void list_finished(void *data, struct ext_foreign_toplevel_list_v1 *list) {
	(void)data; (void)list;
}
static const struct ext_foreign_toplevel_list_v1_listener toplevel_list_listener = {
	.toplevel = list_toplevel,
	.finished = list_finished,
};

static void session_buffer_size(void *data, struct ext_image_copy_capture_session_v1 *session,
                                uint32_t width, uint32_t height) {
	struct vamp_wl_capture *ctx = data;
	(void)session;
	if (ctx->width && ctx->height && ((uint32_t)ctx->width != width || (uint32_t)ctx->height != height)) {
		ctx->resized = 1;
	}
	ctx->width = (int)width;
	ctx->height = (int)height;
}
static void session_shm_format(void *data, struct ext_image_copy_capture_session_v1 *session,
                               uint32_t format) {
	struct vamp_wl_capture *ctx = data;
	(void)session;
	if (format == WL_SHM_FORMAT_XRGB8888) {
		ctx->chosen_format = format;
		ctx->have_format = 1;
	} else if (format == WL_SHM_FORMAT_ARGB8888 && !ctx->have_format) {
		ctx->chosen_format = format;
		ctx->have_format = 1;
	}
}
static void session_dmabuf_device(void *data, struct ext_image_copy_capture_session_v1 *session,
                                  struct wl_array *device) {
	(void)data; (void)session; (void)device;
}
static void session_dmabuf_format(void *data, struct ext_image_copy_capture_session_v1 *session,
                                  uint32_t format, struct wl_array *modifiers) {
	(void)data; (void)session; (void)format; (void)modifiers;
}
static void session_done(void *data, struct ext_image_copy_capture_session_v1 *session) {
	struct vamp_wl_capture *ctx = data;
	(void)session;
	ctx->session_done = 1;
}
static void session_stopped(void *data, struct ext_image_copy_capture_session_v1 *session) {
	struct vamp_wl_capture *ctx = data;
	(void)session;
	ctx->session_stopped = 1;
	ctx->stopped = 1;
}
static const struct ext_image_copy_capture_session_v1_listener session_listener = {
	.buffer_size = session_buffer_size,
	.shm_format = session_shm_format,
	.dmabuf_device = session_dmabuf_device,
	.dmabuf_format = session_dmabuf_format,
	.done = session_done,
	.stopped = session_stopped,
};

static void frame_transform(void *data, struct ext_image_copy_capture_frame_v1 *frame,
                            uint32_t transform) {
	struct vamp_wl_capture *ctx = data;
	(void)frame;
	ctx->frame_transform = transform;
}
static void frame_damage(void *data, struct ext_image_copy_capture_frame_v1 *frame,
                         int32_t x, int32_t y, int32_t width, int32_t height) {
	(void)frame; (void)x; (void)y;
	if (width > 0 && height > 0) ((struct vamp_wl_capture *)data)->frame_damaged = 1;
}
static void frame_presentation_time(void *data, struct ext_image_copy_capture_frame_v1 *frame,
                                    uint32_t sec_hi, uint32_t sec_lo, uint32_t nsec) {
	(void)data; (void)frame; (void)sec_hi; (void)sec_lo; (void)nsec;
}
static void frame_ready(void *data, struct ext_image_copy_capture_frame_v1 *frame) {
	(void)frame;
	((struct vamp_wl_capture *)data)->frame_ready = 1;
}
static void frame_failed(void *data, struct ext_image_copy_capture_frame_v1 *frame,
                         uint32_t reason) {
	(void)frame; (void)reason;
	((struct vamp_wl_capture *)data)->frame_failed = 1;
}
static const struct ext_image_copy_capture_frame_v1_listener frame_listener = {
	.transform = frame_transform,
	.damage = frame_damage,
	.presentation_time = frame_presentation_time,
	.ready = frame_ready,
	.failed = frame_failed,
};

static void capture_global(void *data, struct wl_registry *registry, uint32_t name,
                           const char *interface, uint32_t version) {
	struct vamp_wl_capture *ctx = data;
	if (!strcmp(interface, wl_shm_interface.name)) {
		ctx->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
	} else if (!strcmp(interface, ext_output_image_capture_source_manager_v1_interface.name)) {
		ctx->output_sources = wl_registry_bind(registry, name,
			&ext_output_image_capture_source_manager_v1_interface, 1);
	} else if (!strcmp(interface, ext_foreign_toplevel_image_capture_source_manager_v1_interface.name)) {
		ctx->toplevel_sources = wl_registry_bind(registry, name,
			&ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1);
	} else if (!strcmp(interface, ext_image_copy_capture_manager_v1_interface.name)) {
		ctx->capture_manager = wl_registry_bind(registry, name,
			&ext_image_copy_capture_manager_v1_interface, 1);
	} else if (!strcmp(interface, ext_foreign_toplevel_list_v1_interface.name)) {
		ctx->toplevel_list = wl_registry_bind(registry, name,
			&ext_foreign_toplevel_list_v1_interface, 1);
		ext_foreign_toplevel_list_v1_add_listener(ctx->toplevel_list, &toplevel_list_listener, ctx);
	} else if (!strcmp(interface, wl_output_interface.name) && ctx->output_count < MAX_OUTPUTS) {
		struct output_info *info = &ctx->outputs[ctx->output_count++];
		memset(info, 0, sizeof(*info));
		info->output = wl_registry_bind(registry, name, &wl_output_interface, version < 4 ? version : 4);
		wl_output_add_listener(info->output, &output_listener, info);
	}
}

static void capture_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
	(void)data; (void)registry; (void)name;
}

static const struct wl_registry_listener capture_registry_listener = {
	.global = capture_global,
	.global_remove = capture_global_remove,
};

static void set_error(char *error, size_t size, const char *message) {
	if (error && size) snprintf(error, size, "%s", message);
}

vamp_wl_capture *vamp_wl_capture_open(const char *output_name, const char *toplevel_id,
                                      int paint_cursor, char *error, size_t error_size) {
	struct vamp_wl_capture *ctx = calloc(1, sizeof(*ctx));
	if (!ctx) {
		set_error(error, error_size, "out of memory");
		return NULL;
	}
	ctx->fd = -1;
	ctx->display = wl_display_connect(NULL);
	if (!ctx->display) {
		set_error(error, error_size, "could not connect to the Wayland display");
		goto fail;
	}
	ctx->registry = wl_display_get_registry(ctx->display);
	if (!ctx->registry) {
		set_error(error, error_size, "could not access the Wayland registry");
		goto fail;
	}
	wl_registry_add_listener(ctx->registry, &capture_registry_listener, ctx);
	if (wl_display_roundtrip(ctx->display) < 0 || wl_display_roundtrip(ctx->display) < 0) {
		set_error(error, error_size, "Wayland compositor did not answer");
		goto fail;
	}
	if (!ctx->shm || !ctx->capture_manager) {
		set_error(error, error_size, "compositor lacks image-copy capture support");
		goto fail;
	}

	if (toplevel_id && *toplevel_id) {
		if (!ctx->toplevel_sources) {
			set_error(error, error_size, "compositor lacks foreign-toplevel capture support");
			goto fail;
		}
		for (int i = 0; i < ctx->toplevel_count; i++) {
			if (!ctx->toplevels[i].closed && !strcmp(ctx->toplevels[i].identifier, toplevel_id)) {
				ctx->selected_toplevel = ctx->toplevels[i].handle;
				break;
			}
		}
		if (!ctx->selected_toplevel) {
			set_error(error, error_size, "the selected window is no longer available");
			goto fail;
		}
		ctx->source = ext_foreign_toplevel_image_capture_source_manager_v1_create_source(
			ctx->toplevel_sources, ctx->selected_toplevel);
	} else {
		if (!ctx->output_sources) {
			set_error(error, error_size, "compositor lacks output capture support");
			goto fail;
		}
		for (int i = 0; i < ctx->output_count; i++) {
			if (output_name && *output_name && !strcmp(ctx->outputs[i].name, output_name)) {
				ctx->selected_output = ctx->outputs[i].output;
				break;
			}
		}
		if (!ctx->selected_output && (!output_name || !*output_name || ctx->output_count > 0)) {
			/* Prefer a named output when no name matched an explicit request. */
			if (!output_name || !*output_name) ctx->selected_output = ctx->output_count ? ctx->outputs[0].output : NULL;
		}
		if (!ctx->selected_output) {
			set_error(error, error_size, "the selected output is no longer available");
			goto fail;
		}
		ctx->source = ext_output_image_capture_source_manager_v1_create_source(
			ctx->output_sources, ctx->selected_output);
	}
	if (!ctx->source) {
		set_error(error, error_size, "could not create the capture source");
		goto fail;
	}
	uint32_t options = paint_cursor ? EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS : 0;
	ctx->session = ext_image_copy_capture_manager_v1_create_session(ctx->capture_manager, ctx->source, options);
	if (!ctx->session) {
		set_error(error, error_size, "could not start the capture session");
		goto fail;
	}
	ext_image_copy_capture_session_v1_add_listener(ctx->session, &session_listener, ctx);
	if (flush_display(ctx->display) != 0) {
		set_error(error, error_size, "could not send the capture request");
		goto fail;
	}
	uint32_t deadline = monotonic_ms() + 5000u;
	while (!ctx->session_done && !ctx->session_stopped) {
		if ((int32_t)(monotonic_ms() - deadline) >= 0) break;
		if (wait_event(ctx->display, 100) < 0) break;
	}
	if (!ctx->session_done || ctx->session_stopped || ctx->width <= 0 || ctx->height <= 0 ||
	    ctx->width > 16384 || ctx->height > 16384 || !ctx->have_format) {
		set_error(error, error_size, "compositor could not provide a shared-memory capture buffer");
		goto fail;
	}
	ctx->mapping_size = (size_t)ctx->width * (size_t)ctx->height * 4u;
	ctx->fd = memfd_create("vamp-capture", MFD_CLOEXEC);
	if (ctx->fd < 0 || ftruncate(ctx->fd, (off_t)ctx->mapping_size) < 0) {
		set_error(error, error_size, "could not allocate the capture buffer");
		goto fail;
	}
	ctx->mapping = mmap(NULL, ctx->mapping_size, PROT_READ | PROT_WRITE, MAP_SHARED, ctx->fd, 0);
	if (ctx->mapping == MAP_FAILED) {
		ctx->mapping = NULL;
		set_error(error, error_size, "could not map the capture buffer");
		goto fail;
	}
	ctx->pool = wl_shm_create_pool(ctx->shm, ctx->fd, (int32_t)ctx->mapping_size);
	if (!ctx->pool) {
		set_error(error, error_size, "could not create the shared-memory pool");
		goto fail;
	}
	ctx->buffer = wl_shm_pool_create_buffer(ctx->pool, 0, ctx->width, ctx->height,
		ctx->width * 4, ctx->chosen_format);
	if (!ctx->buffer) {
		set_error(error, error_size, "could not create the capture buffer");
		goto fail;
	}
	if (flush_display(ctx->display) != 0) {
		set_error(error, error_size, "Wayland connection failed");
		goto fail;
	}
	return ctx;

fail:
	vamp_wl_capture_close(ctx);
	return NULL;
}

void vamp_wl_capture_close(vamp_wl_capture *ctx) {
	if (!ctx) return;
	if (ctx->session) ext_image_copy_capture_session_v1_destroy(ctx->session);
	if (ctx->source) ext_image_capture_source_v1_destroy(ctx->source);
	if (ctx->buffer) wl_buffer_destroy(ctx->buffer);
	if (ctx->pool) wl_shm_pool_destroy(ctx->pool);
	for (int i = 0; i < ctx->toplevel_count; i++) {
		if (ctx->toplevels[i].handle) ext_foreign_toplevel_handle_v1_destroy(ctx->toplevels[i].handle);
	}
	if (ctx->toplevel_list) ext_foreign_toplevel_list_v1_destroy(ctx->toplevel_list);
	if (ctx->output_sources) ext_output_image_capture_source_manager_v1_destroy(ctx->output_sources);
	if (ctx->toplevel_sources) ext_foreign_toplevel_image_capture_source_manager_v1_destroy(ctx->toplevel_sources);
	if (ctx->capture_manager) ext_image_copy_capture_manager_v1_destroy(ctx->capture_manager);
	for (int i = 0; i < ctx->output_count; i++) {
		if (ctx->outputs[i].output) wl_output_destroy(ctx->outputs[i].output);
	}
	if (ctx->shm) wl_shm_destroy(ctx->shm);
	if (ctx->registry) wl_registry_destroy(ctx->registry);
	if (ctx->display) {
		flush_display(ctx->display);
		wl_display_disconnect(ctx->display);
	}
	if (ctx->mapping) munmap(ctx->mapping, ctx->mapping_size);
	if (ctx->fd >= 0) close(ctx->fd);
	free(ctx);
}

int vamp_wl_capture_width(vamp_wl_capture *ctx) { return ctx ? ctx->width : 0; }
int vamp_wl_capture_height(vamp_wl_capture *ctx) { return ctx ? ctx->height : 0; }

int vamp_wl_capture_frame(vamp_wl_capture *ctx, void *destination, size_t size, int timeout_ms) {
	if (!ctx || !ctx->session || !ctx->buffer || !ctx->mapping || !destination) return 0;
	if (ctx->stopped || ctx->resized) return 0;
	size_t needed = (size_t)ctx->width * (size_t)ctx->height * 4u;
	if (size < needed) return 0;
	ctx->frame_ready = 0;
	ctx->frame_failed = 0;
	ctx->frame_damaged = 0;
	struct ext_image_copy_capture_frame_v1 *frame =
		ext_image_copy_capture_session_v1_create_frame(ctx->session);
	if (!frame) return 0;
	ext_image_copy_capture_frame_v1_add_listener(frame, &frame_listener, ctx);
	ext_image_copy_capture_frame_v1_attach_buffer(frame, ctx->buffer);
	ext_image_copy_capture_frame_v1_damage_buffer(frame, 0, 0, ctx->width, ctx->height);
	ext_image_copy_capture_frame_v1_capture(frame);
	if (flush_display(ctx->display) != 0) {
		ext_image_copy_capture_frame_v1_destroy(frame);
		return 0;
	}
	uint32_t deadline = monotonic_ms() + (uint32_t)(timeout_ms > 0 ? timeout_ms : 1);
	while (!ctx->frame_ready && !ctx->frame_failed && !ctx->stopped) {
		if ((int32_t)(monotonic_ms() - deadline) >= 0) break;
		if (wait_event(ctx->display, 25) < 0) break;
	}
	int ok = ctx->frame_ready && !ctx->frame_failed && !ctx->stopped && !ctx->resized;
	int result = 0;
	if (ok) {
		/* The first captured frame always carries full damage. Later frames
		 * with no damage events are identical to the previous buffer; skip
		 * copying and let the encoder stay idle on a static screen. */
		if (!ctx->frame_damaged && ctx->frames_delivered > 0) {
			result = 2;
		} else {
			memcpy(destination, ctx->mapping, needed);
			ctx->frames_delivered++;
			result = 1;
		}
	} else if (!ctx->frame_failed && !ctx->stopped && !ctx->resized) {
		/* No repaint arrived before the short poll deadline (static screen).
		 * This is not a fatal capture error; try again on the next tick. */
		result = 3;
	}
	ext_image_copy_capture_frame_v1_destroy(frame);
	if (ctx->resized) ctx->stopped = 1;
	return result;
}
