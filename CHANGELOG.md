# Changelog / 更新日志

本文件记录 ACU 的重要变更。每个版本同时提供中文和英文说明。

This file records notable changes to ACU. Every release includes both Chinese
and English notes.

## [0.1.14] - 2026-12-16

### 新增与修复

- 新增菜单开关“模拟锁屏时自动调暗屏幕”，默认开启并持久化；关闭后模拟锁屏期间不再在空闲 15 秒后自动调暗屏幕。
- 修复外接显示器在调暗后断开或系统真锁屏退出导致亮度未恢复时，重新连接显示器或系统解锁后未自动补恢复的问题：主进程现监听显示器重配置与系统解锁事件，在非保护模式下带防抖重试自动恢复挂起的亮度记录。

### Added and Fixed

- Add a persisted menu toggle “Auto-Dim Displays While Locked” (enabled by default); when disabled, simulated lock screen protection no longer dims displays after 15 seconds of inactivity.
- Fix pending external display brightness not recovering after reconnecting a display or unlocking macOS when an earlier dim cycle could not restore before disconnect or system lock; the controller now listens for display reconfiguration and unlock events to automatically restore pending records with debounced retries outside protection mode.

## [0.1.13] - 2026-11-30

### 修复

- 移除菜单栏图标的悬浮提示，避免模拟锁屏后残留“ACU”提示。
- 系统锁定期间暂停合盖自动化，解锁后需重新满足开盖条件才能布防。
- 合盖和蓝牙自动开启保护时，预检失败仅记录日志，不再请求权限或弹窗；手动开启仍保留失败说明。
- 正式发布后的 Cask 自动提交同步实际产物构建号到源码，避免 `CFBundleVersion` 长期停留在旧值。

### Fixed

- Remove the menu bar tooltip to prevent a lingering “ACU” hint after simulated locking.
- Pause lid automation while the system session is locked and require the lid-open condition after unlock before rearming.
- Log preflight failures for automatic lid and Bluetooth protection without permission prompts or alerts; retain failure explanations for manual activation.
- Sync the published build number back to source in the post-publication Cask commit so `CFBundleVersion` does not remain stale.

## [0.1.12] - 2026-11-15

### 修复

- 修复模拟锁屏调暗后，调整合盖角度或其他活动唤亮屏幕时，旧显示器恢复失败导致后续闲置不再调暗的问题。
- 活动后重置本轮调暗状态，静置 15 秒后可再次调暗；保留未完成的亮度恢复记录供后续重试。

### Fixed

- Fix idle dimming remaining disabled after lid movement or other activity restores screen brightness while an older display still has pending recovery.
- Reset the dimming cycle on activity so displays can dim again after 15 seconds of inactivity, while retaining pending recovery records for later retries.

## [0.1.11] - 2026-11-15

### 新增与修复

- 蓝牙连接状态每 60 秒轮询，避免漏发断开通知后持续显示已布防；发现断开后通过独立的 3 秒计时复查连接。
- 解锁完成立即检查并尝试重连，连接事件立即驱动独立的 5 秒稳定确认；60 秒轮询用于兜底及失败重试，并区分未连接与确认稳定的菜单状态。
- 保留旧显示器的亮度恢复记录，同时允许其他当前屏幕继续调暗；修复旧记录恢复失败时跳过调暗却误报成功的问题。

### Added and Fixed

- Poll Bluetooth connections every 60 seconds to detect missed disconnect notifications, with a separate 3-second grace check after detecting disconnection.
- Immediately check and reconnect after protection ends, handle connection events with a separate 5-second stability check, and distinguish disconnected and stabilizing menu states. Keep 60-second polling for fallback and retries.
- Preserve pending brightness recovery records while allowing other current displays to dim, and stop reporting successful dimming when old recovery fails.

## [0.1.10] - 2026-10-25

### 新增与修复

- 新增“合盖继续运行”子菜单，复用防锁屏活动；首次配置安装仅允许固定 on/off 操作的 root 包装脚本与当前用户 sudo 免密规则。
- 管理员认证优先使用已配置的 sudo Touch ID，不可用时回退密码弹窗，不修改 PAM；修复移除授权后的重新配置判断和认证凭据衔接。
- 首次配置展示简短授权说明，手动开启时单独提示电池运行与散热注意事项；启动自动恢复不重复提示。
- 保存合盖运行偏好，退出时恢复原始电源设置但保留偏好，重启后自动恢复；手动关闭或移除授权后清除偏好，保留用户独立的防锁屏选择。
- 合盖运行与蓝牙离开保护在主菜单同步勾选，开关文案固定，不再切换为“停止…”动作。

