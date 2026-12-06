#ifndef TACHYON_CORE_H
#define TACHYON_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

const char *tachyon_core_version(void);
char *tachyon_core_last_error(void);
void tachyon_core_string_free(char *ptr);
int32_t tachyon_core_check(const char *config_json);
int32_t tachyon_core_start(const char *config_json, int32_t tun_fd);
int32_t tachyon_core_reload(const char *config_json);
int32_t tachyon_core_stop(void);
int32_t tachyon_core_is_running(void);
int32_t tachyon_core_set_network_state(const char *json);
int32_t tachyon_core_set_uid_packages(const char *json);
int32_t tachyon_core_apply_delta(
    const uint8_t *base,
    size_t base_len,
    const uint8_t *patch,
    size_t patch_len,
    uint8_t **out_ptr,
    size_t *out_len
);
void tachyon_core_bytes_free(uint8_t *ptr, size_t len);
char *tachyon_core_fetch_subscription(
    const char *url,
    const char *custom_ua,
    int32_t send_hwid,
    const char *custom_hwid,
    int32_t insecure
);
char *tachyon_core_parse_subscription(const char *payload);

#ifdef __cplusplus
}
#endif

#endif /* TACHYON_CORE_H */
