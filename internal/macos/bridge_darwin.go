//go:build darwin

package macos

/*
#cgo CFLAGS: -x objective-c -fblocks -fobjc-arc
#cgo LDFLAGS: -framework AppKit -framework ApplicationServices -framework AVFoundation -framework Carbon -framework ColorSync -framework CoreGraphics -framework CoreFoundation -framework IOBluetooth -framework IOKit -framework LocalAuthentication -framework QuartzCore -framework ServiceManagement
#include <stdlib.h>
#include "bridge.h"
*/
import "C"

import (
	"context"
	"errors"
	"log/slog"
	"time"
	"unsafe"
)

type MenuAction int

const (
	MenuEnable          MenuAction = C.ACU_MENU_ENABLE
	MenuTest            MenuAction = C.ACU_MENU_TEST
	MenuDiagnostics     MenuAction = C.ACU_MENU_DIAGNOSTICS
	MenuQuit            MenuAction = C.ACU_MENU_QUIT
	MenuKeepAwake       MenuAction = C.ACU_MENU_KEEP_AWAKE
	MenuLidConfig       MenuAction = C.ACU_MENU_LID_CONFIGURATION
	MenuBluetooth       MenuAction = C.ACU_MENU_BLUETOOTH_CONFIGURATION
	MenuClamshell       MenuAction = C.ACU_MENU_CLAMSHELL
	MenuClamshellRemove MenuAction = C.ACU_MENU_CLAMSHELL_REMOVE
)

type PreflightFailures uint32

const (
	FailureAccessibility PreflightFailures = C.ACU_PREFLIGHT_ACCESSIBILITY
	FailureListenEvents  PreflightFailures = C.ACU_PREFLIGHT_LISTEN_EVENTS
	FailurePostEvents    PreflightFailures = C.ACU_PREFLIGHT_POST_EVENTS
	FailureAuth          PreflightFailures = C.ACU_PREFLIGHT_AUTH
	FailureDisplay       PreflightFailures = C.ACU_PREFLIGHT_DISPLAY
	FailureSessionLocked PreflightFailures = C.ACU_PREFLIGHT_SESSION_LOCKED
)

var (
	menuEvents                = make(chan MenuAction, 8)
	guardianEnter             = make(chan struct{}, 1)
	tapDegraded               = make(chan struct{}, 1)
	physicalActivity          = make(chan struct{}, 1)
	lidAngleChanged           = make(chan struct{}, 1)
	sessionLockEvents         = make(chan string, 4)
	bluetoothDisconnectEvents = make(chan string, 8)
	bluetoothConnectionEvents = make(chan string, 8)
	powerReconfigure          = make(chan struct{}, 1)
)

//export acuMenuAction
func acuMenuAction(action C.int) {
	select {
	case menuEvents <- MenuAction(action):
	default:
	}
}

//export acuGuardianEnter
func acuGuardianEnter() {
	select {
	case guardianEnter <- struct{}{}:
	default:
	}
}

//export acuTapDegraded
func acuTapDegraded() {
	select {
	case tapDegraded <- struct{}{}:
	default:
	}
}

//export acuPhysicalActivity
func acuPhysicalActivity() {
	select {
	case physicalActivity <- struct{}{}:
	default:
	}
}

//export acuLidAngleChanged
func acuLidAngleChanged() {
	select {
	case lidAngleChanged <- struct{}{}:
	default:
	}
}

//export acuSessionLockEvent
func acuSessionLockEvent(source *C.char) {
	value := C.GoString(source)
	slog.Info("native session notification", "source", value)
	select {
	case sessionLockEvents <- value:
	default:
	}
}

//export acuBluetoothDisconnected
func acuBluetoothDisconnected(address *C.char) {
	if address == nil {
		return
	}
	value := C.GoString(address)
	select {
	case bluetoothDisconnectEvents <- value:
	default:
	}
}

//export acuBluetoothConnectionChanged
func acuBluetoothConnectionChanged(address *C.char) {
	if address == nil {
		return
	}
	select {
	case bluetoothConnectionEvents <- C.GoString(address):
	default:
	}
}

