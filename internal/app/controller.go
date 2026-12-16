package app

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"math"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/rectcircle/acu/internal/clamshell"
	"github.com/rectcircle/acu/internal/ipc"
	"github.com/rectcircle/acu/internal/macos"
)

type guardianMode string

const (
	guardianModeProtection    guardianMode = "protection"
	guardianModeKeepAwake     guardianMode = "keep_awake"
	powerRestoreDebounceDelay              = time.Second
	powerRestoreRetryDelay                 = 2 * time.Second
	powerRestoreMaxAttempts                = 3
	sessionUnlockedEvent                   = "com.apple.screenIsUnlocked"
)

type guardianProcess struct {
	command       *exec.Cmd
	conn          *ipc.Conn
	fatalReported bool
	testMode      bool
	mode          guardianMode
}

type childEvent struct {
	child   *guardianProcess
	message ipc.Message
	err     error
	exited  bool
}

type Controller struct {
	clamshellActive                 bool
	clamshellRecoveryPending        bool
	clamshellStarting               bool
	clamshellOwnedAwake             bool
	child                           *guardianProcess
	childEvents                     chan childEvent
	quitWhenDisabled                bool
	keepAwakeRequested              bool
	pendingProtection               bool
	pendingProtectionTimeout        int
	lidAutomation                   *lidAutomation
	bluetoothPresence               *bluetoothPresenceAutomation
	bluetoothStatus                 string
	bluetoothDisconnectWatchAddress string
	bluetoothDisconnectWatchActive  bool
	powerRestoreAttempts            int
	powerRestoreReason              string
}

func Run() (runErr error) {
	defer func() {
		if runErr != nil {
			slog.Error("controller failed", "error", runErr)
		}
	}()
	slog.Info("controller initializing")
	if err := macos.InitMenu(); err != nil {
		return err
	}
	lidConfig := macos.CurrentLidAutomationConfig()
	controller := &Controller{
		childEvents: make(chan childEvent, 16),
		lidAutomation: newLidAutomation(
			lidConfig.Enabled,
			lidConfig.ThresholdAngle,
		),
		bluetoothPresence: newBluetoothPresenceAutomation(
			macos.BluetoothPresenceEnabled(),
		),
	}
	if macos.SessionLocked() {
		controller.lidAutomation.suppressUntilReopened()
	}
	// A previous Guardian may have been killed while displays were dimmed;
	// restore from persisted state before anything else touches brightness.
	if !macos.RestorePersistedPowerSettings() {
		slog.Warn("persisted dimmed displays not fully restored")
	}
	if clamshell.Pending() {
		if err := clamshell.Set(false); err != nil {
			macos.ShowAlert(text("clamshell.error"), text("clamshell.recovery")+"\n"+err.Error(), false)
			controller.clamshellRecoveryPending = true
		}
	}
	controller.updateBluetoothPresenceStatus(false, false)
	// 进程重启后，若用户之前持久化开启了防锁屏，则自动恢复。
	// 退出应用只停止本次运行，不清除用户偏好。
	if macos.KeepAwakePersisted() {
		child, err := startGuardian(controller.childEvents, guardianModeKeepAwake, 0)
		if err != nil {
			fmt.Fprintln(os.Stderr, "acu: restore persisted keep-awake:", err)
			macos.SetMenuState(text("state.keep_awake_restore_failed"))
		} else {
			controller.child = child
			controller.keepAwakeRequested = true
		}
	}
	if macos.ClamshellPersisted() && !controller.clamshellRecoveryPending {
		controller.startClamshell(false)
	}
	// Initialize all startup state before the event loop can process child events.
	go controller.loop()
	macos.RunApp()
	return nil
}

