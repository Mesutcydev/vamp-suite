#ifndef VAMP_WAYLAND_BACKEND_H
#define VAMP_WAYLAND_BACKEND_H

#include <stddef.h>
#include <stdint.h>

typedef struct vamp_wl_input vamp_wl_input;
typedef struct vamp_wl_capture vamp_wl_capture;

vamp_wl_input *vamp_wl_input_open(void);
void vamp_wl_input_close(vamp_wl_input *ctx);
int vamp_wl_input_pointer_abs(vamp_wl_input *ctx, double x, double y, double extent_w, double extent_h);
int vamp_wl_input_pointer_rel(vamp_wl_input *ctx, double dx, double dy);
int vamp_wl_input_pointer_button(vamp_wl_input *ctx, uint32_t button, int down);
int vamp_wl_input_pointer_scroll(vamp_wl_input *ctx, double dx, double dy, int precise);
int vamp_wl_input_key(vamp_wl_input *ctx, uint32_t key, int down);
int vamp_wl_input_modifiers(vamp_wl_input *ctx, int shift, int ctrl, int alt);
int vamp_wl_input_text(vamp_wl_input *ctx, const char *utf8, int length);
int vamp_wl_input_flush(vamp_wl_input *ctx);

vamp_wl_capture *vamp_wl_capture_open(const char *output_name, const char *toplevel_id,
                                      int paint_cursor, char *error, size_t error_size);
void vamp_wl_capture_close(vamp_wl_capture *ctx);
int vamp_wl_capture_width(vamp_wl_capture *ctx);
int vamp_wl_capture_height(vamp_wl_capture *ctx);
int vamp_wl_capture_frame(vamp_wl_capture *ctx, void *destination, size_t size, int timeout_ms);

#endif
