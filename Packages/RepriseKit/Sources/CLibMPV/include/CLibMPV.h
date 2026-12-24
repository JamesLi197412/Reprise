#ifndef CLIBMPV_H
#define CLIBMPV_H

#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Creates a libmpv OpenGL render context using macOS OpenGL.framework symbol lookup.
/// Returns 0 on success or an mpv_error (< 0) on failure.
int reprise_mpv_create_gl_render_context(
    mpv_handle *mpv,
    mpv_render_context **out_ctx
);

/// Creates a libmpv software bitmap render context (diagnostic/fallback path).
/// Returns 0 on success or an mpv_error (< 0) on failure.
int reprise_mpv_create_sw_render_context(
    mpv_handle *mpv,
    mpv_render_context **out_ctx
);

/// Renders a single frame into the currently bound OpenGL framebuffer object.
int reprise_mpv_render_gl(
    mpv_render_context *ctx,
    int fbo,
    int width,
    int height,
    int flip_y
);

/// Renders a single frame into a tightly-packed BGRA/RGBA memory buffer.
int reprise_mpv_render_sw(
    mpv_render_context *ctx,
    int width,
    int height,
    const char *format,
    size_t stride,
    void *pixels
);

/// Safe mpv_node value accessors avoiding C union ergonomics in Swift 6.
mpv_format reprise_mpv_node_format(const mpv_node *node);
const char *reprise_mpv_node_string(const mpv_node *node);
int64_t reprise_mpv_node_int64(const mpv_node *node);
double reprise_mpv_node_double(const mpv_node *node);
bool reprise_mpv_node_flag(const mpv_node *node);
int reprise_mpv_node_list_count(const mpv_node *node);
const mpv_node *reprise_mpv_node_list_value_at(const mpv_node *node, int index);
const char *reprise_mpv_node_list_key_at(const mpv_node *node, int index);

/// Safe mpv_event_property accessors.
mpv_format reprise_mpv_event_property_format(const mpv_event_property *prop);
const char *reprise_mpv_event_property_string(const mpv_event_property *prop);
bool reprise_mpv_event_property_flag(const mpv_event_property *prop, bool *out_value);
bool reprise_mpv_event_property_int64(const mpv_event_property *prop, int64_t *out_value);
bool reprise_mpv_event_property_double(const mpv_event_property *prop, double *out_value);
const mpv_node *reprise_mpv_event_property_node(const mpv_event_property *prop);

/// Safe mpv_event_end_file accessor.
int reprise_mpv_event_end_file_reason(const mpv_event *event);
int reprise_mpv_event_end_file_error(const mpv_event *event);

/// Safe mpv_event_log_message accessors.
const char *reprise_mpv_event_log_prefix(const mpv_event *event);
const char *reprise_mpv_event_log_level(const mpv_event *event);
const char *reprise_mpv_event_log_text(const mpv_event *event);

#ifdef __cplusplus
}
#endif

#endif /* CLIBMPV_H */