func (c *Controller) loop() {
	lidTicker := time.NewTicker(lidPollInterval)
	defer lidTicker.Stop()
	sessionLockTicker := time.NewTicker(30 * time.Second)
	defer sessionLockTicker.Stop()
	bluetoothTicker := time.NewTicker(bluetoothPresencePollInterval)
	defer bluetoothTicker.Stop()
	// Read the initial state immediately instead of waiting for the first poll.
	c.pollBluetoothPresence(time.Now())
	var bluetoothLostSince time.Time
	var bluetoothGraceElapsed <-chan time.Time
	var bluetoothConnectedSince time.Time
	var bluetoothStableElapsed <-chan time.Time
	var powerRestoreTimer *time.Timer
	var powerRestoreCh <-chan time.Time
	defer func() {
		if powerRestoreTimer != nil {
			powerRestoreTimer.Stop()
		}
	}()
	schedulePowerRestore := func(delay time.Duration, reason string, attempts int) {
		if !c.shouldSchedulePowerRestore() || !macos.HasPersistedPowerSettings() {
			return
		}
		c.powerRestoreReason = reason
		c.powerRestoreAttempts = attempts
		if powerRestoreTimer != nil {
			powerRestoreTimer.Stop()
		}
		powerRestoreTimer = time.NewTimer(delay)
		powerRestoreCh = powerRestoreTimer.C
	}
	for {
		if lostSince := c.bluetoothPresence.lostSince; lostSince != bluetoothLostSince {
			bluetoothLostSince = lostSince
			bluetoothGraceElapsed = nil
			if !lostSince.IsZero() {
				bluetoothGraceElapsed = time.After(time.Until(lostSince.Add(bluetoothPresenceLostGrace)))
			}
		}
		connectedSince := c.bluetoothPresence.connectedSince
		if c.bluetoothPresence.armed {
			connectedSince = time.Time{}
		}
		if connectedSince != bluetoothConnectedSince {
			bluetoothConnectedSince = connectedSince
			bluetoothStableElapsed = nil
			if !connectedSince.IsZero() {
				bluetoothStableElapsed = time.After(time.Until(connectedSince.Add(bluetoothPresenceReturnStable)))
			}
		}
		select {
		case action := <-macos.MenuEvents():
			slog.Info("menu action received", "action", action)
			switch action {
			case macos.MenuEnable:
				c.enable(0)
			case macos.MenuKeepAwake:
				if c.clamshellActive {
					c.clamshellError(fmt.Errorf("%s", text("clamshell.keep_required")))
					break
				}
				c.toggleKeepAwake()
			case macos.MenuClamshell:
				c.toggleClamshell()
			case macos.MenuClamshellRemove:
				c.removeClamshell()
			case macos.MenuTest:
				c.enable(30)
			case macos.MenuDiagnostics:
				c.showDiagnostics()
			case macos.MenuLidConfig:
				config := macos.CurrentLidAutomationConfig()
				c.lidAutomation.configure(
					config.Enabled,
					config.ThresholdAngle,
				)
				if config.Enabled {
					c.checkLidAutomationPreflight()
				}
			case macos.MenuBluetooth:
				c.configureBluetoothPresence()
			case macos.MenuQuit:
				c.quit()
			}
		case event := <-c.childEvents:
			wasProtected := c.pendingProtection ||
				(c.child != nil && c.child.mode == guardianModeProtection)
			c.handleChildEvent(event)
			isProtected := c.pendingProtection ||
				(c.child != nil && c.child.mode == guardianModeProtection)
			if wasProtected && !isProtected {
				c.bluetoothPresence.lastConnectTry = time.Time{}
				c.bluetoothPresence.connectedSince = time.Time{}
				c.pollBluetoothPresence(time.Now())
				schedulePowerRestore(powerRestoreDebounceDelay, "protection_ended", powerRestoreMaxAttempts)
			}
		case now := <-lidTicker.C:
			c.pollLidAutomation(now)
		case source := <-macos.SessionLockEvents():
			c.lidAutomation.suppressUntilReopened()
			if source == sessionUnlockedEvent {
				schedulePowerRestore(powerRestoreDebounceDelay, "session_unlock", powerRestoreMaxAttempts)
			}
		case <-macos.PowerReconfigureEvents():
			schedulePowerRestore(powerRestoreDebounceDelay, "display_reconfiguration", powerRestoreMaxAttempts)
		case <-powerRestoreCh:
			powerRestoreCh = nil
			if !c.shouldSchedulePowerRestore() || c.powerRestoreAttempts <= 0 {
				c.powerRestoreAttempts = 0
				continue
			}
			if macos.RestorePersistedPowerSettings() {
				slog.Info("persisted dimmed displays restored", "reason", c.powerRestoreReason)
				c.powerRestoreAttempts = 0
				continue
			}
			c.powerRestoreAttempts--
			slog.Warn("persisted dimmed displays still pending",
				"reason", c.powerRestoreReason,
				"retries_remaining", c.powerRestoreAttempts)
			if c.powerRestoreAttempts > 0 {
				powerRestoreTimer = time.NewTimer(powerRestoreRetryDelay)
				powerRestoreCh = powerRestoreTimer.C
			}
		case <-sessionLockTicker.C:
			if c.lidAutomation.enabled && macos.SessionLocked() {
				c.lidAutomation.suppressUntilReopened()
			}
		case now := <-bluetoothTicker.C:
			c.pollBluetoothPresence(now)
		case <-bluetoothGraceElapsed:
			bluetoothGraceElapsed = nil
			c.pollBluetoothPresence(time.Now())
		case <-bluetoothStableElapsed:
			bluetoothStableElapsed = nil
			c.pollBluetoothPresence(time.Now())
		case address := <-macos.BluetoothConnectionEvents():
			if strings.EqualFold(address, macos.BluetoothPresenceAddress()) {
				c.pollBluetoothPresence(time.Now())
			}
		case address := <-macos.BluetoothDisconnectEvents():
			c.handleBluetoothDisconnect(address)
		}
	}
}