func BluetoothConnectionEvents() <-chan string {
	return bluetoothConnectionEvents
}

//export acuPowerReconfigure
func acuPowerReconfigure() {
	select {
	case powerReconfigure <- struct{}{}:
	default:
	}
}

func InitMenu() error {
	if C.acu_init_menu() == 0 {
		return errors.New("menu initialization failed")
	}
	return nil
}

func MenuEvents() <-chan MenuAction {
	return menuEvents
}

func GuardianEnterEvents() <-chan struct{} {
	return guardianEnter
}

func TapDegradedEvents() <-chan struct{} {
	return tapDegraded
}

func PhysicalActivityEvents() <-chan struct{} {
	return physicalActivity
}

func LidAngleChangedEvents() <-chan struct{} {
	return lidAngleChanged
}

func SessionLockEvents() <-chan string {
	return sessionLockEvents
}

func BluetoothDisconnectEvents() <-chan string {
	return bluetoothDisconnectEvents
}

func PowerReconfigureEvents() <-chan struct{} {
	return powerReconfigure
}

func RunApp() {
	C.acu_run_app()
}

func StopApp() {
	C.acu_stop_app()
}

func Localized(key string) string {
	cKey := C.CString(key)
	defer C.free(unsafe.Pointer(cKey))

	value := C.acu_localized_string(cKey)
	if value == nil {
		return key
	}
	defer C.free(unsafe.Pointer(value))
	return C.GoString(value)
}

func SetMenuState(state string) {
	value := C.CString(state)
	defer C.free(unsafe.Pointer(value))
	C.acu_set_menu_state(value)
}

func SetKeepAwakeActive(active bool) {
	var value C.int
	if active {
		value = 1
	}
	C.acu_set_keep_awake_active(value)
}

func ShowAlert(title, message string, confirm bool) bool {
	cTitle := C.CString(title)
	cMessage := C.CString(message)
	defer C.free(unsafe.Pointer(cTitle))
	defer C.free(unsafe.Pointer(cMessage))

	var needsConfirm C.int
	if confirm {
		needsConfirm = 1
	}
	return C.acu_show_alert(cTitle, cMessage, needsConfirm) != 0
}

func ShowPreflightAlert(
	title, message string,
	failures PreflightFailures,
) {
	cTitle := C.CString(title)
	cMessage := C.CString(message)
	defer C.free(unsafe.Pointer(cTitle))
	defer C.free(unsafe.Pointer(cMessage))

	C.acu_show_preflight_alert(
		cTitle,
		cMessage,
		C.uint32_t(failures),
	)
}

func Preflight(requestPermissions bool) PreflightFailures {
	var request C.int
	if requestPermissions {
		request = 1
	}
	return PreflightFailures(C.acu_preflight(request))
}

func PreflightKeepAwake(requestPermissions bool) PreflightFailures {
	var request C.int
	if requestPermissions {
		request = 1
	}
	return PreflightFailures(C.acu_preflight_keep_awake(request))
}

func ManagedPolicyDetected() bool {
	return C.acu_managed_policy_status() != 0
}

func SessionLocked() bool {
	return C.acu_session_locked() != 0
}

type LidAutomationConfig struct {
	Enabled        bool
	ThresholdAngle float64
}

func CurrentLidAutomationConfig() LidAutomationConfig {
	return LidAutomationConfig{
		Enabled:        C.acu_lid_automation_enabled() != 0,
		ThresholdAngle: float64(C.acu_lid_angle_threshold()),
	}
}

func ReadLidAngle() (float64, bool) {
	var angle C.double
	if C.acu_read_lid_angle(&angle) == 0 {
		return 0, false
	}
	return float64(angle), true
}

func HasExternalDisplay() bool {
	return C.acu_has_external_display() != 0
}

func StartInputGuard(marker uint64) error {
	if C.acu_start_input_guard(C.uint64_t(marker)) == 0 {
		return errors.New("event tap unavailable")
	}
	return nil
}

func StopInputGuard() {
	C.acu_stop_input_guard()
}

func SetInputAuthenticationMode(enabled bool) {
	var value C.int
	if enabled {
		value = 1
	}
	C.acu_set_input_authentication_mode(value)
}

