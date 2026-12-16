#ifndef ACU_BRIDGE_H
#define ACU_BRIDGE_H

#include <stdint.h>

enum {
    ACU_MENU_ENABLE = 1,
    ACU_MENU_TEST = 2,
    ACU_MENU_DIAGNOSTICS = 3,
    ACU_MENU_QUIT = 4,
    ACU_MENU_KEEP_AWAKE = 5,
    ACU_MENU_LID_CONFIGURATION = 6,
    ACU_MENU_BLUETOOTH_CONFIGURATION = 7,
    ACU_MENU_CLAMSHELL = 8,
    ACU_MENU_CLAMSHELL_REMOVE = 9,
};

enum {
    ACU_PREFLIGHT_ACCESSIBILITY = 1 << 0,
    ACU_PREFLIGHT_LISTEN_EVENTS = 1 << 1,
    ACU_PREFLIGHT_POST_EVENTS = 1 << 2,
    ACU_PREFLIGHT_AUTH = 1 << 3,
    ACU_PREFLIGHT_DISPLAY = 1 << 4,
    ACU_PREFLIGHT_SESSION_LOCKED = 1 << 5,
};

int acu_init_menu(void);
void acu_run_app(void);
void acu_stop_app(void);
char *acu_localized_string(const char *key);
void acu_set_menu_state(const char *state);
void acu_set_keep_awake_active(int active);
void acu_set_clamshell_active(int active);
int acu_show_alert(const char *title, const char *message, int confirm);
int acu_show_confirmation(const char *title, const char *message, const char *button);
void acu_show_preflight_alert(const char *title,
                              const char *message,
                              uint32_t failures);

int acu_preflight(int request_permissions);
int acu_preflight_keep_awake(int request_permissions);
int acu_managed_policy_status(void);
int acu_session_locked(void);
int acu_lid_automation_enabled(void);
double acu_lid_angle_threshold(void);
int acu_read_lid_angle(double *angle);
int acu_has_external_display(void);

int acu_start_input_guard(uint64_t marker);
void acu_stop_input_guard(void);
void acu_set_input_authentication_mode(int enabled);

int acu_show_shields(void);
void acu_hide_shields(void);
void acu_set_shield_authentication_mode(int enabled);
void acu_set_shield_countdown(int seconds);
void acu_show_input_guard_failure(void);

double acu_idle_seconds(void);
int acu_nudge_cursor(double distance, int restore_delay_ms, uint64_t marker);
int acu_authenticate(void);

int acu_save_power_settings(void);
int acu_save_external_power_settings(void);
int acu_restore_power_settings(void);
int acu_restore_persisted_power_settings(void);
int acu_has_persisted_power_settings(void);
int acu_idle_dimming_enabled(void);
void acu_set_idle_dimming_enabled(int enabled);
uint8_t acu_ddc_checksum(uint8_t base, const uint8_t *data, uint32_t count);
int acu_ddc_probe(uint32_t display_id, uint16_t *current, uint16_t *maximum);
int acu_ddc_set_brightness(uint32_t display_id, uint16_t value);
int acu_dm_supports(uint32_t display_id);
int acu_dm_set(uint32_t display_id, float value);
int acu_dm_get(uint32_t display_id, float *value);
uint32_t acu_online_display_ids(uint32_t *ids, uint32_t max_count);
int acu_display_is_builtin(uint32_t display_id);
int acu_gamma_white_level(uint32_t display_id, float *value);

int acu_clamshell_persisted(void);
void acu_set_clamshell_persisted(int enabled);
int acu_keep_awake_persisted(void);
void acu_set_keep_awake_persisted(int enabled);

int acu_bluetooth_presence_enabled(void);
void acu_set_bluetooth_presence_enabled(int enabled);
void acu_set_bluetooth_presence_status(const char *status);
char *acu_bluetooth_presence_address(void);
int acu_bluetooth_connection_status(const char *address);
void acu_bluetooth_connect(const char *address);
int acu_set_bluetooth_disconnect_watch(const char *address);

void acuMenuAction(int action);
void acuGuardianEnter(void);
void acuTapDegraded(void);
void acuPhysicalActivity(void);
void acuLidAngleChanged(void);
void acuSessionLockEvent(char *source);
void acuLog(int level, char *message);
void acuBluetoothDisconnected(char *address);
void acuBluetoothConnectionChanged(char *address);
void acuPowerReconfigure(void);

#endif