func (c *Controller) configureBluetoothPresence() {
	enabled := macos.BluetoothPresenceEnabled()
	c.bluetoothPresence.configure(enabled)
	c.bluetoothStatus = ""
	c.syncBluetoothDisconnectWatch()
	c.pollBluetoothPresence(time.Now())
}

func (c *Controller) pollBluetoothPresence(now time.Time) {
	if c.bluetoothPresence == nil {
		return
	}
	if !c.bluetoothPresence.enabled {
		c.syncBluetoothDisconnectWatch()
		c.updateBluetoothPresenceStatus(false, false)
		return
	}
	address := macos.BluetoothPresenceAddress()
	if address == "" {
		c.bluetoothPresence.observeUnknown()
		c.syncBluetoothDisconnectWatch()
		c.updateBluetoothPresenceStatus(false, false)
		return
	}
	// Poll even with a watch registered so missed notifications cannot leave
	// the menu reporting a disconnected device as armed.
	status := macos.BluetoothConnectionStatus(address)
	if status < 0 {
		c.bluetoothPresence.observeUnknown()
		c.updateBluetoothPresenceStatus(false, false)
		return
	}
	c.observeBluetoothConnection(now, status == 1, address)
}

func (c *Controller) handleBluetoothDisconnect(address string) {
	if !c.bluetoothDisconnectWatchActive ||
		!strings.EqualFold(address, c.bluetoothDisconnectWatchAddress) ||
		c.bluetoothPresence == nil || (!c.bluetoothPresence.armed &&
		c.bluetoothPresence.connectedSince.IsZero()) {
		return
	}
	c.observeBluetoothConnection(time.Now(), false, address)
}

func (c *Controller) observeBluetoothConnection(
	now time.Time,
	connected bool,
	address string,
) {
	protectionActive := c.pendingProtection ||
		(c.child != nil && c.child.mode == guardianModeProtection)
	switch c.bluetoothPresence.observe(now, connected, protectionActive) {
	case bluetoothPresenceProtect:
		slog.Info("bluetooth departure triggered protection")
		c.enableProtection(0, false)
	case bluetoothPresenceConnect:
		macos.ConnectBluetoothDevice(address)
	}
	c.syncBluetoothDisconnectWatch()
	c.updateBluetoothPresenceStatus(connected, true)
}