func ShowShields() error {
	if C.acu_show_shields() == 0 {
		return errors.New("no displays available")
	}
	return nil
}

func HideShields() {
	C.acu_hide_shields()
}

func SetShieldAuthenticationMode(enabled bool) {
	var value C.int
	if enabled {
		value = 1
	}
	C.acu_set_shield_authentication_mode(value)
}

func SetShieldCountdown(seconds int) {
	C.acu_set_shield_countdown(C.int(seconds))
}

func ShowInputGuardFailure() {
	C.acu_show_input_guard_failure()
}

func IdleDuration() time.Duration {
	seconds := float64(C.acu_idle_seconds())
	return time.Duration(seconds * float64(time.Second))
}

func NudgeCursor(distance float64, restoreDelay time.Duration, marker uint64) error {
	delayMS := restoreDelay.Milliseconds()
	if C.acu_nudge_cursor(
		C.double(distance),
		C.int(delayMS),
		C.uint64_t(marker),
	) == 0 {
		return errors.New("cursor nudge failed")
	}
	return nil
}

func Authenticate() (bool, error) {
	result := C.acu_authenticate()
	if result < 0 {
		return false, errors.New("device owner authentication unavailable")
	}
	return result > 0, nil
}

func SavePowerSettings() bool {
	return C.acu_save_power_settings() != 0
}

// SaveExternalPowerSettings dims external displays only, leaving the built-in
// display untouched. Test-only.
func SaveExternalPowerSettings() bool {
	return C.acu_save_external_power_settings() != 0
}

func RestorePowerSettings() bool {
	return C.acu_restore_power_settings() != 0
}

// RestorePersistedPowerSettings restores brightness recorded by a previous
// process (Guardian killed, crash, restart) from persisted state.
func RestorePersistedPowerSettings() bool {
	return C.acu_restore_persisted_power_settings() != 0
}

// HasPersistedPowerSettings reports whether persisted dimmed display records
// are waiting to be restored.
func HasPersistedPowerSettings() bool {
	return C.acu_has_persisted_power_settings() != 0
}

// IdleDimmingEnabled reports whether Guardian should dim displays after idle
// time during simulated lock screen protection.
func IdleDimmingEnabled() bool {
	return C.acu_idle_dimming_enabled() != 0
}

// SetIdleDimmingEnabled updates the idle display dimming preference.
func SetIdleDimmingEnabled(enabled bool) {
	value := C.int(0)
	if enabled {
		value = 1
	}
	C.acu_set_idle_dimming_enabled(value)
}

// DDCChecksum computes the DDC/CI XOR checksum over data with the given base.
func DDCChecksum(base uint8, data []byte) uint8 {
	if len(data) == 0 {
		return base
	}
	cdata := C.CBytes(data)
	defer C.free(cdata)
	return uint8(C.acu_ddc_checksum(C.uint8_t(base),
		(*C.uint8_t)(cdata), C.uint32_t(len(data))))
}

// OnlineDisplayIDs returns the IDs of currently online displays.
func OnlineDisplayIDs() []uint32 {
	var ids [16]C.uint32_t
	count := C.acu_online_display_ids(&ids[0], 16)
	result := make([]uint32, int(count))
	for i := range result {
		result[i] = uint32(ids[i])
	}
	return result
}

func DisplayIsBuiltin(displayID uint32) bool {
	return C.acu_display_is_builtin(C.uint32_t(displayID)) != 0
}

// DDCProbe reads the brightness (VCP 0x10, falling back to 0x83) of a display over DDC.
// It does not change brightness.
func DDCProbe(displayID uint32) (current uint16, maximum uint16, ok bool) {
	var cCurrent C.uint16_t
	var cMaximum C.uint16_t
	result := C.acu_ddc_probe(C.uint32_t(displayID), &cCurrent, &cMaximum)
	return uint16(cCurrent), uint16(cMaximum), result != 0
}

// DDCSetBrightness writes the brightness (VCP 0x10, falling back to 0x83) of a display over DDC.
func DDCSetBrightness(displayID uint32, value uint16) bool {
	return C.acu_ddc_set_brightness(C.uint32_t(displayID),
		C.uint16_t(value)) != 0
}