### Added and Fixed

- Add a lid-closed submenu backed by a root-owned wrapper and per-user sudo rules limited to exact on/off commands, reusing keep-awake activity.
- Prefer configured sudo Touch ID with administrator-password fallback without modifying PAM; fix reauthorization detection and credential handoff.
- Separate first-setup authorization from battery and ventilation reminders on each manual enable; automatic startup restoration shows no repeated reminder.
- Persist lid-closed preferences, restore original power settings on exit, and resume automatically on launch. Manual stop or authorization removal clears the preference while preserving independent keep-awake settings.
- Synchronize top-level checkmarks for lid-closed and Bluetooth departure protection, and keep toggle labels fixed.

## [0.1.9] - 2026-10-15

### 新增与修复

- 保护模式下，外接显示器支持 DDC/CI 硬件调暗，并在内外屏硬件亮度降至 0 后叠加 20% Gamma 输出；不支持硬件亮度控制时使用软件调暗。
- 保存并恢复原始硬件亮度与 Gamma 曲线，增加进程异常退出后的持久化恢复、多屏匹配检查及显示器重配置处理。
- DDC 写入和恢复增加读回验证，修复协议包和亮度命令不一致的问题；恢复失败时保留记录供后续重试。
- 测试模拟锁屏改为 30 秒自动退出，便于验证 15 秒无操作后的调暗；增加亮度恢复来源与防锁屏模拟事件日志。
- 增加手动硬件冒烟测试，覆盖硬件与 Gamma 调暗、恢复和强杀后的跨进程恢复；默认单测跳过硬件测试。

### Added and Fixed

- Support DDC/CI dimming on external monitors, combining hardware brightness 0 with 20% gamma output on built-in and external displays; use software dimming when hardware control is unavailable.
- Persist and restore original hardware brightness and gamma curves, with recovery after process termination, safer display matching and display reconfiguration handling.
- Verify DDC writes and restoration by reading values back, fix packet framing and mismatched brightness commands, and retain failed recovery records for retry.
- Extend the simulated lock-screen test to 30 seconds so the 15-second idle dimming can be checked; log brightness restoration sources and keep-awake synthetic activity.
- Add opt-in hardware smoke tests for combined dimming, restoration and recovery after a killed process; ordinary unit tests skip hardware checks.

## [0.1.8] - 2026-10-15

### 新增

- 官网中文安装区左侧增加夸克网盘入口及提取码，README 使用同一永久分享；v0.1.7 已手动镜像并完成四文件回读校验。
- 正式发布后自动将原始安装包及校验和镜像到夸克，支持暂存回读校验和独立补传；Homebrew 更新拆为独立任务并支持重试。
- 增加发布维护文档及固定版本夸克 CLI 的安装、授权同步入口。启用需配置 ACU 专属网盘目录和授权。

### Added

- Add a compact Quark mirror entry and passcode to the left side of the Chinese installation section and the same permanent share to the README; manually mirror v0.1.7 and verify all four files by downloading them back.
- Mirror original public release installers and checksums to Quark with staging, download verification and independent retries; run Homebrew updates independently with a recovery entry point.
- Document release operations and add pinned Quark CLI installation and authorization synchronization. Activation requires ACU directory and credential configuration.

## [0.1.7] - 2026-10-14

### 新增

- 官网安装区增加爱发电和 Ko-fi 捐赠按钮，随页面语言展示对应入口；README 增加捐赠链接。
- 菜单栏“官网 · 捐赠”入口直接跳转到官网捐赠位置。

### Added

- Add Afdian and Ko-fi donation buttons to the website installation section, shown according to the selected language, and add donation links to the README files.
- Change the menu bar item to “Website · Donate” and link directly to the donation section.

## [0.1.6] - 2026-10-14

### 新增

- 菜单栏新增“打开官网”入口，使用默认浏览器打开 `https://acu.rectcircle.cn/`。
- 新增面向 AI Agent 与 UI 自动化场景的中英双语产品落地页，包含真实菜单截图、原生保护界面预览及交互演示。
- 新增 Netlify 静态站点配置与 Cloudflare CNAME 橙云代理接入说明。