func (c *Controller) syncBluetoothDisconnectWatch() {
	wantedAddress := ""
	if c.bluetoothPresence != nil && c.bluetoothPresence.enabled &&
		(c.bluetoothPresence.armed || !c.bluetoothPresence.connectedSince.IsZero()) {
		wantedAddress = macos.BluetoothPresenceAddress()
	}
	if strings.EqualFold(wantedAddress, c.bluetoothDisconnectWatchAddress) {
		return
	}
	if c.bluetoothDisconnectWatchAddress != "" {
		macos.SetBluetoothDisconnectWatch("")
	}
	c.bluetoothDisconnectWatchAddress = wantedAddress
	c.bluetoothDisconnectWatchActive = false
	if wantedAddress != "" {
		c.bluetoothDisconnectWatchActive =
			macos.SetBluetoothDisconnectWatch(wantedAddress)
	}
}

func (c *Controller) updateBluetoothPresenceStatus(
	connected bool,
	available bool,
) {
	key := "menu.bluetooth_presence.disabled"
	if c.bluetoothPresence != nil {
		protectionActive := c.pendingProtection ||
			(c.child != nil && c.child.mode == guardianModeProtection)
		switch c.bluetoothPresence.status(
			connected,
			available,
			protectionActive,
		) {
		case "unavailable":
			key = "menu.bluetooth_presence.unavailable"
		case "waiting_for_return":
			key = "menu.bluetooth_presence.waiting"
		case "armed":
			key = "menu.bluetooth_presence.armed"
		case "waiting_for_connection":
			key = "menu.bluetooth_presence.connecting"
		case "stabilizing":
			key = "menu.bluetooth_presence.stabilizing"
		}
	}
	if key != c.bluetoothStatus {
		c.bluetoothStatus = key
		macos.SetBluetoothPresenceStatus(text(key))
	}
}

func (c *Controller) pollLidAutomation(now time.Time) {
	if !c.lidAutomation.enabled {
		return
	}
	c.lidAutomation.observeSessionLock(macos.SessionLocked())
	if c.lidAutomation.sessionLocked {
		return
	}
	angle, ok := macos.ReadLidAngle()
	if !ok {
		return
	}
	hasExternalDisplay :=
		angle <= lidFullyClosedMaximum && macos.HasExternalDisplay()
	canProtect := c.child == nil ||
		(c.child.mode == guardianModeKeepAwake && !c.pendingProtection)
	protectionActive :=
		c.child != nil && c.child.mode == guardianModeProtection

	// 盖子角度变化 → 通知 guardian 恢复显示器亮度。
	// nudge 是合成事件（带 marker），不会触发 event callback 中的
	// acuPhysicalActivity()，因此需要 controller 通过 IPC 转发。
	if protectionActive {
		angleMoved := !c.lidAutomation.angleKnown ||
			math.Abs(angle-c.lidAutomation.lastAngle) >= lidMovementThreshold
		if angleMoved {
			if err := c.child.conn.Write(ipc.Message{Type: "activity"}); err != nil {
				slog.Warn("lid activity delivery failed", "error", err)
			}
		}
	}

	switch c.lidAutomation.observe(
		now,
		angle,
		hasExternalDisplay,
		canProtect,
		protectionActive,
	) {
	case lidActionProtect:
		slog.Info("lid automation triggered protection")
		c.enableProtection(0, false)
		if c.child == nil && !c.pendingProtection {
			c.lidAutomation.protectionFailed()
		}
	case lidActionAuthenticate:
		slog.Info("lid automation requested authentication")
		c.requestAuthentication()
	}
}

func (c *Controller) checkLidAutomationPreflight() {
	if failures := macos.Preflight(true); failures != 0 {
		slog.Warn("protection preflight failed", "failures", uint32(failures))
		macos.ShowPreflightAlert(
			text("alert.lid_automation_not_ready.title"),
			preflightMessage(failures),
			failures,
		)
	}
}

func (c *Controller) enable(timeoutSeconds int) {
	c.enableProtection(timeoutSeconds, true)
}

