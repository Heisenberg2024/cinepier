#pragma once

// libmpv — the embeddable playback engine that powers mpv and IINA.
// Installed via Homebrew: `brew install mpv`
// (SwiftPM locates headers/libraries through pkg-config, see Package.swift.)
#include <mpv/client.h>
#include <mpv/render.h>

#include <string.h>

// Keep untrusted URL/header values out of mpv's option-string syntax.
// The synchronous command only queues the new playlist item. It does not
// wait for network I/O. Caller owns the strings until this function returns.
static inline int srv_mpv_load(mpv_handle *handle, const char *url,
                               const char **pairs, size_t count, int64_t *entry_id) {
    if (count > 32) return MPV_ERROR_INVALID_PARAMETER;
    char *keys[32];
    mpv_node values[32] = {0};
    for (size_t i = 0; i < count; ++i) {
        keys[i] = (char *)pairs[i*2];
        values[i].format = MPV_FORMAT_STRING;
        values[i].u.string = (char *)pairs[i*2+1];
    }
    mpv_node_list options = {.num = (int)count, .keys = keys, .values = values};
    mpv_node args[] = {
        {.format = MPV_FORMAT_STRING, .u.string = "loadfile"},
        {.format = MPV_FORMAT_STRING, .u.string = (char *)url},
        {.format = MPV_FORMAT_STRING, .u.string = "replace"},
        {.format = MPV_FORMAT_INT64, .u.int64 = -1},
        {.format = MPV_FORMAT_NODE_MAP, .u.list = &options}
    };
    mpv_node_list list = {.num = count ? 5 : 3, .values = args};
    mpv_node command = {.format = MPV_FORMAT_NODE_ARRAY, .u.list = &list};
    mpv_node result = {0};
    int status = mpv_command_node(handle, &command, &result);
    if (status < 0) return status;
    *entry_id = -1;
    if (result.format == MPV_FORMAT_NODE_MAP) {
        for (int i = 0; i < result.u.list->num; ++i) {
            if (!strcmp(result.u.list->keys[i], "playlist_entry_id") &&
                result.u.list->values[i].format == MPV_FORMAT_INT64)
                *entry_id = result.u.list->values[i].u.int64;
        }
    }
    mpv_free_node_contents(&result);
    if (*entry_id < 0)
        return mpv_get_property(handle, "playlist/0/id", MPV_FORMAT_INT64, entry_id);
    return 0;
}

// These are fields in a native node map, not individually addressable
// properties in mpv 0.42. Read one snapshot and leave absent fields at -1.
static inline void srv_mpv_cache_bytes(mpv_handle *handle, int64_t *forward, int64_t *total) {
    mpv_node node = {0};
    if (mpv_get_property(handle, "demuxer-cache-state", MPV_FORMAT_NODE, &node) < 0) return;
    if (node.format == MPV_FORMAT_NODE_MAP) {
        const mpv_node_list *map = node.u.list;
        for (int i = 0; i < map->num; ++i) {
            if (map->values[i].format != MPV_FORMAT_INT64) continue;
            if (!strcmp(map->keys[i], "fw-bytes")) *forward = map->values[i].u.int64;
            if (!strcmp(map->keys[i], "total-bytes")) *total = map->values[i].u.int64;
        }
    }
    mpv_free_node_contents(&node);
}