### 变更

- 官网安装区优先推荐 Homebrew，提供包含允许应用运行步骤的三条完整命令，并单独说明手动 DMG 安装。

### Added

- Add an "Open Website" menu item that opens `https://acu.rectcircle.cn/` in the default browser.
- Add a bilingual product landing page for desktop AI agents and UI automation, with real menu screenshots, native shield previews, and interactive demonstrations.
- Add Netlify static hosting configuration and Cloudflare CNAME proxy setup documentation.

### Changed

- Recommend Homebrew on the website with all three installation and launch-allowance commands, and document manual DMG installation separately.

## [0.1.5] - 2026-10-13

### 修复

- 修复真实锁屏时正常保护状态无法解除模拟锁屏的问题；认证等待不再阻塞锁屏处理，并通过系统解锁事件兜底清理。

### 新增

- 新增持久化分级结构化日志，覆盖 Controller、Guardian 和原生桥接关键链路，自动轮转日志文件。
- 发布草稿新增 macOS 通用 `.dmg` 拖拽安装包及 SHA-256，统一版本化产物命名；正式发布须用户明确授权。

### Fixed

- Allow system-lock teardown from the protected state, process lock events during authentication, and use system unlock notifications to recover missed lock events.

### Added

- Add persistent structured logs with severity levels and rotation across Controller, Guardian, and the native bridge.
- Include universal macOS drag-and-drop disk images and checksums in release drafts, with versioned artifact names and explicit user authorization before publication.

## [0.1.4] - 2026-10-13

### 变更

- 检测到 macOS 真实锁屏后自动解除模拟锁屏，避免登录后仍被 ACU 遮罩拦住。

### Changed

- ACU now dismisses its simulated lock screen when macOS enters the real lock screen, so its overlay does not remain after login.

## [0.1.3] - 2026-10-10

### 中文

#### 新增

- 新增“蓝牙离开自动模拟锁屏”：可选择已配对设备，连接稳定后布防，持续断开 3 秒后开启模拟锁屏。
- 启用功能或选择设备时主动尝试连接；解锁后恢复连接尝试，并在连接稳定后重新布防。
- 蓝牙设备列表按地址去重并展示地址，便于区分同名设备。

#### 变更

- 已布防时使用蓝牙断开通知及时发现断连，并在 3 秒宽限期内检查连接是否恢复；通知不可用时保留轮询兜底。
- 菜单状态行展示紧凑版本号。

### English

#### Added

- Added Bluetooth departure protection: choose a paired device, arm after a stable connection, and show the simulated lock screen after it remains disconnected for 3 seconds.
- ACU now initiates a connection when the feature is enabled or a device is selected. It resumes connection attempts after unlock and rearms after the connection stabilizes.
- Bluetooth devices are deduplicated by address, which is also displayed to distinguish devices with the same name.

#### Changed

- While armed, ACU uses Bluetooth disconnect notifications for prompt detection and checks for reconnection during a 3-second grace period, with polling as a fallback when notifications are unavailable.
- The menu status row now includes a compact version number.

## [0.1.2] - 2026-09-28

> [!WARNING]
> Homebrew 安装后需要显式运行
> `/usr/bin/xattr -dr com.apple.quarantine /Applications/ACU.app`，这会跳过
> 该应用的 Gatekeeper 首次运行检查。仅在信任本仓库及其发布产物时执行。
>
> After installing with Homebrew, explicitly run
> `/usr/bin/xattr -dr com.apple.quarantine /Applications/ACU.app`. This skips
> Gatekeeper's first-launch assessment for the app. Only do this if you trust
> this repository and its release artifacts.

### 中文

#### 修复

- 修复 macOS 15 上 Wallpaper Store 的 `file://` 资源无法解析，导致模拟锁屏无法展示
  当前系统背景的问题。
- 兼容 macOS 15 的 Aerial 墙纸清单、视频缓存和预览图目录，同时保留新版 macOS
  的墙纸资源路径。
- 当墙纸 Provider 为 `default` 或私有资源不可用时，回退到 macOS 提供的当前桌面
  图片。
- 安装与升级说明改为显式调用系统 `/usr/bin/xattr`，避免 Conda/Python 的同名工具
  不支持递归参数。

### English