func (c *Controller) enableProtection(timeoutSeconds int, manual bool) {
	// Automatic attempts are best effort: a locked session or unavailable
	// permission should not leave a modal alert waiting after unlock.
	if !manual {
		if macos.SessionLocked() {
			slog.Info("automatic protection skipped: session locked")
			return
		}
	}
	if c.child != nil {
		if c.child.mode == guardianModeKeepAwake {
			c.upgradeToProtection(timeoutSeconds, manual)
		}
		return
	}
	if manual {
		macos.SetMenuState(text("state.preflighting"))
	}

	if failures := macos.Preflight(manual); failures != 0 {
		slog.Warn("protection preflight failed", "failures", uint32(failures))
		if !manual {
			return
		}
		macos.SetMenuState(text("state.start_failed"))
		macos.ShowPreflightAlert(
			text("alert.protection_enable_failed.title"),
			preflightMessage(failures),
			failures,
		)
		return
	}
	c.startProtection(timeoutSeconds)
}

func (c *Controller) upgradeToProtection(timeoutSeconds int, manual bool) {
	if c.pendingProtection {
		return
	}
	macos.SetMenuState(text("state.preflighting_protection"))
	if failures := macos.Preflight(manual); failures != 0 {
		slog.Warn("protection preflight failed", "failures", uint32(failures))
		macos.SetMenuState(text("state.keep_awake_active"))
		if !manual {
			return
		}
		macos.ShowPreflightAlert(
			text("alert.protection_enable_failed.title"),
			preflightMessage(failures),
			failures,
		)
		return
	}

	c.pendingProtection = true
	c.pendingProtectionTimeout = timeoutSeconds
	macos.SetMenuState(text("state.switching_to_protection"))
	if err := c.child.conn.Write(ipc.Message{Type: "stop"}); err != nil {
		slog.Error("guardian stop delivery failed", "error", err)
		c.pendingProtection = false
		c.pendingProtectionTimeout = 0
		macos.SetMenuState(text("state.keep_awake_active"))
		macos.ShowAlert(
			text("alert.protection_switch_failed.title"),
			err.Error(),
			false,
		)
	}
}

func (c *Controller) startProtection(timeoutSeconds int) {
	slog.Info("protection requested", "timeout_seconds", timeoutSeconds)
	child, err := startGuardian(
		c.childEvents,
		guardianModeProtection,
		timeoutSeconds,
	)
	if err != nil {
		slog.Error("guardian launch failed", "error", err)
		macos.SetMenuState(text("state.start_failed"))
		macos.ShowAlert(
			text("alert.guardian_start_failed.title"),
			err.Error(),
			false,
		)
		c.restoreKeepAwakeIfRequested()
		return
	}
	c.child = child
	if timeoutSeconds > 0 {
		macos.SetMenuState(text("state.starting_test"))
	} else {
		macos.SetMenuState(text("state.starting"))
	}
}

func (c *Controller) toggleKeepAwake() {
	if c.child != nil {
		if c.child.mode != guardianModeKeepAwake {
			macos.ShowAlert(
				text("alert.keep_awake_enable_failed.title"),
				text("alert.protection_active.message"),
				false,
			)
			return
		}
		if c.pendingProtection {
			return
		}
		macos.SetMenuState(text("state.stopping_keep_awake"))
		if err := c.child.conn.Write(ipc.Message{Type: "stop"}); err != nil {
			slog.Error("guardian stop delivery failed", "error", err)
			macos.SetMenuState(text("state.stop_keep_awake_failed"))
		} else {
			c.keepAwakeRequested = false
			macos.SetKeepAwakePersisted(false)
		}
		return
	}

	macos.SetMenuState(text("state.preflighting_keep_awake"))
	if failures := macos.PreflightKeepAwake(true); failures != 0 {
		slog.Warn("keep awake preflight failed", "failures", uint32(failures))
		macos.SetMenuState(text("state.start_failed"))
		macos.ShowPreflightAlert(
			text("alert.keep_awake_enable_failed.title"),
			preflightMessage(failures),
			failures,
		)
		return
	}

	child, err := startGuardian(
		c.childEvents,
		guardianModeKeepAwake,
		0,
	)
	if err != nil {
		slog.Error("guardian launch failed", "error", err)
		macos.SetMenuState(text("state.start_failed"))
		macos.ShowAlert(
			text("alert.keep_awake_process_start_failed.title"),
			err.Error(),
			false,
		)
		return
	}
	c.child = child
	c.keepAwakeRequested = true
	macos.SetKeepAwakePersisted(true)
	macos.SetMenuState(text("state.starting_keep_awake"))
}

