#include "CLibMPV.h"

#include <dlfcn.h>
#include <stddef.h>
#include <string.h>

static void *reprise_gl_framework_handle = NULL;

static void *reprise_get_proc_address(void *ctx, const char *name) {
    (void)ctx;
    if (name == NULL) {
        return NULL;
    }
    if (reprise_gl_framework_handle == NULL) {
        reprise_gl_framework_handle = dlopen(
            "/System/Library/Frameworks/OpenGL.framework/OpenGL",
            RTLD_LAZY | RTLD_LOCAL
        );
    }
    if (reprise_gl_framework_handle != NULL) {
        void *sym = dlsym(reprise_gl_framework_handle, name);
        if (sym != NULL) {
            return sym;
        }
    }
    return dlsym(RTLD_DEFAULT, name);
}

int reprise_mpv_create_gl_render_context(
    mpv_handle *mpv,
    mpv_render_context **out_ctx
) {
    if (mpv == NULL || out_ctx == NULL) {
        return MPV_ERROR_INVALID_PARAMETER;
    }

    mpv_opengl_init_params gl_init_params = {
        .get_proc_address = reprise_get_proc_address,
        .get_proc_address_ctx = NULL
    };

    int advanced = 0;
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL },
        { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init_params },
        { MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    return mpv_render_context_create(out_ctx, mpv, params);
}

int reprise_mpv_create_sw_render_context(
    mpv_handle *mpv,
    mpv_render_context **out_ctx
) {
    if (mpv == NULL || out_ctx == NULL) {
        return MPV_ERROR_INVALID_PARAMETER;
    }

    int advanced = 0;
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_SW },
        { MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    return mpv_render_context_create(out_ctx, mpv, params);
}

int reprise_mpv_render_gl(
    mpv_render_context *ctx,
    int fbo,
    int width,
    int height,
    int flip_y
) {
    if (ctx == NULL || width <= 0 || height <= 0) {
        return MPV_ERROR_INVALID_PARAMETER;
    }

    mpv_opengl_fbo gl_fbo = {
        .fbo = fbo,
        .w = width,
        .h = height,
        .internal_format = 0
    };
    int flip = flip_y ? 1 : 0;
    int block_for_target_time = 0;

    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_OPENGL_FBO, &gl_fbo },
        { MPV_RENDER_PARAM_FLIP_Y, &flip },
        { MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    return mpv_render_context_render(ctx, params);
}

int reprise_mpv_render_sw(
    mpv_render_context *ctx,
    int width,
    int height,
    const char *format,
    size_t stride,
    void *pixels
) {
    if (ctx == NULL || width <= 0 || height <= 0 || format == NULL || pixels == NULL) {
        return MPV_ERROR_INVALID_PARAMETER;
    }

    int size[2] = { width, height };
    size_t stride_val = stride;

    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_SW_SIZE, size },
        { MPV_RENDER_PARAM_SW_FORMAT, (void *)format },
        { MPV_RENDER_PARAM_SW_STRIDE, &stride_val },
        { MPV_RENDER_PARAM_SW_POINTER, pixels },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    return mpv_render_context_render(ctx, params);
}

mpv_format reprise_mpv_node_format(const mpv_node *node) {
    return node ? node->format : MPV_FORMAT_NONE;
}

const char *reprise_mpv_node_string(const mpv_node *node) {
    if (node == NULL || node->format != MPV_FORMAT_STRING) {
        return NULL;
    }
    return node->u.string;
}

int64_t reprise_mpv_node_int64(const mpv_node *node) {
    if (node == NULL) {
        return 0;
    }
    if (node->format == MPV_FORMAT_INT64) {
        return node->u.int64;
    }
    if (node->format == MPV_FORMAT_DOUBLE) {
        return (int64_t)node->u.double_;
    }
    return 0;
}

double reprise_mpv_node_double(const mpv_node *node) {
    if (node == NULL) {
        return 0.0;
    }
    if (node->format == MPV_FORMAT_DOUBLE) {
        return node->u.double_;
    }
    if (node->format == MPV_FORMAT_INT64) {
        return (double)node->u.int64;
    }
    return 0.0;
}

bool reprise_mpv_node_flag(const mpv_node *node) {
    if (node == NULL || node->format != MPV_FORMAT_FLAG) {
        return false;
    }
    return node->u.flag != 0;
}