#### Fixed

- Fixed Wallpaper Store `file://` resource parsing on macOS 15, which prevented
  the simulated lock screen from displaying the current system background.
- Added support for the macOS 15 Aerial manifest, video cache, and preview
  directories while retaining the wallpaper resource paths used by newer
  macOS versions.
- Added a fallback to the current desktop image provided by macOS when the
  wallpaper provider is `default` or private resources are unavailable.
- Updated installation and upgrade instructions to invoke `/usr/bin/xattr`
  explicitly, avoiding incompatible commands supplied by Conda or Python.

## [0.1.1] - 2026-09-26

> [!WARNING]
> Homebrew 安装后需要显式移除 ACU 的 quarantine，这会跳过该应用的 Gatekeeper
> 首次运行检查。仅在信任本仓库及其发布产物时执行；否则应先审查源码并在本地编译。
>
> The Homebrew flow requires explicitly removing quarantine from ACU after
> installation. This skips Gatekeeper's first-launch assessment for the app.
> Only do this if you trust this repository and its release artifacts;
> otherwise review and build the source locally.

### 中文

#### 修复

- 修复“仅阻止系统锁屏”设置未在应用重启后恢复的问题。

#### 变更

- Homebrew Cask 改为固定版本和 SHA-256，并明确安装后移除 quarantine 的风险。
- 发布流水线会在创建 Release 后，使用实际产物版本和 SHA-256 自动更新 Cask。
- README 增加由代码 Agent 审查源码后进行本地编译的替代安装流程。

### English

#### Fixed

- Fixed the "Prevent System Lock Only" setting not being restored after an app
  restart.

#### Changed

- Pinned the Homebrew Cask version and SHA-256 checksum, with an explicit
  warning about removing quarantine from the unnotarized build.
- The release workflow now updates the Cask with the released version and
  actual SHA-256 checksum after creating the GitHub Release.
- Added an alternative installation flow for reviewing the source with a code
  agent and building locally.

## [0.1.0] - 2026-09-26

> [!IMPORTANT]
> 此版本使用 ad-hoc 签名，未经 Apple 公证。macOS 可能阻止首次启动，需要用户在
> “系统设置 > 隐私与安全性”中手动选择“仍要打开”。
>
> This release is ad-hoc signed and is not notarized by Apple. macOS may block
> the first launch until the user chooses Open Anyway under System Settings >
> Privacy & Security.

### 中文

#### 新增

- 提供 macOS 菜单栏应用，以及独立的仅防系统锁屏和模拟锁屏保护模式。
- 空闲时通过轻微移动并恢复鼠标维持活动，并跨应用重启保存仅防锁屏设置。
- 使用全屏遮罩覆盖所有显示器，拦截物理输入，同时放行软件合成输入。
- 通过 Touch ID 或系统密码解除保护，并由独立 Guardian 进程维护保护状态。
- 支持半合盖自动保护、可配置触发角度、展开认证及保护期间的显示器省电。
- 支持当前系统图片或视频墙纸，并提供纯黑背景选项。
- 支持可配置的全局开启快捷键和登录后自动启动。
- 提供按住 `Option` 打开的权限诊断与 15 秒保护测试菜单。
- 界面支持简体中文和英文，并跟随 macOS 首选语言。
- 最低支持 macOS 15。
- 提供 Apple Silicon 与 Intel 通用构建、Homebrew Cask 和自动发布流水线。

### English

#### Added

- Added a macOS menu bar app with separate system-lock prevention and simulated
  lock screen protection modes.
- Added idle activity maintenance by briefly moving and restoring the pointer,
  with the lock-prevention preference preserved across app restarts.
- Added full-screen shields for every display that block physical input while
  allowing software-generated input.
- Added Touch ID or system password authentication, with protection maintained
  by an independent Guardian process.
- Added half-closed lid protection, configurable trigger angles, authentication
  on reopening, and display power saving while protected.
- Added current system image and video wallpaper support with a black
  background option.
- Added configurable global activation shortcuts and launch at login.
- Added permission diagnostics and a 15-second protection test, available by
  holding `Option` while opening the menu.
- Added Simplified Chinese and English interfaces that follow the preferred
  macOS language.
- Set the minimum supported operating system to macOS 15.
- Added universal Apple Silicon and Intel builds, a Homebrew Cask, and an
  automated release workflow.