func (c *Controller) requestAuthentication() {
	if c.child == nil || c.child.mode != guardianModeProtection {
		return
	}
	slog.Info("authentication requested")
	if err := c.child.conn.Write(ipc.Message{Type: "request_auth"}); err != nil {
		slog.Error("authentication request delivery failed", "error", err)
	}
}

func (c *Controller) quit() {
	slog.Info("quit requested")
	if !c.stopClamshell() {
		return
	}
	c.keepAwakeRequested = false
	if c.child == nil {
		macos.StopApp()
		return
	}
	c.quitWhenDisabled = true
	c.pendingProtection = false
	c.pendingProtectionTimeout = 0
	if c.child.mode == guardianModeKeepAwake {
		macos.SetMenuState(text("state.stopping_keep_awake_and_quitting"))
		_ = c.child.conn.Write(ipc.Message{Type: "stop"})
		return
	}
	macos.SetMenuState(text("state.waiting_auth_to_quit"))
	c.requestAuthentication()
}

func (c *Controller) showDiagnostics() {
	failures := macos.Preflight(false)
	policy := policyDescription()
	message := fmt.Sprintf(
		text("diagnostics.format"),
		preflightSummary(failures),
		policy,
		lidSensorDescription(),
	)
	macos.ShowPreflightAlert(
		text("alert.diagnostics.title"),
		message,
		failures,
	)
}

func lidSensorDescription() string {
	angle, ok := macos.ReadLidAngle()
	if !ok {
		return text("diagnostics.unavailable")
	}
	return fmt.Sprintf("%.0f°", angle)
}