int reprise_mpv_node_list_count(const mpv_node *node) {
    if (node == NULL) {
        return 0;
    }
    if ((node->format == MPV_FORMAT_NODE_ARRAY || node->format == MPV_FORMAT_NODE_MAP) &&
        node->u.list != NULL) {
        return node->u.list->num;
    }
    return 0;
}

const mpv_node *reprise_mpv_node_list_value_at(const mpv_node *node, int index) {
    if (node == NULL || index < 0) {
        return NULL;
    }
    if ((node->format == MPV_FORMAT_NODE_ARRAY || node->format == MPV_FORMAT_NODE_MAP) &&
        node->u.list != NULL &&
        index < node->u.list->num) {
        return &node->u.list->values[index];
    }
    return NULL;
}

const char *reprise_mpv_node_list_key_at(const mpv_node *node, int index) {
    if (node == NULL || index < 0) {
        return NULL;
    }
    if (node->format == MPV_FORMAT_NODE_MAP &&
        node->u.list != NULL &&
        node->u.list->keys != NULL &&
        index < node->u.list->num) {
        return node->u.list->keys[index];
    }
    return NULL;
}

mpv_format reprise_mpv_event_property_format(const mpv_event_property *prop) {
    return prop ? prop->format : MPV_FORMAT_NONE;
}

const char *reprise_mpv_event_property_string(const mpv_event_property *prop) {
    if (prop == NULL || prop->data == NULL || prop->format != MPV_FORMAT_STRING) {
        return NULL;
    }
    const char *const *str_ptr = (const char *const *)prop->data;
    return *str_ptr;
}

bool reprise_mpv_event_property_flag(const mpv_event_property *prop, bool *out_value) {
    if (prop == NULL || prop->data == NULL || prop->format != MPV_FORMAT_FLAG || out_value == NULL) {
        return false;
    }
    *out_value = (*(const int *)prop->data) != 0;
    return true;
}

bool reprise_mpv_event_property_int64(const mpv_event_property *prop, int64_t *out_value) {
    if (prop == NULL || prop->data == NULL || prop->format != MPV_FORMAT_INT64 || out_value == NULL) {
        return false;
    }
    *out_value = *(const int64_t *)prop->data;
    return true;
}

bool reprise_mpv_event_property_double(const mpv_event_property *prop, double *out_value) {
    if (prop == NULL || prop->data == NULL || prop->format != MPV_FORMAT_DOUBLE || out_value == NULL) {
        return false;
    }
    *out_value = *(const double *)prop->data;
    return true;
}

const mpv_node *reprise_mpv_event_property_node(const mpv_event_property *prop) {
    if (prop == NULL || prop->data == NULL || prop->format != MPV_FORMAT_NODE) {
        return NULL;
    }
    return (const mpv_node *)prop->data;
}

int reprise_mpv_event_end_file_reason(const mpv_event *event) {
    if (event == NULL || event->event_id != MPV_EVENT_END_FILE || event->data == NULL) {
        return -1;
    }
    const mpv_event_end_file *ef = (const mpv_event_end_file *)event->data;
    return (int)ef->reason;
}

int reprise_mpv_event_end_file_error(const mpv_event *event) {
    if (event == NULL || event->event_id != MPV_EVENT_END_FILE || event->data == NULL) {
        return 0;
    }
    const mpv_event_end_file *ef = (const mpv_event_end_file *)event->data;
    return ef->error;
}

const char *reprise_mpv_event_log_prefix(const mpv_event *event) {
    if (event == NULL || event->event_id != MPV_EVENT_LOG_MESSAGE || event->data == NULL) {
        return NULL;
    }
    return ((const mpv_event_log_message *)event->data)->prefix;
}

const char *reprise_mpv_event_log_level(const mpv_event *event) {
    if (event == NULL || event->event_id != MPV_EVENT_LOG_MESSAGE || event->data == NULL) {
        return NULL;
    }
    return ((const mpv_event_log_message *)event->data)->level;
}

const char *reprise_mpv_event_log_text(const mpv_event *event) {
    if (event == NULL || event->event_id != MPV_EVENT_LOG_MESSAGE || event->data == NULL) {
        return NULL;
    }
    return ((const mpv_event_log_message *)event->data)->text;
}