// DMSupportsBrightness reports whether DisplayManagement can control the
// display's brightness.
func DMSupportsBrightness(displayID uint32) bool {
	return C.acu_dm_supports(C.uint32_t(displayID)) != 0
}

// DMSetBrightness sets brightness via DisplayManagement (0..1).
func DMSetBrightness(displayID uint32, value float32) bool {
	return C.acu_dm_set(C.uint32_t(displayID), C.float(value)) != 0
}

// DMGetBrightness reads brightness via DisplayManagement (0..1).
func DMGetBrightness(displayID uint32) (float32, bool) {
	var v C.float
	ok := C.acu_dm_get(C.uint32_t(displayID), &v)
	return float32(v), ok != 0
}

// KeepAwakePersisted 返回防锁屏是否被用户持久化开启（跨进程重启保存）。
func KeepAwakePersisted() bool {
	return C.acu_keep_awake_persisted() != 0
}

func SetKeepAwakePersisted(enabled bool) {
	var value C.int
	if enabled {
		value = 1
	}
	C.acu_set_keep_awake_persisted(value)
}

func BluetoothPresenceEnabled() bool {
	return C.acu_bluetooth_presence_enabled() != 0
}

func SetBluetoothPresenceEnabled(enabled bool) {
	var value C.int
	if enabled {
		value = 1
	}
	C.acu_set_bluetooth_presence_enabled(value)
}

func SetBluetoothPresenceStatus(status string) {
	cStatus := C.CString(status)
	defer C.free(unsafe.Pointer(cStatus))
	C.acu_set_bluetooth_presence_status(cStatus)
}

func BluetoothPresenceAddress() string {
	value := C.acu_bluetooth_presence_address()
	if value == nil {
		return ""
	}
	defer C.free(unsafe.Pointer(value))
	return C.GoString(value)
}

// BluetoothConnectionStatus returns -1 when the paired device is unavailable,
// 0 when it is disconnected, and 1 when a baseband connection exists.
func BluetoothConnectionStatus(address string) int {
	cAddress := C.CString(address)
	defer C.free(unsafe.Pointer(cAddress))
	return int(C.acu_bluetooth_connection_status(cAddress))
}

func ConnectBluetoothDevice(address string) {
	cAddress := C.CString(address)
	defer C.free(unsafe.Pointer(cAddress))
	C.acu_bluetooth_connect(cAddress)
}

func SetBluetoothDisconnectWatch(address string) bool {
	cAddress := C.CString(address)
	defer C.free(unsafe.Pointer(cAddress))
	return C.acu_set_bluetooth_disconnect_watch(cAddress) != 0
}

//export acuLog
func acuLog(level C.int, message *C.char) {
	slog.Log(context.Background(), slog.Level(level), C.GoString(message), "component", "macos")
}

// GammaWhiteLevel reads the mean RGB output at the end of the gamma table.
// Used by hardware smoke tests to check software dimming and restoration.
func GammaWhiteLevel(displayID uint32) (float32, bool) {
	var value C.float
	ok := C.acu_gamma_white_level(C.uint32_t(displayID), &value)
	return float32(value), ok != 0
}

func SetClamshellActive(active bool) {
	var value C.int
	if active {
		value = 1
	}
	C.acu_set_clamshell_active(value)
}

// ShowConfirmation displays a confirmation with a specific affirmative button.
func ShowConfirmation(title, message, button string) bool {
	cTitle, cMessage, cButton := C.CString(title), C.CString(message), C.CString(button)
	defer C.free(unsafe.Pointer(cTitle))
	defer C.free(unsafe.Pointer(cMessage))
	defer C.free(unsafe.Pointer(cButton))
	return C.acu_show_confirmation(cTitle, cMessage, cButton) != 0
}

func ClamshellPersisted() bool { return C.acu_clamshell_persisted() != 0 }
func SetClamshellPersisted(enabled bool) {
	var value C.int
	if enabled {
		value = 1
	}
	C.acu_set_clamshell_persisted(value)
}