func (c *Controller) handleChildEvent(event childEvent) {
	if event.child != c.child {
		return
	}
	if event.exited {
		if event.err != nil {
			slog.Error("guardian exited abnormally", "error", event.err)
			// The Guardian died with its in-memory restore table; the
			// Controller restores brightness from persisted state.
			if !macos.RestorePersistedPowerSettings() {
				slog.Warn("persisted brightness restore incomplete")
			}
		} else {
			slog.Info("guardian exited")
		}
		c.child = nil
		if c.clamshellActive && event.child.mode == guardianModeKeepAwake && !c.pendingProtection {
			c.stopClamshell()
		}
		if event.child.mode == guardianModeProtection {
			c.lidAutomation.protectionStopped()
		}
		if event.child.mode == guardianModeKeepAwake {
			macos.SetKeepAwakeActive(false)
			if event.err != nil {
				c.keepAwakeRequested = false
			}
		}
		if event.err == nil && c.startPendingProtection() {
			return
		}
		if event.err != nil && !event.child.fatalReported {
			c.pendingProtection = false
			c.pendingProtectionTimeout = 0
			title := text("state.protection_lost")
			message := text("alert.protection_lost.message")
			if event.child.mode == guardianModeKeepAwake {
				title = text("state.keep_awake_lost")
				message = text("alert.keep_awake_lost.message")
			}
			macos.SetMenuState(title)
			macos.ShowAlert(
				title,
				message,
				false,
			)
		}
		if event.child.mode == guardianModeProtection {
			c.restoreKeepAwakeIfRequested()
		}
		return
	}
	if event.err != nil {
		return
	}

	switch event.message.Type {
	case "state":
		slog.Info("guardian state received", "state", event.message.State)
		if event.message.State == "awake" {
			if c.clamshellActive && c.clamshellStarting {
				c.clamshellStarting = false
				macos.SetClamshellPersisted(true)
				macos.SetClamshellActive(true)
			}
			macos.SetKeepAwakeActive(true)
			macos.SetMenuState(text("state.keep_awake_active"))
		} else if event.message.State == "degraded" &&
			event.child.mode == guardianModeKeepAwake {
			macos.SetMenuState(text("state.keep_awake_error"))
		} else if event.message.State == "disarming" &&
			event.child.mode == guardianModeKeepAwake {
			macos.SetMenuState(text("state.stopping_keep_awake"))
		} else if event.message.State == "protected" && event.child.testMode {
			macos.SetMenuState(text("state.test_active"))
		} else {
			macos.SetMenuState(displayState(event.message.State))
		}
		if event.message.State == "disabled" {
			if c.clamshellActive && event.child.mode == guardianModeKeepAwake && !c.pendingProtection {
				c.stopClamshell()
			}
			if event.child.mode == guardianModeKeepAwake {
				macos.SetKeepAwakeActive(false)
			} else {
				c.lidAutomation.protectionStopped()
			}
			event.child.conn.Close()
			c.child = nil
			if c.quitWhenDisabled {
				macos.StopApp()
				return
			}
			if !c.startPendingProtection() &&
				event.child.mode == guardianModeProtection {
				c.restoreKeepAwakeIfRequested()
			}
		}
	case "fatal":
		if c.clamshellActive {
			c.stopClamshell()
		}
		slog.Error("guardian reported fatal error", "code", event.message.Code)
		event.child.fatalReported = true
		macos.SetMenuState(text("state.start_failed"))
		macos.ShowAlert(
			text("alert.guardian_start_failed.title"),
			fmt.Sprintf(text("alert.error_code.format"), event.message.Code),
			false,
		)
	}
}

func (c *Controller) startPendingProtection() bool {
	if !c.pendingProtection {
		return false
	}
	timeoutSeconds := c.pendingProtectionTimeout
	c.pendingProtection = false
	c.pendingProtectionTimeout = 0
	c.startProtection(timeoutSeconds)
	return true
}

func (c *Controller) restoreKeepAwakeIfRequested() {
	if !c.shouldRestoreKeepAwake() {
		return
	}
	child, err := startGuardian(
		c.childEvents,
		guardianModeKeepAwake,
		0,
	)
	if err != nil {
		c.keepAwakeRequested = false
		macos.SetMenuState(text("state.keep_awake_restore_failed"))
		macos.ShowAlert(
			text("alert.keep_awake_restore_failed.title"),
			err.Error(),
			false,
		)
		return
	}
	c.child = child
	macos.SetMenuState(text("state.restoring_keep_awake"))
}

func (c *Controller) shouldRestoreKeepAwake() bool {
	return c.keepAwakeRequested &&
		c.child == nil &&
		!c.quitWhenDisabled &&
		!c.pendingProtection
}

func (c *Controller) isProtectionActive() bool {
	return c.pendingProtection ||
		(c.child != nil && c.child.mode == guardianModeProtection)
}

func (c *Controller) shouldSchedulePowerRestore() bool {
	return !c.isProtectionActive() && !c.quitWhenDisabled
}

func startGuardian(
	events chan<- childEvent,
	mode guardianMode,
	timeoutSeconds int,
) (process *guardianProcess, startErr error) {
	defer func() {
		if startErr != nil {
			slog.Error("guardian launch failed", "mode", mode, "error", startErr)
		}
	}()
	slog.Info("guardian launch requested", "mode", mode)
	executable, err := os.Executable()
	if err != nil {
		return nil, err
	}
	controllerRead, guardianWrite, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	guardianRead, controllerWrite, err := os.Pipe()
	if err != nil {
		controllerRead.Close()
		guardianWrite.Close()
		return nil, err
	}

	command := exec.Command(executable, "guardian")
	command.ExtraFiles = []*os.File{guardianRead, guardianWrite}
	command.Stderr = os.Stderr
	if err := command.Start(); err != nil {
		controllerRead.Close()
		guardianWrite.Close()
		guardianRead.Close()
		controllerWrite.Close()
		return nil, err
	}
	slog.Info("guardian launched", "child_pid", command.Process.Pid, "mode", mode)
	guardianRead.Close()
	guardianWrite.Close()

	conn := ipc.New(
		controllerRead,
		controllerWrite,
		controllerRead,
		controllerWrite,
	)
	child := &guardianProcess{
		command:  command,
		conn:     conn,
		testMode: timeoutSeconds > 0,
		mode:     mode,
	}
	token, err := randomToken()
	if err != nil {
		conn.Close()
		_ = command.Process.Kill()
		return nil, err
	}
	if err := conn.Write(ipc.Message{
		Type:           "hello",
		Token:          token,
		Mode:           string(mode),
		TimeoutSeconds: timeoutSeconds,
	}); err != nil {
		conn.Close()
		_ = command.Process.Kill()
		return nil, err
	}

	go readGuardian(child, events)
	return child, nil
}

func readGuardian(child *guardianProcess, events chan<- childEvent) {
	var readErr error
	for {
		message, err := child.conn.Read()
		if err != nil {
			if err != io.EOF {
				readErr = err
			}
			break
		}
		events <- childEvent{child: child, message: message}
	}
	waitErr := child.command.Wait()
	if waitErr == nil {
		waitErr = readErr
	}
	events <- childEvent{child: child, err: waitErr, exited: true}
}

func randomToken() (string, error) {
	var data [32]byte
	if _, err := rand.Read(data[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(data[:]), nil
}

func policyDescription() string {
	switch policyStatus() {
	case "managed":
		return text("policy.managed")
	case "enrolled":
		return text("policy.enrolled")
	case "unknown":
		return text("policy.unknown")
	default:
		return text("policy.allowed")
	}
}

func policyStatus() string {
	if macos.ManagedPolicyDetected() {
		return "managed"
	}
	output, err := exec.Command(
		"/usr/bin/profiles", "status", "-type", "enrollment",
	).CombinedOutput()
	if err != nil {
		return "unknown"
	}
	text := strings.ToLower(string(output))
	if strings.Contains(text, "mdm enrollment: yes") ||
		strings.Contains(text, "enrolled via dep: yes") {
		return "enrolled"
	}
	return "allowed"
}

func preflightMessage(failures macos.PreflightFailures) string {
	return fmt.Sprintf(
		text("preflight.retry.format"),
		preflightSummary(failures),
	)
}

func preflightSummary(failures macos.PreflightFailures) string {
	if failures == 0 {
		return text("preflight.all_passed")
	}
	var problems []string
	if failures&macos.FailureAccessibility != 0 {
		problems = append(problems, text("preflight.accessibility"))
	}
	if failures&macos.FailureListenEvents != 0 &&
		failures&macos.FailureAccessibility == 0 {
		problems = append(problems, text("preflight.listen_events"))
	}
	if failures&macos.FailurePostEvents != 0 &&
		failures&macos.FailureAccessibility == 0 {
		problems = append(problems, text("preflight.post_events"))
	}
	if failures&macos.FailureAuth != 0 {
		problems = append(problems, text("preflight.authentication"))
	}
	if failures&macos.FailureDisplay != 0 {
		problems = append(problems, text("preflight.display"))
	}
	if failures&macos.FailureSessionLocked != 0 {
		problems = append(problems, text("preflight.session_locked"))
	}
	return strings.Join(problems, "\n")
}

func displayState(state string) string {
	switch state {
	case "protected":
		return text("state.protected")
	case "awake":
		return text("state.keep_awake_active")
	case "authenticating":
		return text("state.authenticating")
	case "disarming":
		return text("state.disarming")
	case "degraded":
		return text("state.degraded")
	case "failed":
		return text("state.start_failed")
	default:
		return text("state.disabled")
	}
}

func text(key string) string {
	return macos.Localized(key)
}
