#import "bridge.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <ColorSync/ColorSync.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/i2c/IOI2CInterface.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <IOKit/graphics/IOGraphicsLib.h>
#import <IOBluetooth/IOBluetooth.h>
#import <ServiceManagement/ServiceManagement.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdarg.h>
#import <string.h>
#import <unistd.h>

static void acu_log_warning(const char *format, ...) {
    va_list args;
    va_start(args, format);
    char *message = NULL;
    if (vasprintf(&message, format, args) >= 0 && message != NULL) {
        acuLog(4, message);
        free(message);
    }
    va_end(args);
}

static NSStatusItem *gStatusItem;
static NSMenuItem *gStateItem;
static NSMenuItem *gEnableMenuItem;
static NSMenuItem *gKeepAwakeMenuItem;
static NSMenuItem *gClamshellMenuItem;
static NSMenuItem *gClamshellRootItem;
static NSMenuItem *gLaunchAtLoginMenuItem;
static NSMenuItem *gLidAutomationMenuItem;
static NSMenuItem *gLidAngleRootItem;
static NSMenuItem *gBluetoothPresenceRootItem;
static NSMenuItem *gBluetoothPresenceToggleItem;
static NSMenuItem *gBluetoothPresenceStatusItem;
static NSMenu *gBluetoothDeviceMenu;
static NSMenuItem *gTestProtectionMenuItem;
static NSMenuItem *gDiagnosticsMenuItem;
static NSArray<NSMenuItem *> *gLidAngleMenuItems;
static NSArray<NSMenuItem *> *gShieldBackgroundMenuItems;
static NSMenuItem *gIdleDimmingMenuItem;
static NSMenuItem *gHotKeyRootItem;
static NSArray<NSMenuItem *> *gHotKeyMenuItems;
static NSMutableArray<NSPanel *> *gShieldWindows;
static NSTimer *gShieldMotionTimer;
static NSMutableDictionary<NSString *, NSURLSessionDownloadTask *>
    *gShieldVideoDownloads;
static id gMenuTarget;
static id gScreenObserver;
static id gSessionLockObserver;
static int gShieldCountdown = -1;
static CGFloat gShieldMotionOffset;
static BOOL gShieldMotionMovesUp = YES;
static BOOL gShieldAnimationEnabled = YES;
static BOOL gInputGuardFailureVisible;
static NSTimer *gPermissionPollTimer;
static IOHIDDeviceRef gLidAngleDevice;
static IOHIDManagerRef gLidAngleManager;
static CFIndex gLidAngleReportID = 1;
static pthread_mutex_t gLidAngleMutex = PTHREAD_MUTEX_INITIALIZER;
static BOOL gLidAngleInitializationAttempted;
static double gLidAnglePrevious;
static BOOL gLidAngleKnown;

static const NSInteger ACUShieldStatusTag = 1001;
static NSString *const ACUHotKeyPreferenceKey = @"ACUGlobalHotKeyPreset";
static NSString *const ACUShieldBackgroundPreferenceKey =
    @"ACUShieldBackgroundStyle";
static NSString *const ACUIdleDimmingEnabledKey =
    @"ACUIdleDimmingEnabled";
static NSString *const ACUShieldVerticalConstraintIdentifier =
    @"ACUShieldVerticalConstraint";
static NSString *const ACULidAutomationEnabledKey =
    @"ACULidAutomationEnabled";
static NSString *const ACUClamshellEnabledKey = @"ACUClamshellEnabled";
static NSString *const ACUKeepAwakeEnabledKey =
    @"ACUKeepAwakeEnabled";
static NSString *const ACULidAngleThresholdKey =
    @"ACULidAngleThreshold";
static NSString *const ACUBluetoothPresenceEnabledKey =
    @"ACUBluetoothPresenceEnabled";
static NSString *const ACUBluetoothPresenceAddressKey =
    @"ACUBluetoothPresenceAddress";
static NSString *const ACUBluetoothPresenceNameKey =
    @"ACUBluetoothPresenceName";
static NSMutableSet<NSString *> *gBluetoothConnectionsInFlight;
static IOBluetoothUserNotification *gBluetoothDisconnectNotification;
static NSString *gBluetoothDisconnectAddress;
static id gBluetoothDisconnectObserver;
static id gBluetoothConnectObserver;
static IOBluetoothUserNotification *gBluetoothConnectNotification;

@interface ACUBluetoothDisconnectObserver : NSObject
@property(nonatomic, copy) NSString *address;
- (instancetype)initWithAddress:(NSString *)address;
- (void)deviceDisconnected:(IOBluetoothUserNotification *)notification
                fromDevice:(IOBluetoothDevice *)device;
- (void)deviceConnected:(IOBluetoothUserNotification *)notification
             fromDevice:(IOBluetoothDevice *)device;
@end

@implementation ACUBluetoothDisconnectObserver
- (void)deviceConnected:(IOBluetoothUserNotification *)notification
             fromDevice:(IOBluetoothDevice *)device {
    (void)notification;
    if (device.addressString.length > 0) {
        acuBluetoothConnectionChanged((char *)device.addressString.UTF8String);
    }
}
- (instancetype)initWithAddress:(NSString *)address {
    self = [super init];
    if (self != nil) {
        _address = [address copy];
    }
    return self;
}

- (void)deviceDisconnected:(IOBluetoothUserNotification *)notification
                fromDevice:(IOBluetoothDevice *)device {
    (void)notification;
    NSString *address = device.addressString;
    if (address.length == 0 || self.address.length == 0 ||
        [address caseInsensitiveCompare:self.address] != NSOrderedSame) {
        return;
    }
    acuBluetoothDisconnected((char *)address.UTF8String);
}
@end

@interface ACUSessionLockObserver : NSObject
- (void)screenDidLock:(NSNotification *)notification;
@end

@implementation ACUSessionLockObserver
- (void)screenDidLock:(NSNotification *)notification {
    acuSessionLockEvent((char *)notification.name.UTF8String);
}
@end

static void start_session_lock_observer(void) {
    if (gSessionLockObserver != nil) {
        return;
    }
    gSessionLockObserver = [ACUSessionLockObserver new];
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:gSessionLockObserver
           selector:@selector(screenDidLock:)
               name:@"com.apple.screenIsLocked"
             object:nil
  suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    // An unlock event also proves a real lock cycle occurred, even when the
    // lock notification was missed while the machine slept.
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:gSessionLockObserver selector:@selector(screenDidLock:)
        name:@"com.apple.screenIsUnlocked" object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    acuLog(0, "session lock and unlock observers registered");

}

static void stop_session_lock_observer(void) {
    if (gSessionLockObserver == nil) {
        return;
    }
    [[NSDistributedNotificationCenter defaultCenter]
        removeObserver:gSessionLockObserver];
    gSessionLockObserver = nil;
    acuLog(0, "session observers removed");
}

@interface ACUBluetoothConnectionDelegate : NSObject
- (void)connectionComplete:(IOBluetoothDevice *)device status:(IOReturn)status;
@end

@implementation ACUBluetoothConnectionDelegate
- (void)connectionComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    (void)status;
    NSString *address = device.addressString;
    if (address == nil || gBluetoothConnectionsInFlight == nil) {
        return;
    }
    @synchronized(gBluetoothConnectionsInFlight) {
        [gBluetoothConnectionsInFlight removeObject:address];
    }
    acuBluetoothConnectionChanged((char *)address.UTF8String);
}
@end

static ACUBluetoothConnectionDelegate *gBluetoothConnectionDelegate;

static CFMachPortRef gEventTap;
static CFRunLoopRef gEventRunLoop;
static pthread_t gEventThread;
static pthread_mutex_t gEventMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gEventCondition = PTHREAD_COND_INITIALIZER;
static int gEventStarted;
static int gEventStartResult;
static uint64_t gEventMarker;
static atomic_bool gAuthenticationMode;
static atomic_int gAuthenticationPID;

static BOOL gBrightnessSaved;

static EventHotKeyRef gHotKeyRef;
static EventHandlerRef gHotKeyHandler;
static NSInteger gCurrentHotKeyPreset;

typedef NS_ENUM(NSInteger, ACUHotKeyPreset) {
    ACUHotKeyPresetDefault = 0,
    ACUHotKeyPresetP = 1,
    ACUHotKeyPresetA = 2,
    ACUHotKeyPresetDisabled = 3,
};

static const OSType ACUHotKeySignature = 0x41435531; // ACU1
static const UInt32 ACUHotKeyIdentifier = 1;
static const NSInteger ACULidDefaultThreshold = 45;
static const CGFloat ACUShieldTitleBaseOffset = -24.0;
static const CGFloat ACUShieldMotionDistance = 12.0;
static const NSTimeInterval ACUShieldMotionInterval = 60.0;

typedef NS_ENUM(NSInteger, ACUShieldBackgroundStyle) {
    ACUShieldBackgroundSystem = 0,
    ACUShieldBackgroundBlack = 1,
};

static BOOL initialize_lid_angle_sensor(void);
static void update_lid_automation_menu(void);
static void update_idle_dimming_menu(void);
static void update_launch_at_login_menu(void);
static void update_bluetooth_presence_menu(void);
static void update_bluetooth_device_menu(void);
static void register_power_reconfiguration_callback(void);
static NSString *localized(NSString *key);

static NSString *application_version_text(void) {
    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    NSString *version = info[@"CFBundleShortVersionString"];
    if (version.length == 0) {
        version = @"dev";
    }
    return [NSString stringWithFormat:@"(v%@)", version];
}

static void set_state_item_title(NSString *state) {
    if (gStateItem == nil) {
        return;
    }

    NSString *statusText =
        [NSString stringWithFormat:localized(@"state.format"), state];
    NSString *versionText = application_version_text();
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc]
        initWithString:[statusText stringByAppendingFormat:@" %@", versionText]];
    NSFont *menuFont = [NSFont menuFontOfSize:0];
    NSRange versionRange = NSMakeRange(statusText.length + 1, versionText.length);
    [title addAttribute:NSFontAttributeName
                  value:[menuFont fontWithSize:MAX(menuFont.pointSize - 1.0, 8.0)]
                  range:versionRange];
    [title addAttribute:NSForegroundColorAttributeName
                  value:NSColor.secondaryLabelColor
                  range:versionRange];
    gStateItem.attributedTitle = title;
}

static NSString *localized(NSString *key) {
    return [[NSBundle mainBundle] localizedStringForKey:key
                                                 value:key
                                                 table:nil];
}

static volatile bool gMainQueueDraining = false;

static void on_main_sync(dispatch_block_t block) {
    if (pthread_main_np()) {
        block();
        return;
    }
    // When the main queue is not being drained (no CFRunLoop running, e.g.
    // Go test binaries), dispatch_sync to the main queue would deadlock.
    // Execute inline; ObjC reentrancy on the main queue is safe.
    if (!gMainQueueDraining) {
        block();
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), block);
}

static OSStatus global_hotkey_handler(EventHandlerCallRef nextHandler,
                                      EventRef event,
                                      void *userData) {
    (void)nextHandler;
    (void)userData;
    EventHotKeyID hotKeyID;
    OSStatus status =
        GetEventParameter(event,
                          kEventParamDirectObject,
                          typeEventHotKeyID,
                          NULL,
                          sizeof(hotKeyID),
                          NULL,
                          &hotKeyID);
    if (status == noErr &&
        hotKeyID.signature == ACUHotKeySignature &&
        hotKeyID.id == ACUHotKeyIdentifier) {
        acuMenuAction(ACU_MENU_ENABLE);
        return noErr;
    }
    return eventNotHandledErr;
}

static BOOL register_global_hotkey(ACUHotKeyPreset preset) {
    if (gHotKeyRef != NULL) {
        UnregisterEventHotKey(gHotKeyRef);
        gHotKeyRef = NULL;
    }
    if (preset == ACUHotKeyPresetDisabled) {
        return YES;
    }
    if (gHotKeyHandler == NULL) {
        EventTypeSpec eventType = {
            .eventClass = kEventClassKeyboard,
            .eventKind = kEventHotKeyPressed,
        };
        OSStatus status =
            InstallEventHandler(GetApplicationEventTarget(),
                                global_hotkey_handler,
                                1,
                                &eventType,
                                NULL,
                                &gHotKeyHandler);
        if (status != noErr) {
            return NO;
        }
    }

    UInt32 keyCode = kVK_ANSI_L;
    if (preset == ACUHotKeyPresetP) {
        keyCode = kVK_ANSI_P;
    } else if (preset == ACUHotKeyPresetA) {
        keyCode = kVK_ANSI_A;
    }
    EventHotKeyID hotKeyID = {
        .signature = ACUHotKeySignature,
        .id = ACUHotKeyIdentifier,
    };
    return RegisterEventHotKey(keyCode,
                               controlKey | optionKey | cmdKey,
                               hotKeyID,
                               GetApplicationEventTarget(),
                               0,
                               &gHotKeyRef) == noErr;
}

static void update_hotkey_menu(ACUHotKeyPreset preset, BOOL available) {
    gCurrentHotKeyPreset = preset;
    for (NSMenuItem *item in gHotKeyMenuItems) {
        item.state = item.tag == preset ? NSControlStateValueOn
                                       : NSControlStateValueOff;
    }
    gHotKeyRootItem.title = localized(
        available ? @"menu.hotkey" : @"menu.hotkey.registration_failed");

    NSString *key = @"";
    if (preset == ACUHotKeyPresetDefault) {
        key = @"l";
    } else if (preset == ACUHotKeyPresetP) {
        key = @"p";
    } else if (preset == ACUHotKeyPresetA) {
        key = @"a";
    }
    gEnableMenuItem.keyEquivalent = key;
    gEnableMenuItem.keyEquivalentModifierMask =
        key.length == 0
            ? 0
            : NSEventModifierFlagControl |
                  NSEventModifierFlagOption |
                  NSEventModifierFlagCommand;
}

static NSInteger lid_angle_threshold(void) {
    NSInteger threshold =
        [[NSUserDefaults standardUserDefaults]
            integerForKey:ACULidAngleThresholdKey];
    if (threshold != 30 && threshold != 45 && threshold != 60) {
        return ACULidDefaultThreshold;
    }
    return threshold;
}

static BOOL lid_automation_enabled(void) {
    id stored =
        [[NSUserDefaults standardUserDefaults]
            objectForKey:ACULidAutomationEnabledKey];
    return stored == nil ? YES : [stored boolValue];
}

static ACUShieldBackgroundStyle shield_background_style(void) {
    NSInteger style =
        [[NSUserDefaults standardUserDefaults]
            integerForKey:ACUShieldBackgroundPreferenceKey];
    if (style != ACUShieldBackgroundSystem &&
        style != ACUShieldBackgroundBlack) {
        return ACUShieldBackgroundSystem;
    }
    return (ACUShieldBackgroundStyle)style;
}

static void update_shield_background_menu(void) {
    ACUShieldBackgroundStyle style = shield_background_style();
    for (NSMenuItem *item in gShieldBackgroundMenuItems) {
        item.state = item.tag == style ? NSControlStateValueOn
                                       : NSControlStateValueOff;
    }
}

static BOOL idle_dimming_enabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults synchronize];
    id stored = [defaults objectForKey:ACUIdleDimmingEnabledKey];
    return stored == nil ? YES : [stored boolValue];
}

static void update_idle_dimming_menu(void) {
    if (gIdleDimmingMenuItem == nil) {
        return;
    }
    gIdleDimmingMenuItem.state = idle_dimming_enabled()
        ? NSControlStateValueOn
        : NSControlStateValueOff;
}

int acu_idle_dimming_enabled(void) {
    @autoreleasepool {
        return idle_dimming_enabled() ? 1 : 0;
    }
}

void acu_set_idle_dimming_enabled(int enabled) {
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setBool:enabled != 0 forKey:ACUIdleDimmingEnabledKey];
        [defaults synchronize];
        update_idle_dimming_menu();
    }
}

static BOOL initialize_lid_angle_sensor(void) {
    @autoreleasepool {
        pthread_mutex_lock(&gLidAngleMutex);
        if (gLidAngleInitializationAttempted) {
            BOOL available = gLidAngleDevice != NULL;
            pthread_mutex_unlock(&gLidAngleMutex);
            return available;
        }
        gLidAngleInitializationAttempted = YES;

        IOHIDManagerRef manager =
            IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        if (manager == NULL) {
            pthread_mutex_unlock(&gLidAngleMutex);
            return NO;
        }
        NSDictionary *matching = @{
          @"VendorID" : @0x05ac,
          @"ProductID" : @0x8104,
          @"UsagePage" : @0x0020,
          @"Usage" : @0x008a,
        };
        IOHIDManagerSetDeviceMatching(
            manager, (__bridge CFDictionaryRef)matching);
        if (IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone) !=
            kIOReturnSuccess) {
            CFRelease(manager);
            pthread_mutex_unlock(&gLidAngleMutex);
            return NO;
        }

        CFSetRef devices = IOHIDManagerCopyDevices(manager);
        if (devices != NULL) {
            CFIndex count = CFSetGetCount(devices);
            const void **values =
                count > 0 ? calloc((size_t)count, sizeof(*values)) : NULL;
            if (values != NULL) {
                CFSetGetValues(devices, values);
                for (CFIndex index = 0; index < count; index++) {
                    IOHIDDeviceRef device = (IOHIDDeviceRef)values[index];
                    if (IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone) !=
                        kIOReturnSuccess) {
                        continue;
                    }
                    for (CFIndex reportID = 1; reportID >= 0; reportID--) {
                        uint8_t report[8] = {0};
                        CFIndex length = sizeof(report);
                        if (IOHIDDeviceGetReport(device,
                                                 kIOHIDReportTypeFeature,
                                                 reportID,
                                                 report,
                                                 &length) ==
                                kIOReturnSuccess &&
                            length >= 3) {
                            gLidAngleDevice =
                                (IOHIDDeviceRef)CFRetain(device);
                            gLidAngleReportID = reportID;
                            gLidAngleManager = manager;
                            break;
                        }
                    }
                    if (gLidAngleDevice != NULL) {
                        break;
                    }
                    IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
                }
                free(values);
            }
            CFRelease(devices);
        }

        if (gLidAngleDevice == NULL) {
            IOHIDManagerClose(manager, kIOHIDOptionsTypeNone);
            CFRelease(manager);
        }
        BOOL available = gLidAngleDevice != NULL;
        pthread_mutex_unlock(&gLidAngleMutex);
        return available;
    }
}

static void update_lid_automation_menu(void) {
    BOOL available = gLidAngleDevice != NULL;
    BOOL enabled = lid_automation_enabled();
    NSInteger threshold = lid_angle_threshold();

    gLidAutomationMenuItem.enabled = available;
    gLidAutomationMenuItem.state =
        available && enabled ? NSControlStateValueOn
                             : NSControlStateValueOff;
    gLidAutomationMenuItem.title = localized(
        available ? @"menu.lid_automation"
                  : @"menu.lid_automation.sensor_unavailable");
    gLidAngleRootItem.enabled = available;
    for (NSMenuItem *item in gLidAngleMenuItems) {
        item.state = item.tag == threshold ? NSControlStateValueOn
                                           : NSControlStateValueOff;
    }
}

static NSString *bluetooth_presence_address(void) {
    return [[NSUserDefaults standardUserDefaults]
        stringForKey:ACUBluetoothPresenceAddressKey];
}

static NSString *normalized_bluetooth_address(NSString *address) {
    if (![address isKindOfClass:[NSString class]] || address.length == 0) {
        return nil;
    }
    NSString *normalized = [address stringByReplacingOccurrencesOfString:@":"
                                                               withString:@""];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"-"
                                                       withString:@""];
    normalized = [normalized stringByReplacingOccurrencesOfString:@" "
                                                       withString:@""];
    normalized = normalized.uppercaseString;
    return normalized.length > 0 ? normalized : nil;
}

static BOOL bluetooth_presence_enabled(void) {
    return [[NSUserDefaults standardUserDefaults]
        boolForKey:ACUBluetoothPresenceEnabledKey];
}

static void update_bluetooth_presence_menu(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *address = bluetooth_presence_address();
    NSString *name = [defaults stringForKey:ACUBluetoothPresenceNameKey];
    BOOL configured = address.length > 0;
    gBluetoothPresenceToggleItem.state =
        bluetooth_presence_enabled() ? NSControlStateValueOn
                                     : NSControlStateValueOff;
    gBluetoothPresenceRootItem.state = gBluetoothPresenceToggleItem.state;
    gBluetoothPresenceToggleItem.enabled = configured;
    gBluetoothPresenceRootItem.title =
        configured && name.length > 0
            ? [NSString stringWithFormat:localized(
                                             @"menu.bluetooth_presence.format"),
                                         name]
            : localized(@"menu.bluetooth_presence");
}

static void update_bluetooth_device_menu(void) {
    if (gBluetoothDeviceMenu == nil) {
        return;
    }
    while (gBluetoothDeviceMenu.numberOfItems > 2) {
        [gBluetoothDeviceMenu removeItemAtIndex:2];
    }

    [gBluetoothDeviceMenu addItem:[NSMenuItem separatorItem]];
    NSMutableDictionary<NSString *, IOBluetoothDevice *> *devicesByAddress =
        [NSMutableDictionary new];
    for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
        NSString *addressKey =
            normalized_bluetooth_address(device.addressString);
        if (addressKey != nil && devicesByAddress[addressKey] == nil) {
            devicesByAddress[addressKey] = device;
        }
    }
    NSArray<IOBluetoothDevice *> *devices =
        [devicesByAddress.allValues sortedArrayUsingComparator:
            ^NSComparisonResult(IOBluetoothDevice *left,
                                IOBluetoothDevice *right) {
              NSComparisonResult nameOrder =
                  [left.nameOrAddress localizedCaseInsensitiveCompare:
                                           right.nameOrAddress];
              if (nameOrder != NSOrderedSame) {
                  return nameOrder;
              }
              return [left.addressString localizedCaseInsensitiveCompare:
                                              right.addressString];
            }];
    if (devices.count == 0) {
        NSMenuItem *empty = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.bluetooth_presence.no_devices")
                   action:nil
            keyEquivalent:@""];
        empty.enabled = NO;
        [gBluetoothDeviceMenu addItem:empty];
    }
    NSString *selectedAddressKey =
        normalized_bluetooth_address(bluetooth_presence_address());
    for (IOBluetoothDevice *device in devices) {
        NSString *address = device.addressString;
        NSString *addressKey = normalized_bluetooth_address(address);
        NSString *name = device.nameOrAddress ?: address;
        NSMenuItem *item = [[NSMenuItem alloc]
            initWithTitle:[NSString stringWithFormat:
                                        localized(
                                            @"menu.bluetooth_presence.device_format"),
                                    name,
                                    address]
                   action:@selector(selectBluetoothPresenceDevice:)
            keyEquivalent:@""];
        item.target = gMenuTarget;
        item.representedObject = address;
        item.state = [addressKey isEqualToString:selectedAddressKey]
                         ? NSControlStateValueOn
                         : NSControlStateValueOff;
        [gBluetoothDeviceMenu addItem:item];
    }
    update_bluetooth_presence_menu();
}

static void update_launch_at_login_menu(void) {
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    gLaunchAtLoginMenuItem.state =
        status == SMAppServiceStatusEnabled ? NSControlStateValueOn
                                            : NSControlStateValueOff;
    gLaunchAtLoginMenuItem.title = localized(
        status == SMAppServiceStatusRequiresApproval
            ? @"menu.launch_at_login.approval_required"
            : @"menu.launch_at_login");
}

static void show_launch_at_login_error(NSString *action, NSError *error) {
    acuLog(8, (char *)[NSString stringWithFormat:@"%@ login item failed: %@", action, error].UTF8String);
    NSAlert *alert = [NSAlert new];
    alert.messageText = localized(@"alert.login_item.title");
    alert.informativeText =
        error.localizedDescription ?: localized(@"alert.unknown_error");
    [alert addButtonWithTitle:localized(@"button.ok")];
    [alert runModal];
}

@interface ACUMenuTarget : NSObject <NSMenuDelegate>
- (void)enable:(id)sender;
- (void)toggleKeepAwake:(id)sender;
- (void)toggleClamshell:(id)sender;
- (void)removeClamshell:(id)sender;
- (void)toggleLaunchAtLogin:(id)sender;
- (void)testProtection:(id)sender;
- (void)diagnostics:(id)sender;
- (void)toggleLidAutomation:(id)sender;
- (void)selectLidAngle:(id)sender;
- (void)toggleBluetoothPresence:(id)sender;
- (void)selectBluetoothPresenceDevice:(id)sender;
- (void)selectShieldBackground:(id)sender;
- (void)toggleIdleDimming:(id)sender;
- (void)selectHotKey:(id)sender;
- (void)openWebsite:(id)sender;
- (void)quit:(id)sender;
@end

@implementation ACUMenuTarget
- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    BOOL showAdvancedItems =
        ([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0;
    gTestProtectionMenuItem.hidden = !showAdvancedItems;
    gDiagnosticsMenuItem.hidden = !showAdvancedItems;
    update_launch_at_login_menu();
    update_bluetooth_device_menu();
    update_idle_dimming_menu();
}
- (void)enable:(id)sender {
    (void)sender;
    acuMenuAction(ACU_MENU_ENABLE);
}
- (void)toggleKeepAwake:(id)sender {
    (void)sender;
    acuMenuAction(ACU_MENU_KEEP_AWAKE);
}
- (void)toggleClamshell:(id)sender {
    acuMenuAction(ACU_MENU_CLAMSHELL);
}
- (void)removeClamshell:(id)sender {
    acuMenuAction(ACU_MENU_CLAMSHELL_REMOVE);
}
- (void)toggleLaunchAtLogin:(id)sender {
    (void)sender;
    SMAppService *service = SMAppService.mainAppService;
    if (service.status == SMAppServiceStatusRequiresApproval) {
        [SMAppService openSystemSettingsLoginItems];
        update_launch_at_login_menu();
        return;
    }

    NSError *error = nil;
    BOOL unregistering = service.status == SMAppServiceStatusEnabled;
    BOOL succeeded = unregistering
                         ? [service unregisterAndReturnError:&error]
                         : [service registerAndReturnError:&error];
    if (!succeeded) {
        NSString *action = unregistering ? @"unregister" : @"register";
        show_launch_at_login_error(action, error);
    }
    update_launch_at_login_menu();
}
- (void)testProtection:(id)sender {
    (void)sender;
    acuMenuAction(ACU_MENU_TEST);
}
- (void)diagnostics:(id)sender {
    (void)sender;
    acuMenuAction(ACU_MENU_DIAGNOSTICS);
}
- (void)openWebsite:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace]
        openURL:[NSURL URLWithString:@"https://acu.rectcircle.cn/#donate"]];
}
- (void)toggleLidAutomation:(id)sender {
    (void)sender;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL enabled = !lid_automation_enabled();
    [defaults setBool:enabled forKey:ACULidAutomationEnabledKey];
    update_lid_automation_menu();
    acuMenuAction(ACU_MENU_LID_CONFIGURATION);
}
- (void)selectLidAngle:(id)sender {
    NSInteger threshold = [sender tag];
    if (threshold != 30 && threshold != 45 && threshold != 60) {
        return;
    }
    [[NSUserDefaults standardUserDefaults]
        setInteger:threshold
            forKey:ACULidAngleThresholdKey];
    update_lid_automation_menu();
    acuMenuAction(ACU_MENU_LID_CONFIGURATION);
}
- (void)toggleBluetoothPresence:(id)sender {
    (void)sender;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL enabled = !bluetooth_presence_enabled();
    [defaults setBool:enabled forKey:ACUBluetoothPresenceEnabledKey];
    update_bluetooth_presence_menu();
    acuMenuAction(ACU_MENU_BLUETOOTH_CONFIGURATION);
}
- (void)selectBluetoothPresenceDevice:(id)sender {
    NSString *address = [sender representedObject];
    if (![address isKindOfClass:[NSString class]] || address.length == 0) {
        return;
    }
    IOBluetoothDevice *device =
        [IOBluetoothDevice deviceWithAddressString:address];
    if (device == nil) {
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:address forKey:ACUBluetoothPresenceAddressKey];
    [defaults setObject:device.nameOrAddress ?: address
                 forKey:ACUBluetoothPresenceNameKey];
    update_bluetooth_device_menu();
    acuMenuAction(ACU_MENU_BLUETOOTH_CONFIGURATION);
}
- (void)selectShieldBackground:(id)sender {
    NSInteger style = [sender tag];
    if (style != ACUShieldBackgroundSystem &&
        style != ACUShieldBackgroundBlack) {
        return;
    }
    [[NSUserDefaults standardUserDefaults]
        setInteger:style
            forKey:ACUShieldBackgroundPreferenceKey];
    update_shield_background_menu();
}
- (void)toggleIdleDimming:(id)sender {
    (void)sender;
    acu_set_idle_dimming_enabled(idle_dimming_enabled() ? 0 : 1);
}
- (void)selectHotKey:(id)sender {
    ACUHotKeyPreset preset = (ACUHotKeyPreset)[sender tag];
    ACUHotKeyPreset previous = (ACUHotKeyPreset)gCurrentHotKeyPreset;
    if (!register_global_hotkey(preset)) {
        BOOL restored = register_global_hotkey(previous);
        update_hotkey_menu(previous, restored);
        NSAlert *alert = [NSAlert new];
        alert.messageText = localized(@"alert.hotkey_unavailable.title");
        alert.informativeText =
            localized(@"alert.hotkey_unavailable.message");
        [alert addButtonWithTitle:localized(@"button.ok")];
        [alert runModal];
        return;
    }
    [[NSUserDefaults standardUserDefaults]
        setInteger:preset
            forKey:ACUHotKeyPreferenceKey];
    update_hotkey_menu(preset, YES);
}
- (void)quit:(id)sender {
    (void)sender;
    acuMenuAction(ACU_MENU_QUIT);
}
@end

int acu_init_menu(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        start_session_lock_observer();
        register_power_reconfiguration_callback();
        gBluetoothConnectObserver = [ACUBluetoothDisconnectObserver new];
        gBluetoothConnectNotification = [IOBluetoothDevice
            registerForConnectNotifications:gBluetoothConnectObserver
            selector:@selector(deviceConnected:fromDevice:)];
        if (gBluetoothConnectNotification == nil) {
            acu_log_warning("acu: Bluetooth connect notifications unavailable; polling fallback active");
        }

        gMenuTarget = [ACUMenuTarget new];
        gStatusItem = [[NSStatusBar systemStatusBar]
            statusItemWithLength:NSVariableStatusItemLength];
        if (gStatusItem == nil) {
            return 0;
        }

        NSString *statusIconPath =
            [[NSBundle mainBundle] pathForResource:@"StatusIconTemplate"
                                            ofType:@"pdf"];
        NSImage *statusIcon =
            [[NSImage alloc] initWithContentsOfFile:statusIconPath];
        if (statusIcon != nil) {
            statusIcon.template = YES;
            statusIcon.size = NSMakeSize(18.0, 18.0);
            gStatusItem.button.image = statusIcon;
            gStatusItem.button.imagePosition = NSImageOnly;
        } else {
            gStatusItem.button.title = @"ACU";
        }
        gStatusItem.button.accessibilityLabel = @"ACU";
        NSMenu *menu = [NSMenu new];
        menu.delegate = gMenuTarget;
        gStateItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        set_state_item_title(localized(@"state.disabled"));
        [gStateItem setEnabled:NO];
        [menu addItem:gStateItem];
        [menu addItem:[NSMenuItem separatorItem]];

        gEnableMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(
                                                  @"menu.enable_protection")
                                      action:@selector(enable:)
                               keyEquivalent:@""];
        gEnableMenuItem.target = gMenuTarget;
        [menu addItem:gEnableMenuItem];

        gKeepAwakeMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.keep_awake")
                                      action:@selector(toggleKeepAwake:)
                               keyEquivalent:@""];
        gKeepAwakeMenuItem.target = gMenuTarget;
        [menu addItem:gKeepAwakeMenuItem];
        gClamshellRootItem = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.clamshell") action:nil keyEquivalent:@""];
        NSMenu *clamshellMenu = [[NSMenu alloc] initWithTitle:localized(@"menu.clamshell")];
        gClamshellRootItem.submenu = clamshellMenu;
        [menu addItem:gClamshellRootItem];
        gClamshellMenuItem = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.clamshell.enable")
            action:@selector(toggleClamshell:) keyEquivalent:@""];
        gClamshellMenuItem.target = gMenuTarget;
        [clamshellMenu addItem:gClamshellMenuItem];
        NSMenuItem *removeClamshell = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.clamshell.remove")
            action:@selector(removeClamshell:) keyEquivalent:@""];
        removeClamshell.target = gMenuTarget;
        [clamshellMenu addItem:removeClamshell];


        gBluetoothPresenceRootItem = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.bluetooth_presence")
                   action:nil
            keyEquivalent:@""];
        gBluetoothDeviceMenu =
            [[NSMenu alloc] initWithTitle:localized(
                                            @"menu.bluetooth_presence")];
        gBluetoothPresenceToggleItem = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.bluetooth_presence.toggle")
                   action:@selector(toggleBluetoothPresence:)
            keyEquivalent:@""];
        gBluetoothPresenceToggleItem.target = gMenuTarget;
        [gBluetoothDeviceMenu addItem:gBluetoothPresenceToggleItem];
        gBluetoothPresenceStatusItem = [[NSMenuItem alloc]
            initWithTitle:localized(@"menu.bluetooth_presence.disabled")
                   action:nil
            keyEquivalent:@""];
        gBluetoothPresenceStatusItem.enabled = NO;
        [gBluetoothDeviceMenu addItem:gBluetoothPresenceStatusItem];
        [gBluetoothDeviceMenu addItem:[NSMenuItem separatorItem]];
        gBluetoothPresenceRootItem.submenu = gBluetoothDeviceMenu;
        [menu addItem:gBluetoothPresenceRootItem];

        NSMenuItem *shieldBackgroundRootItem =
            [[NSMenuItem alloc] initWithTitle:localized(
                                                  @"menu.shield_background")
                                      action:nil
                               keyEquivalent:@""];
        NSMenu *shieldBackgroundMenu =
            [[NSMenu alloc] initWithTitle:localized(
                                              @"menu.shield_background")];
        NSArray<NSString *> *backgroundTitles =
            @[localized(@"menu.background.system"),
              localized(@"menu.background.black")];
        NSMutableArray<NSMenuItem *> *backgroundItems =
            [NSMutableArray new];
        for (NSInteger index = 0; index < backgroundTitles.count; index++) {
            NSMenuItem *item =
                [[NSMenuItem alloc]
                    initWithTitle:backgroundTitles[index]
                          action:@selector(selectShieldBackground:)
                   keyEquivalent:@""];
            item.target = gMenuTarget;
            item.tag = index;
            [shieldBackgroundMenu addItem:item];
            [backgroundItems addObject:item];
        }
        gShieldBackgroundMenuItems = backgroundItems;
        shieldBackgroundRootItem.submenu = shieldBackgroundMenu;
        [menu addItem:shieldBackgroundRootItem];

        gIdleDimmingMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.idle_dimming")
                                      action:@selector(toggleIdleDimming:)
                               keyEquivalent:@""];
        gIdleDimmingMenuItem.target = gMenuTarget;
        [menu addItem:gIdleDimmingMenuItem];

        gLidAutomationMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(
                                                  @"menu.lid_automation")
                                      action:@selector(toggleLidAutomation:)
                               keyEquivalent:@""];
        gLidAutomationMenuItem.target = gMenuTarget;
        [menu addItem:gLidAutomationMenuItem];

        gLidAngleRootItem =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.lid_angle")
                                      action:nil
                               keyEquivalent:@""];
        NSMenu *lidAngleMenu =
            [[NSMenu alloc] initWithTitle:localized(@"menu.lid_angle")];
        NSMutableArray<NSMenuItem *> *lidAngleItems = [NSMutableArray new];
        for (NSNumber *threshold in @[@30, @45, @60]) {
            NSMenuItem *item =
                [[NSMenuItem alloc]
                    initWithTitle:[NSString stringWithFormat:@"%@°",
                                                            threshold]
                          action:@selector(selectLidAngle:)
                   keyEquivalent:@""];
            item.target = gMenuTarget;
            item.tag = threshold.integerValue;
            [lidAngleMenu addItem:item];
            [lidAngleItems addObject:item];
        }
        gLidAngleMenuItems = lidAngleItems;
        gLidAngleRootItem.submenu = lidAngleMenu;
        [menu addItem:gLidAngleRootItem];

        gTestProtectionMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(
                                                  @"menu.test_protection")
                                      action:@selector(testProtection:)
                               keyEquivalent:@""];
        gTestProtectionMenuItem.target = gMenuTarget;
        gTestProtectionMenuItem.hidden = YES;
        [menu addItem:gTestProtectionMenuItem];

        gDiagnosticsMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.diagnostics")
                                      action:@selector(diagnostics:)
                               keyEquivalent:@""];
        gDiagnosticsMenuItem.target = gMenuTarget;
        gDiagnosticsMenuItem.hidden = YES;
        [menu addItem:gDiagnosticsMenuItem];

        gHotKeyRootItem =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.hotkey")
                                      action:nil
                               keyEquivalent:@""];
        NSMenu *hotKeyMenu =
            [[NSMenu alloc] initWithTitle:localized(@"menu.hotkey")];
        NSArray<NSString *> *titles = @[
          [NSString stringWithFormat:@"⌃⌥⌘L%@",
                                     localized(@"label.default")],
          @"⌃⌥⌘P",
          @"⌃⌥⌘A",
          localized(@"menu.hotkey.disabled"),
        ];
        NSMutableArray<NSMenuItem *> *items = [NSMutableArray new];
        for (NSInteger index = 0; index < titles.count; index++) {
            NSMenuItem *item =
                [[NSMenuItem alloc] initWithTitle:titles[index]
                                          action:@selector(selectHotKey:)
                                   keyEquivalent:@""];
            item.target = gMenuTarget;
            item.tag = index;
            [hotKeyMenu addItem:item];
            [items addObject:item];
        }
        gHotKeyMenuItems = items;
        gHotKeyRootItem.submenu = hotKeyMenu;
        [menu addItem:gHotKeyRootItem];

        [menu addItem:[NSMenuItem separatorItem]];
        gLaunchAtLoginMenuItem =
            [[NSMenuItem alloc] initWithTitle:localized(
                                                  @"menu.launch_at_login")
                                      action:@selector(toggleLaunchAtLogin:)
                               keyEquivalent:@""];
        gLaunchAtLoginMenuItem.target = gMenuTarget;
        [menu addItem:gLaunchAtLoginMenuItem];

        NSMenuItem *website =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.open_website")
                                      action:@selector(openWebsite:)
                               keyEquivalent:@""];
        website.target = gMenuTarget;
        [menu addItem:website];

        NSMenuItem *quit =
            [[NSMenuItem alloc] initWithTitle:localized(@"menu.quit")
                                      action:@selector(quit:)
                               keyEquivalent:@"q"];
        quit.target = gMenuTarget;
        [menu addItem:quit];
        gStatusItem.menu = menu;

        NSInteger storedPreset =
            [[NSUserDefaults standardUserDefaults]
                integerForKey:ACUHotKeyPreferenceKey];
        if (storedPreset < ACUHotKeyPresetDefault ||
            storedPreset > ACUHotKeyPresetDisabled) {
            storedPreset = ACUHotKeyPresetDefault;
        }
        BOOL available =
            register_global_hotkey((ACUHotKeyPreset)storedPreset);
        update_hotkey_menu(available ? (ACUHotKeyPreset)storedPreset
                                     : ACUHotKeyPresetDisabled,
                           available);
        initialize_lid_angle_sensor();
        update_lid_automation_menu();
        gBluetoothConnectionsInFlight = [NSMutableSet new];
        gBluetoothConnectionDelegate =
            [ACUBluetoothConnectionDelegate new];
        update_bluetooth_presence_menu();
        update_shield_background_menu();
        update_idle_dimming_menu();
        update_launch_at_login_menu();
        // 进程重启后立即恢复防锁屏的勾选状态（不必等子进程上报 awake）。
        if (acu_keep_awake_persisted()) {
            gKeepAwakeMenuItem.state = NSControlStateValueOn;
        }
        return 1;
    }
}

void acu_run_app(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        gMainQueueDraining = true;
        [NSApp run];
    }
}

void acu_stop_app(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp terminate:nil];
    });
}

char *acu_localized_string(const char *key) {
    if (key == NULL) {
        return NULL;
    }
    @autoreleasepool {
        NSString *value =
            localized([NSString stringWithUTF8String:key]);
        return strdup(value.UTF8String);
    }
}

void acu_set_menu_state(const char *state) {
    if (state == NULL) {
        return;
    }
    NSString *value = [NSString stringWithUTF8String:state];
    on_main_sync(^{
      set_state_item_title(value);
    });
}

void acu_set_keep_awake_active(int active) {
    on_main_sync(^{
      gKeepAwakeMenuItem.state =
          active ? NSControlStateValueOn : NSControlStateValueOff;
    });
}

void acu_set_clamshell_active(int active) {
    on_main_sync(^{
        gClamshellMenuItem.state = active ? NSControlStateValueOn : NSControlStateValueOff;
        gClamshellRootItem.state = gClamshellMenuItem.state;
    });
}

static int show_alert(const char *title, const char *message, int confirm, NSString *button) {
    if (title == NULL || message == NULL) {
        return 0;
    }
    NSString *alertTitle = [NSString stringWithUTF8String:title];
    NSString *alertMessage = [NSString stringWithUTF8String:message];
    __block NSInteger response = NSAlertFirstButtonReturn;
    on_main_sync(^{
      NSAlert *alert = [NSAlert new];
      alert.messageText = alertTitle;
      alert.informativeText = alertMessage;
      [alert addButtonWithTitle:button ?: localized(
                                    confirm ? @"button.continue"
                                            : @"button.ok")];
      if (confirm) {
          [alert addButtonWithTitle:localized(@"button.cancel")];
      }
      response = [alert runModal];
    });
    return response == NSAlertFirstButtonReturn;
}

int acu_show_alert(const char *title, const char *message, int confirm) {
    return show_alert(title, message, confirm, nil);
}

int acu_show_confirmation(const char *title, const char *message, const char *button) {
    if (button == NULL) return 0;
    return show_alert(title, message, 1, [NSString stringWithUTF8String:button]);
}

static BOOL permission_granted(uint32_t permission) {
    if (permission == ACU_PREFLIGHT_ACCESSIBILITY) {
        return AXIsProcessTrusted();
    }
    if (permission == ACU_PREFLIGHT_LISTEN_EVENTS) {
        return CGPreflightListenEventAccess();
    }
    return NO;
}

static void restart_application(void) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    task.arguments = @[
      @"-c",
      @"while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$2\"",
      @"acu-restart",
      [NSString stringWithFormat:@"%d", getpid()],
      [NSBundle mainBundle].bundlePath,
    ];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];

    NSError *error = nil;
    if ([task launchAndReturnError:&error]) {
        [NSApp terminate:nil];
        return;
    }

    NSAlert *alert = [NSAlert new];
    alert.messageText = localized(@"alert.restart_failed.title");
    alert.informativeText = error.localizedDescription;
    [alert addButtonWithTitle:localized(@"button.ok")];
    [alert runModal];
}

static void monitor_permission_until_granted(uint32_t permission) {
    [gPermissionPollTimer invalidate];
    gPermissionPollTimer =
        [NSTimer scheduledTimerWithTimeInterval:0.5
                                         repeats:YES
                                           block:^(NSTimer *timer) {
      if (!permission_granted(permission)) {
          return;
      }
      [timer invalidate];
      gPermissionPollTimer = nil;
      [NSApp activateIgnoringOtherApps:YES];

      NSAlert *alert = [NSAlert new];
      alert.messageText = localized(@"alert.permission_enabled.title");
      alert.informativeText =
          localized(@"alert.permission_enabled.message");
      [alert addButtonWithTitle:localized(@"button.restart_now")];
      [alert addButtonWithTitle:localized(@"button.later")];
      if ([alert runModal] == NSAlertFirstButtonReturn) {
          restart_application();
      }
    }];
}

void acu_show_preflight_alert(const char *title,
                              const char *message,
                              uint32_t failures) {
    if (title == NULL || message == NULL) {
        return;
    }
    NSString *alertTitle = [NSString stringWithUTF8String:title];
    NSString *alertMessage = [NSString stringWithUTF8String:message];
    BOOL needsAccessibility =
        (failures &
         (ACU_PREFLIGHT_ACCESSIBILITY | ACU_PREFLIGHT_POST_EVENTS)) != 0;
    BOOL needsListenEvents =
        !needsAccessibility &&
        (failures & ACU_PREFLIGHT_LISTEN_EVENTS) != 0;

    on_main_sync(^{
      NSAlert *alert = [NSAlert new];
      alert.messageText = alertTitle;
      if (needsAccessibility || needsListenEvents) {
          alert.informativeText = [alertMessage
              stringByAppendingString:localized(
                                          @"preflight.instructions")];
      } else {
          alert.informativeText = alertMessage;
      }

      NSMutableArray<NSURL *> *settingsURLs = [NSMutableArray new];
      NSMutableArray<NSNumber *> *permissions = [NSMutableArray new];
      if (needsAccessibility) {
          [alert addButtonWithTitle:localized(
                                        @"button.open_accessibility")];
          [settingsURLs addObject:[NSURL URLWithString:
              @"x-apple.systempreferences:com.apple.preference.security?"
               "Privacy_Accessibility"]];
          [permissions addObject:@(ACU_PREFLIGHT_ACCESSIBILITY)];
      }
      if (needsListenEvents) {
          [alert addButtonWithTitle:localized(
                                        @"button.open_input_monitoring")];
          [settingsURLs addObject:[NSURL URLWithString:
              @"x-apple.systempreferences:com.apple.preference.security?"
               "Privacy_ListenEvent"]];
          [permissions addObject:@(ACU_PREFLIGHT_LISTEN_EVENTS)];
      }
      [alert addButtonWithTitle:localized(
                                    settingsURLs.count == 0
                                        ? @"button.ok"
                                        : @"button.later")];

      NSInteger response = [alert runModal];
      NSInteger selectedIndex = response - NSAlertFirstButtonReturn;
      if (selectedIndex >= 0 &&
          selectedIndex < (NSInteger)settingsURLs.count) {
          [[NSWorkspace sharedWorkspace]
              openURL:settingsURLs[(NSUInteger)selectedIndex]];
          monitor_permission_until_granted(
              permissions[(NSUInteger)selectedIndex].unsignedIntValue);
      }
    });
}

static BOOL preference_forced(CFStringRef key, CFStringRef domain) {
    return CFPreferencesAppValueIsForced(key, domain);
}

int acu_managed_policy_status(void) {
    if (preference_forced(CFSTR("idleTime"), CFSTR("com.apple.screensaver")) ||
        preference_forced(CFSTR("askForPassword"), CFSTR("com.apple.screensaver")) ||
        preference_forced(CFSTR("askForPasswordDelay"), CFSTR("com.apple.screensaver")) ||
        preference_forced(CFSTR("DisableScreenLockImmediate"), CFSTR("com.apple.loginwindow"))) {
        return 1;
    }
    return 0;
}

int acu_session_locked(void) {
    int locked = 0;
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (session == NULL) {
        return 0;
    }
    CFBooleanRef value =
        CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
    if (value != NULL && CFGetTypeID(value) == CFBooleanGetTypeID()) {
        locked = CFBooleanGetValue(value) ? 1 : 0;
    }
    CFRelease(session);
    return locked;
}

int acu_lid_automation_enabled(void) {
    return lid_automation_enabled() ? 1 : 0;
}

double acu_lid_angle_threshold(void) {
    return (double)lid_angle_threshold();
}

int acu_read_lid_angle(double *angle) {
    if (angle == NULL) {
        return 0;
    }
    if (!initialize_lid_angle_sensor()) {
        return 0;
    }

    pthread_mutex_lock(&gLidAngleMutex);
    uint8_t report[8] = {0};
    CFIndex length = sizeof(report);
    IOReturn result =
        IOHIDDeviceGetReport(gLidAngleDevice,
                             kIOHIDReportTypeFeature,
                             gLidAngleReportID,
                             report,
                             &length);
    BOOL valid = result == kIOReturnSuccess && length >= 3;
    if (valid) {
        uint16_t raw = ((uint16_t)report[2] << 8) | report[1];
        valid = raw <= 180;
        if (valid) {
            *angle = (double)raw;
        }
    }
    pthread_mutex_unlock(&gLidAngleMutex);
    if (!valid) {
        return 0;
    }

    pthread_mutex_lock(&gLidAngleMutex);
    if (gLidAngleKnown) {
        if (fabs(*angle - gLidAnglePrevious) >= 0.5) {
            acuLidAngleChanged();
        }
    }
    gLidAnglePrevious = *angle;
    gLidAngleKnown = YES;
    pthread_mutex_unlock(&gLidAngleMutex);
    return 1;
}

int acu_has_external_display(void) {
    CGDirectDisplayID displays[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    for (uint32_t index = 0; index < count; index++) {
        if (!CGDisplayIsBuiltin(displays[index])) {
            return 1;
        }
    }
    return 0;
}

int acu_preflight(int request_permissions) {
    int failures = 0;
    NSDictionary *options =
        @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(request_permissions != 0)};
    BOOL accessibilityTrusted =
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
    if (!accessibilityTrusted) {
        failures |= ACU_PREFLIGHT_ACCESSIBILITY;
    } else {
        if (!CGPreflightListenEventAccess()) {
            if (request_permissions) {
                CGRequestListenEventAccess();
            }
            failures |= ACU_PREFLIGHT_LISTEN_EVENTS;
        }
        if (!CGPreflightPostEventAccess()) {
            if (request_permissions) {
                CGRequestPostEventAccess();
            }
            failures |= ACU_PREFLIGHT_POST_EVENTS;
        }
    }

    LAContext *context = [LAContext new];
    NSError *error = nil;
    if (![context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        failures |= ACU_PREFLIGHT_AUTH;
    }
    if ([NSScreen screens].count == 0) {
        failures |= ACU_PREFLIGHT_DISPLAY;
    }
    if (acu_session_locked()) {
        failures |= ACU_PREFLIGHT_SESSION_LOCKED;
    }
    return failures;
}

int acu_preflight_keep_awake(int request_permissions) {
    int failures = 0;
    NSDictionary *options =
        @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(request_permissions != 0)};
    BOOL accessibilityTrusted =
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
    if (!accessibilityTrusted) {
        failures |= ACU_PREFLIGHT_ACCESSIBILITY;
    } else if (!CGPreflightPostEventAccess()) {
        if (request_permissions) {
            CGRequestPostEventAccess();
        }
        failures |= ACU_PREFLIGHT_POST_EVENTS;
    }
    if ([NSScreen screens].count == 0) {
        failures |= ACU_PREFLIGHT_DISPLAY;
    }
    if (acu_session_locked()) {
        failures |= ACU_PREFLIGHT_SESSION_LOCKED;
    }
    return failures;
}

static BOOL refresh_authentication_pid(void) {
    __block pid_t authenticationPID = 0;
    __block pid_t fallbackPID = 0;
    on_main_sync(^{
      for (NSRunningApplication *application
               in [[NSWorkspace sharedWorkspace] runningApplications]) {
          NSString *bundleID = application.bundleIdentifier ?: @"";
          NSString *path = application.executableURL.path ?: @"";
          if ([bundleID isEqualToString:@"com.apple.LocalAuthentication.UIAgent"]) {
              authenticationPID = application.processIdentifier;
              break;
          }
          if ([bundleID hasPrefix:@"com.apple.LocalAuthentication"] ||
              [path containsString:@"LocalAuthentication"]) {
              fallbackPID = application.processIdentifier;
          }
      }
    });
    atomic_store(&gAuthenticationPID,
                 authenticationPID != 0 ? authenticationPID : fallbackPID);
    return authenticationPID != 0;
}

static CGEventRef event_callback(CGEventTapProxy proxy,
                                 CGEventType type,
                                 CGEventRef event,
                                 void *context) {
    (void)proxy;
    (void)context;
    if (type == kCGEventTapDisabledByTimeout ||
        type == kCGEventTapDisabledByUserInput) {
        if (gEventTap != NULL) {
            CGEventTapEnable(gEventTap, true);
            if (!CGEventTapIsEnabled(gEventTap)) {
                acuTapDegraded();
            }
        }
        return event;
    }

    int64_t marker =
        CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    if ((uint64_t)marker == gEventMarker) {
        return event;
    }

    int64_t stateID =
        CGEventGetIntegerValueField(event, kCGEventSourceStateID);
    int64_t sourcePID =
        CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID);
    BOOL physical =
        stateID == kCGEventSourceStateHIDSystemState || sourcePID <= 0;

    if (atomic_load(&gAuthenticationMode)) {
        if (!physical) {
            return event;
        }

        pid_t authenticationPID = atomic_load(&gAuthenticationPID);
        if (authenticationPID <= 0) {
            return NULL;
        }
        int64_t targetPID =
            CGEventGetIntegerValueField(event, kCGEventTargetUnixProcessID);
        if (targetPID == authenticationPID || targetPID == getpid()) {
            return event;
        }

        CGEventRef forwarded = CGEventCreateCopy(event);
        if (forwarded != NULL) {
            CGEventSetIntegerValueField(
                forwarded, kCGEventSourceUserData, (int64_t)gEventMarker);
            CGEventPostToPid(authenticationPID, forwarded);
            CFRelease(forwarded);
        }
        return NULL;
    }

    if (!physical) {
        return event;
    }

    acuPhysicalActivity();

    if (type == kCGEventKeyDown) {
        int64_t keycode =
            CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (keycode == 36 || keycode == 76) {
            acuGuardianEnter();
        }
    }
    return NULL;
}

static void *event_thread_main(void *unused) {
    (void)unused;
    @autoreleasepool {
        CGEventMask mask =
            CGEventMaskBit(kCGEventKeyDown) |
            CGEventMaskBit(kCGEventKeyUp) |
            CGEventMaskBit(kCGEventFlagsChanged) |
            CGEventMaskBit(kCGEventLeftMouseDown) |
            CGEventMaskBit(kCGEventLeftMouseUp) |
            CGEventMaskBit(kCGEventRightMouseDown) |
            CGEventMaskBit(kCGEventRightMouseUp) |
            CGEventMaskBit(kCGEventOtherMouseDown) |
            CGEventMaskBit(kCGEventOtherMouseUp) |
            CGEventMaskBit(kCGEventMouseMoved) |
            CGEventMaskBit(kCGEventLeftMouseDragged) |
            CGEventMaskBit(kCGEventRightMouseDragged) |
            CGEventMaskBit(kCGEventOtherMouseDragged) |
            CGEventMaskBit(kCGEventScrollWheel);

        CFMachPortRef tap =
            CGEventTapCreate(kCGHIDEventTap,
                             kCGHeadInsertEventTap,
                             kCGEventTapOptionDefault,
                             mask,
                             event_callback,
                             NULL);

        if (tap == NULL) {
            pthread_mutex_lock(&gEventMutex);
            gEventStartResult = 0;
            gEventStarted = 1;
            pthread_cond_signal(&gEventCondition);
            pthread_mutex_unlock(&gEventMutex);
            return NULL;
        }

        CFRunLoopSourceRef source =
            CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
        if (source == NULL) {
            CFRelease(tap);
            pthread_mutex_lock(&gEventMutex);
            gEventStartResult = 0;
            gEventStarted = 1;
            pthread_cond_signal(&gEventCondition);
            pthread_mutex_unlock(&gEventMutex);
            return NULL;
        }
        CFRunLoopRef runLoop = CFRunLoopGetCurrent();
        CFRetain(runLoop);
        CFRunLoopAddSource(runLoop, source, kCFRunLoopCommonModes);

        pthread_mutex_lock(&gEventMutex);
        gEventTap = tap;
        gEventRunLoop = runLoop;
        gEventStartResult = 1;
        gEventStarted = 1;
        pthread_cond_signal(&gEventCondition);
        pthread_mutex_unlock(&gEventMutex);

        CGEventTapEnable(tap, true);
        CFRunLoopRun();

        CFRunLoopRemoveSource(runLoop, source, kCFRunLoopCommonModes);
        pthread_mutex_lock(&gEventMutex);
        gEventRunLoop = NULL;
        gEventTap = NULL;
        pthread_mutex_unlock(&gEventMutex);
        CFRelease(source);
        CFRelease(runLoop);
        CFRelease(tap);
    }
    return NULL;
}

int acu_start_input_guard(uint64_t marker) {
    pthread_mutex_lock(&gEventMutex);
    if (gEventTap != NULL) {
        pthread_mutex_unlock(&gEventMutex);
        return 1;
    }
    gEventMarker = marker;
    gEventStarted = 0;
    gEventStartResult = 0;
    atomic_store(&gAuthenticationMode, false);
    atomic_store(&gAuthenticationPID, 0);
    if (pthread_create(&gEventThread, NULL, event_thread_main, NULL) != 0) {
        pthread_mutex_unlock(&gEventMutex);
        return 0;
    }
    while (!gEventStarted) {
        pthread_cond_wait(&gEventCondition, &gEventMutex);
    }
    int result = gEventStartResult;
    pthread_mutex_unlock(&gEventMutex);
    if (!result) {
        pthread_join(gEventThread, NULL);
        return result;
    }
    return result;
}

void acu_stop_input_guard(void) {
    pthread_mutex_lock(&gEventMutex);
    CFRunLoopRef runLoop = gEventRunLoop;
    if (runLoop != NULL) {
        CFRetain(runLoop);
    }
    pthread_mutex_unlock(&gEventMutex);
    if (runLoop == NULL) {
        return;
    }
    CFRunLoopStop(runLoop);
    CFRelease(runLoop);
    pthread_join(gEventThread, NULL);
}

void acu_set_input_authentication_mode(int enabled) {
    if (enabled) {
        refresh_authentication_pid();
        atomic_store(&gAuthenticationMode, true);
        return;
    }
    atomic_store(&gAuthenticationMode, false);
    atomic_store(&gAuthenticationPID, 0);
}

static NSDictionary *selected_desktop_wallpaper_choice(NSScreen *screen) {
    NSString *path =
        [NSHomeDirectory()
            stringByAppendingPathComponent:
                @"Library/Application Support/com.apple.wallpaper/"
                 "Store/Index.plist"];
    NSDictionary *store =
        [NSDictionary dictionaryWithContentsOfFile:path];
    NSNumber *displayNumber =
        screen.deviceDescription[@"NSScreenNumber"];
    CGDirectDisplayID displayID =
        (CGDirectDisplayID)displayNumber.unsignedIntValue;
    CFUUIDRef displayUUID = CGDisplayCreateUUIDFromDisplayID(displayID);
    NSString *displayKey = nil;
    if (displayUUID != NULL) {
        displayKey =
            CFBridgingRelease(
                CFUUIDCreateString(kCFAllocatorDefault, displayUUID));
        CFRelease(displayUUID);
    }

    NSDictionary *displayRecord =
        displayKey == nil ? nil : store[@"Displays"][displayKey];
    NSArray *choices =
        displayRecord[@"Desktop"][@"Content"][@"Choices"];
    if (![choices isKindOfClass:[NSArray class]] || choices.count == 0) {
        choices =
            store[@"Spaces"][@""]
                 [@"Default"][@"Desktop"][@"Content"][@"Choices"];
    }
    NSDictionary *choice =
        [choices isKindOfClass:[NSArray class]] ? choices.firstObject : nil;
    return [choice isKindOfClass:[NSDictionary class]] ? choice : nil;
}

static NSURL *wallpaper_extension_url(NSString *provider) {
    if (provider.length == 0) {
        return nil;
    }
    NSString *extensionProvider = provider;
    NSString *choicePrefix = @"com.apple.wallpaper.choice.";
    if ([provider hasPrefix:choicePrefix]) {
        extensionProvider =
            [@"com.apple.wallpaper.extension."
                stringByAppendingString:
                    [provider substringFromIndex:choicePrefix.length]];
    }
    NSURL *directory =
        [NSURL fileURLWithPath:@"/System/Library/ExtensionKit/Extensions"
                  isDirectory:YES];
    NSArray<NSURL *> *extensions =
        [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:directory
          includingPropertiesForKeys:nil
                             options:NSDirectoryEnumerationSkipsHiddenFiles
                               error:nil];
    for (NSURL *extension in extensions) {
        NSBundle *bundle = [NSBundle bundleWithURL:extension];
        if ([bundle.bundleIdentifier isEqualToString:provider] ||
            [bundle.bundleIdentifier isEqualToString:extensionProvider]) {
            return extension;
        }
    }
    return nil;
}

static BOOL image_can_fill_screen(NSURL *url, NSScreen *screen) {
    NSImage *image =
        url == nil ? nil : [[NSImage alloc] initWithContentsOfURL:url];
    if (image == nil || !image.isValid) {
        return NO;
    }
    NSInteger pixelWidth = 0;
    NSInteger pixelHeight = 0;
    for (NSImageRep *representation in image.representations) {
        pixelWidth = MAX(pixelWidth, representation.pixelsWide);
        pixelHeight = MAX(pixelHeight, representation.pixelsHigh);
    }
    CGFloat scale = screen.backingScaleFactor;
    return pixelWidth >= NSWidth(screen.frame) * scale &&
           pixelHeight >= NSHeight(screen.frame) * scale;
}

static NSURL *wallpaper_extension_preview_url(NSURL *extension,
                                              BOOL dark,
                                              NSScreen *screen) {
    if (extension == nil) {
        return nil;
    }
    NSURL *resources =
        [extension URLByAppendingPathComponent:@"Contents/Resources"
                                    isDirectory:YES];
    NSArray<NSString *> *names =
        dark
            ? @[@"thumbnail dark.heic", @"thumbnail.heic",
                @"thumbnail light.heic"]
            : @[@"thumbnail light.heic", @"thumbnail.heic",
                @"thumbnail dark.heic"];
    for (NSString *name in names) {
        NSURL *candidate =
            [resources URLByAppendingPathComponent:name isDirectory:NO];
        if (image_can_fill_screen(candidate, screen)) {
            return candidate;
        }
    }
    return nil;
}

static NSURL *wallpaper_file_url(id value) {
    if ([value isKindOfClass:[NSURL class]]) {
        NSURL *url = value;
        return url.isFileURL &&
                       [[NSFileManager defaultManager]
                           isReadableFileAtPath:url.path]
                   ? url
                   : nil;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *path = [(NSString *)value stringByExpandingTildeInPath];
        NSURL *url = [NSURL URLWithString:path];
        if (url.isFileURL &&
            [[NSFileManager defaultManager]
                isReadableFileAtPath:url.path]) {
            return url;
        }
        if ([[NSFileManager defaultManager] isReadableFileAtPath:path]) {
            return [NSURL fileURLWithPath:path];
        }
        return nil;
    }
    if ([value isKindOfClass:[NSData class]]) {
        BOOL stale = NO;
        NSURL *url =
            [NSURL URLByResolvingBookmarkData:value
                                       options:NSURLBookmarkResolutionWithoutUI |
                                               NSURLBookmarkResolutionWithoutMounting
                                 relativeToURL:nil
                           bookmarkDataIsStale:&stale
                                         error:nil];
        return url.isFileURL &&
                       [[NSFileManager defaultManager]
                           isReadableFileAtPath:url.path]
                   ? url
                   : nil;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        for (id child in (NSArray *)value) {
            NSURL *url = wallpaper_file_url(child);
            if (url != nil) {
                return url;
            }
        }
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictionary = value;
        NSString *relative = dictionary[@"relative"];
        if ([relative isKindOfClass:[NSString class]]) {
            NSURL *baseURL = wallpaper_file_url(dictionary[@"relativeTo"]);
            NSURL *url =
                [[NSURL URLWithString:relative relativeToURL:baseURL]
                    absoluteURL];
            if (url.isFileURL &&
                [[NSFileManager defaultManager]
                    isReadableFileAtPath:url.path]) {
                return url;
            }
        }
        for (id child in dictionary.allValues) {
            NSURL *url = wallpaper_file_url(child);
            if (url != nil) {
                return url;
            }
        }
    }
    return nil;
}

static NSURL *wallpaper_displayable_image_url(NSURL *url) {
    if (url == nil ||
        ![url.pathExtension.lowercaseString isEqualToString:@"madesktop"]) {
        return url;
    }
    NSDictionary *metadata =
        [NSDictionary dictionaryWithContentsOfURL:url];
    NSURL *thumbnail = wallpaper_file_url(metadata[@"thumbnailPath"]);
    return thumbnail != nil ? thumbnail : url;
}

static BOOL wallpaper_url_is_video(NSURL *url) {
    static NSSet<NSString *> *extensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      extensions = [NSSet setWithArray:@[@"m4v", @"mov", @"mp4"]];
    });
    return url != nil &&
           [extensions containsObject:url.pathExtension.lowercaseString];
}

static NSURL *wallpaper_sibling_video_url(NSURL *imageURL) {
    if (imageURL == nil || !imageURL.isFileURL) {
        return nil;
    }
    NSURL *videoURL =
        [[[imageURL URLByDeletingPathExtension]
            URLByAppendingPathExtension:@"mov"] standardizedURL];
    return [[NSFileManager defaultManager]
               isReadableFileAtPath:videoURL.path]
               ? videoURL
               : nil;
}

static NSDictionary *wallpaper_entry_with_id(id value,
                                              NSString *identifier) {
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictionary = value;
        if ([dictionary[@"id"] isEqualToString:identifier]) {
            return dictionary;
        }
        for (id child in dictionary.allValues) {
            NSDictionary *match =
                wallpaper_entry_with_id(child, identifier);
            if (match != nil) {
                return match;
            }
        }
    } else if ([value isKindOfClass:[NSArray class]]) {
        for (id child in (NSArray *)value) {
            NSDictionary *match =
                wallpaper_entry_with_id(child, identifier);
            if (match != nil) {
                return match;
            }
        }
    }
    return nil;
}

static NSDictionary *decode_wallpaper_configuration(NSData *data) {
    if (![data isKindOfClass:[NSData class]] || data.length == 0) {
        return nil;
    }
    id value =
        [NSPropertyListSerialization propertyListWithData:data
                                                   options:0
                                                    format:nil
                                                     error:nil];
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static NSURL *aerial_remote_video_url(NSDictionary *choice,
                                      NSScreen *screen,
                                      NSURL **posterURL,
                                      NSURL **localVideoURL) {
    NSDictionary *configuration =
        decode_wallpaper_configuration(choice[@"Configuration"]);
    NSString *selectedID = configuration[@"assetID"];
    if (![selectedID isKindOfClass:[NSString class]]) {
        return nil;
    }

    NSString *modernAerialsRoot =
        [NSHomeDirectory()
            stringByAppendingPathComponent:
                @"Library/Application Support/com.apple.wallpaper/aerials"];
    NSString *legacyAerialsRoot =
        @"/Library/Application Support/com.apple.idleassetsd";
    NSArray<NSString *> *manifestPaths = @[
      [modernAerialsRoot stringByAppendingPathComponent:
                             @"manifest/entries.json"],
      [legacyAerialsRoot stringByAppendingPathComponent:
                             @"Customer/entries.json"],
      @"/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex/Contents/Resources/entries.json",
    ];
    NSData *manifestData = nil;
    for (NSString *manifestPath in manifestPaths) {
        manifestData = [NSData dataWithContentsOfFile:manifestPath];
        if (manifestData != nil) {
            break;
        }
    }
    NSDictionary *manifest =
        manifestData == nil
            ? nil
            : [NSJSONSerialization JSONObjectWithData:manifestData
                                              options:0
                                                error:nil];
    NSArray<NSDictionary *> *assets = manifest[@"assets"];
    if (![assets isKindOfClass:[NSArray class]]) {
        return nil;
    }

    NSString *appearance =
        [[NSApp effectiveAppearance]
            bestMatchFromAppearancesWithNames:
                @[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    NSString *wantedAppearance =
        [appearance isEqualToString:NSAppearanceNameDarkAqua]
            ? @"dark"
            : @"light";
    NSString *wantedOrientation =
        NSHeight(screen.frame) > NSWidth(screen.frame)
            ? @"portrait"
            : @"landscape";

    NSDictionary *selectedAsset = nil;
    for (NSDictionary *asset in assets) {
        if ([asset[@"id"] isEqualToString:selectedID]) {
            selectedAsset = asset;
            break;
        }
    }
    if (selectedAsset == nil) {
        for (NSDictionary *asset in assets) {
            NSArray *subcategories = asset[@"subcategories"];
            NSDictionary *variant = asset[@"variant"];
            if ([subcategories containsObject:selectedID] &&
                [variant[@"appearance"] isEqualToString:wantedAppearance] &&
                [variant[@"orientation"] isEqualToString:wantedOrientation]) {
                selectedAsset = asset;
                break;
            }
        }
    }
    if (selectedAsset == nil) {
        NSDictionary *group =
            wallpaper_entry_with_id(manifest[@"categories"], selectedID);
        NSString *representativeID = group[@"representativeAssetID"];
        for (NSDictionary *asset in assets) {
            if ([asset[@"id"] isEqualToString:representativeID]) {
                selectedAsset = asset;
                break;
            }
        }
    }
    NSString *assetID = selectedAsset[@"id"];
    if (![assetID isKindOfClass:[NSString class]]) {
        return nil;
    }

    if (localVideoURL != NULL) {
        NSArray<NSString *> *videoDirectories = @[
          [modernAerialsRoot stringByAppendingPathComponent:@"videos"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/4KSDR240FPS"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/4KSDR"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/2KSDR"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/2KAVC"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/4KHDR"],
          [legacyAerialsRoot stringByAppendingPathComponent:
                                 @"Customer/2KHDR"],
        ];
        NSString *videoName =
            [assetID stringByAppendingPathExtension:@"mov"];
        for (NSString *directory in videoDirectories) {
            NSString *localPath =
                [directory stringByAppendingPathComponent:videoName];
            if ([[NSFileManager defaultManager]
                    isReadableFileAtPath:localPath]) {
                *localVideoURL = [NSURL fileURLWithPath:localPath];
                break;
            }
        }
    }
    if (posterURL != NULL) {
        NSArray<NSString *> *posterPaths = @[
          [[modernAerialsRoot
              stringByAppendingPathComponent:@"thumbnails"]
              stringByAppendingPathComponent:
                  [assetID stringByAppendingPathExtension:@"png"]],
          [[legacyAerialsRoot
              stringByAppendingPathComponent:@"snapshots"]
              stringByAppendingPathComponent:
                  [NSString stringWithFormat:
                                @"asset-preview-%@.jpg", assetID]],
        ];
        for (NSString *posterPath in posterPaths) {
            if ([[NSFileManager defaultManager]
                    isReadableFileAtPath:posterPath]) {
                *posterURL = [NSURL fileURLWithPath:posterPath];
                break;
            }
        }
    }

    NSString *videoString = selectedAsset[@"url-4K-SDR-240FPS"];
    if (![videoString isKindOfClass:[NSString class]]) {
        for (NSString *key in selectedAsset) {
            id value = selectedAsset[key];
            if ([key hasPrefix:@"url-"] &&
                [value isKindOfClass:[NSString class]]) {
                videoString = value;
                break;
            }
        }
    }
    return [videoString isKindOfClass:[NSString class]]
               ? [NSURL URLWithString:videoString]
               : nil;
}

static NSURL *extension_remote_video_url(NSString *provider,
                                         NSScreen *screen,
                                         NSURL **posterURL) {
    NSURL *extension = wallpaper_extension_url(provider);
    NSString *appearance =
        [[NSApp effectiveAppearance]
            bestMatchFromAppearancesWithNames:
                @[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    BOOL dark = [appearance isEqualToString:NSAppearanceNameDarkAqua];
    if (posterURL != NULL) {
        *posterURL =
            wallpaper_extension_preview_url(extension, dark, screen);
    }
    NSURL *manifestURL =
        [extension URLByAppendingPathComponent:
                       @"Contents/Resources/manifest.json"];
    NSData *manifestData =
        manifestURL == nil ? nil : [NSData dataWithContentsOfURL:manifestURL];
    NSDictionary *manifest =
        manifestData == nil
            ? nil
            : [NSJSONSerialization JSONObjectWithData:manifestData
                                              options:0
                                                error:nil];
    if (![manifest isKindOfClass:[NSDictionary class]]) {
        acu_log_warning(
                "acu: dynamic lock background provider %s has no "
                "supported manifest\n",
                provider.UTF8String ?: "(unknown)");
        return nil;
    }

    BOOL portrait = NSHeight(screen.frame) > NSWidth(screen.frame);
    NSString *videoKey =
        dark
            ? (portrait ? @"darkPortraitRemoteURL"
                        : @"darkLandscapeRemoteURL")
            : (portrait ? @"lightPortraitRemoteURL"
                        : @"lightLandscapeRemoteURL");
    NSString *videoString = manifest[videoKey];
    if (![videoString isKindOfClass:[NSString class]]) {
        return nil;
    }

    if (posterURL != NULL) {
        NSString *identifier = manifest[@"identifier"];
        if ([identifier isKindOfClass:[NSString class]]) {
            NSString *posterName =
                [NSString stringWithFormat:@"%@%@.heic",
                                           identifier,
                                           dark ? @"Dark" : @"Light"];
            NSURL *candidate =
                [extension URLByAppendingPathComponent:
                               [@"Contents/Resources"
                                   stringByAppendingPathComponent:posterName]];
            if ([[NSFileManager defaultManager]
                    isReadableFileAtPath:candidate.path]) {
                *posterURL = candidate;
            }
        }
    }
    return [NSURL URLWithString:videoString];
}

static NSURL *selected_desktop_remote_video_url(NSScreen *screen,
                                                NSURL **posterURL,
                                                NSURL **localVideoURL) {
    NSDictionary *choice =
        selected_desktop_wallpaper_choice(screen);
    NSString *provider = choice[@"Provider"];
    NSURL *remoteURL = nil;
    if ([provider isEqualToString:@"com.apple.wallpaper.choice.aerials"]) {
        remoteURL = aerial_remote_video_url(
            choice, screen, posterURL, localVideoURL);
    } else {
        remoteURL =
            extension_remote_video_url(provider, screen, posterURL);
    }

    NSURL *choiceURL = wallpaper_file_url(choice[@"Files"]);
    if (localVideoURL != NULL && *localVideoURL == nil &&
        wallpaper_url_is_video(choiceURL)) {
        *localVideoURL = choiceURL;
    }
    if (posterURL != NULL && *posterURL == nil) {
        if (!wallpaper_url_is_video(choiceURL)) {
            *posterURL =
                wallpaper_displayable_image_url(choiceURL);
        }
        if (*posterURL == nil) {
            NSURL *workspaceURL =
                [[NSWorkspace sharedWorkspace]
                    desktopImageURLForScreen:screen];
            *posterURL =
                wallpaper_displayable_image_url(workspaceURL);
            if (localVideoURL != NULL && *localVideoURL == nil) {
                *localVideoURL =
                    wallpaper_sibling_video_url(*posterURL);
            }
        }
    }
    return remoteURL;
}

static NSURL *lock_screen_video_cache_url(NSURL *remoteURL) {
    NSURL *applicationSupport =
        [[[NSFileManager defaultManager]
            URLsForDirectory:NSApplicationSupportDirectory
                   inDomains:NSUserDomainMask] firstObject];
    if (applicationSupport == nil || remoteURL.lastPathComponent.length == 0) {
        return nil;
    }
    return [[[applicationSupport
                URLByAppendingPathComponent:@"ACU"
                                isDirectory:YES]
                URLByAppendingPathComponent:@"LockScreenBackgrounds"
                                isDirectory:YES]
                URLByAppendingPathComponent:remoteURL.lastPathComponent
                                isDirectory:NO];
}

static NSURL *cached_lock_screen_video_url(NSURL *remoteURL) {
    NSURL *cacheURL = lock_screen_video_cache_url(remoteURL);
    NSDictionary *attributes =
        cacheURL == nil
            ? nil
            : [[NSFileManager defaultManager]
                  attributesOfItemAtPath:cacheURL.path
                                  error:nil];
    if ([attributes[NSFileSize] unsignedLongLongValue] > 0) {
        return cacheURL;
    }
    return nil;
}

@interface ACUShieldBackgroundView : NSView
@property(nonatomic, strong) AVQueuePlayer *player;
@property(nonatomic, strong) AVPlayerLooper *looper;
@property(nonatomic, strong) AVPlayerLayer *playerLayer;
@property(nonatomic, strong) CALayer *dimmingLayer;
@property(nonatomic, strong) NSURL *remoteVideoURL;
- (instancetype)initWithFrame:(NSRect)frame
                     videoURL:(NSURL *)videoURL
                    posterURL:(NSURL *)posterURL
               remoteVideoURL:(NSURL *)remoteVideoURL;
- (void)startVideoAtURL:(NSURL *)videoURL;
- (void)setPlaybackEnabled:(BOOL)enabled;
- (void)stopPlayback;
@end

@implementation ACUShieldBackgroundView
- (instancetype)initWithFrame:(NSRect)frame
                     videoURL:(NSURL *)videoURL
                    posterURL:(NSURL *)posterURL
               remoteVideoURL:(NSURL *)remoteVideoURL {
    self = [super initWithFrame:frame];
    if (self == nil) {
        return nil;
    }
    self.remoteVideoURL = remoteVideoURL;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:0.035 alpha:1.0].CGColor;
    NSImage *poster =
        posterURL == nil ? nil : [[NSImage alloc] initWithContentsOfURL:posterURL];
    if (poster != nil && poster.isValid) {
        self.layer.contents = poster;
        self.layer.contentsGravity = kCAGravityResizeAspectFill;
    }
    self.dimmingLayer = [CALayer layer];
    self.dimmingLayer.backgroundColor =
        [NSColor colorWithWhite:0.0 alpha:0.30].CGColor;
    self.dimmingLayer.frame = self.bounds;
    [self.layer addSublayer:self.dimmingLayer];
    if (videoURL != nil) {
        [self startVideoAtURL:videoURL];
    }
    return self;
}

- (void)startVideoAtURL:(NSURL *)videoURL {
    if (videoURL == nil || self.player != nil) {
        return;
    }
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:videoURL];
    self.player = [AVQueuePlayer queuePlayerWithItems:@[]];
    self.player.muted = YES;
    self.looper =
        [AVPlayerLooper playerLooperWithPlayer:self.player
                                  templateItem:item];
    self.playerLayer =
        [AVPlayerLayer playerLayerWithPlayer:self.player];
    self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    self.playerLayer.frame = self.bounds;
    [self.layer insertSublayer:self.playerLayer below:self.dimmingLayer];
    if (gShieldAnimationEnabled) {
        [self.player play];
    }
}

- (void)layout {
    [super layout];
    self.playerLayer.frame = self.bounds;
    self.dimmingLayer.frame = self.bounds;
}

- (void)setPlaybackEnabled:(BOOL)enabled {
    if (enabled) {
        [self.player play];
    } else {
        [self.player pause];
    }
}

- (void)stopPlayback {
    [self.player pause];
    [self.player removeAllItems];
    self.looper = nil;
    self.player = nil;
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
}
@end

static void apply_downloaded_lock_screen_video(NSURL *remoteURL,
                                               NSURL *localURL) {
    dispatch_async(dispatch_get_main_queue(), ^{
      for (NSPanel *window in gShieldWindows) {
          if (![window.contentView
                  isKindOfClass:[ACUShieldBackgroundView class]]) {
              continue;
          }
          ACUShieldBackgroundView *view =
              (ACUShieldBackgroundView *)window.contentView;
          if ([view.remoteVideoURL isEqual:remoteURL]) {
              [view startVideoAtURL:localURL];
          }
      }
    });
}

static void download_lock_screen_video(NSURL *remoteURL) {
    if (remoteURL == nil ||
        ![remoteURL.scheme.lowercaseString isEqualToString:@"https"] ||
        ![remoteURL.host.lowercaseString hasSuffix:@".apple.com"]) {
        return;
    }
    NSURL *cacheURL = lock_screen_video_cache_url(remoteURL);
    if (cacheURL == nil || cached_lock_screen_video_url(remoteURL) != nil) {
        return;
    }

    @synchronized([ACUShieldBackgroundView class]) {
        if (gShieldVideoDownloads == nil) {
            gShieldVideoDownloads = [NSMutableDictionary new];
        }
        if (gShieldVideoDownloads[remoteURL.absoluteString] != nil) {
            return;
        }

        NSURLSessionDownloadTask *task =
            [[NSURLSession sharedSession]
                downloadTaskWithURL:remoteURL
                  completionHandler:^(NSURL *location,
                                      NSURLResponse *response,
                                      NSError *downloadError) {
          NSError *fileError = downloadError;
          NSHTTPURLResponse *httpResponse =
              [response isKindOfClass:[NSHTTPURLResponse class]]
                  ? (NSHTTPURLResponse *)response
                  : nil;
          if (fileError == nil &&
              (location == nil || httpResponse == nil ||
               httpResponse.statusCode < 200 ||
               httpResponse.statusCode >= 300)) {
              fileError =
                  [NSError errorWithDomain:@"ACUShieldBackground"
                                      code:httpResponse == nil
                                               ? -1
                                               : httpResponse.statusCode
                                  userInfo:@{
                                    NSLocalizedDescriptionKey :
                                        @"invalid video download response",
                                  }];
          }
          if (fileError == nil) {
              NSFileManager *manager = [NSFileManager defaultManager];
              NSURL *directory = [cacheURL URLByDeletingLastPathComponent];
              [manager createDirectoryAtURL:directory
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:&fileError];
              if (fileError == nil &&
                  ![manager isReadableFileAtPath:cacheURL.path]) {
                  [manager moveItemAtURL:location
                                  toURL:cacheURL
                                  error:&fileError];
              }
          }
          if (fileError == nil &&
              [[NSFileManager defaultManager]
                  isReadableFileAtPath:cacheURL.path]) {
              apply_downloaded_lock_screen_video(remoteURL, cacheURL);
          } else {
              const char *message =
                  fileError.localizedDescription.UTF8String;
              acu_log_warning(
                      "acu: download lock screen video failed: %s\n",
                      message != NULL ? message : "unknown error");
          }
          @synchronized([ACUShieldBackgroundView class]) {
              [gShieldVideoDownloads
                  removeObjectForKey:remoteURL.absoluteString];
          }
        }];
        gShieldVideoDownloads[remoteURL.absoluteString] = task;
        [task resume];
    }
}

static void set_shield_background_animation_enabled(BOOL enabled) {
    on_main_sync(^{
      gShieldAnimationEnabled = enabled;
      for (NSPanel *window in gShieldWindows) {
          if ([window.contentView
                  isKindOfClass:[ACUShieldBackgroundView class]]) {
              [(ACUShieldBackgroundView *)window.contentView
                  setPlaybackEnabled:enabled];
          }
      }
    });
}

static void close_shield_window(NSPanel *window) {
    if ([window.contentView
            isKindOfClass:[ACUShieldBackgroundView class]]) {
        [(ACUShieldBackgroundView *)window.contentView stopPlayback];
    }
    [window close];
}

static NSLayoutConstraint *shield_vertical_constraint(NSPanel *panel) {
    for (NSLayoutConstraint *constraint in panel.contentView.constraints) {
        if ([constraint.identifier
                isEqualToString:ACUShieldVerticalConstraintIdentifier]) {
            return constraint;
        }
    }
    return nil;
}

static void move_shield_text(void) {
    gShieldMotionOffset =
        gShieldMotionMovesUp ? ACUShieldMotionDistance
                             : -ACUShieldMotionDistance;
    gShieldMotionMovesUp = !gShieldMotionMovesUp;

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
      context.duration = 0.8;
      context.allowsImplicitAnimation = YES;
      for (NSPanel *window in gShieldWindows) {
          NSLayoutConstraint *constraint =
              shield_vertical_constraint(window);
          if (constraint == nil) {
              continue;
          }
          constraint.constant =
              ACUShieldTitleBaseOffset + gShieldMotionOffset;
          [[window.contentView animator] layoutSubtreeIfNeeded];
      }
    } completionHandler:nil];
}

static void start_shield_motion_timer(void) {
    if (gShieldMotionTimer != nil) {
        return;
    }
    gShieldMotionOffset = 0;
    gShieldMotionMovesUp = YES;
    gShieldMotionTimer =
        [NSTimer timerWithTimeInterval:ACUShieldMotionInterval
                               repeats:YES
                                 block:^(NSTimer *timer) {
                                   (void)timer;
                                   move_shield_text();
                                 }];
    [[NSRunLoop mainRunLoop] addTimer:gShieldMotionTimer
                              forMode:NSRunLoopCommonModes];
}

static void stop_shield_motion_timer(void) {
    [gShieldMotionTimer invalidate];
    gShieldMotionTimer = nil;
    gShieldMotionOffset = 0;
    gShieldMotionMovesUp = YES;
}

static NSPanel *create_shield(NSScreen *screen) {
    NSPanel *panel =
        [[NSPanel alloc] initWithContentRect:NSZeroRect
                                   styleMask:NSWindowStyleMaskBorderless |
                                             NSWindowStyleMaskNonactivatingPanel
                                     backing:NSBackingStoreBuffered
                                       defer:NO
                                      screen:screen];
    [panel setFrame:screen.frame display:NO];
    panel.level = CGWindowLevelForKey(kCGScreenSaverWindowLevelKey);
    panel.opaque = YES;
    panel.backgroundColor = [NSColor colorWithWhite:0.035 alpha:1.0];
    panel.hidesOnDeactivate = NO;
    panel.hasShadow = NO;
    panel.ignoresMouseEvents = YES;
    panel.sharingType = NSWindowSharingNone;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary;

    NSURL *remoteVideoURL = nil;
    NSURL *videoURL = nil;
    NSURL *posterURL = nil;
    NSURL *systemVideoURL = nil;
    if (shield_background_style() ==
        ACUShieldBackgroundSystem) {
        remoteVideoURL =
            selected_desktop_remote_video_url(
                screen, &posterURL, &systemVideoURL);
        videoURL = systemVideoURL != nil
                       ? systemVideoURL
                       : cached_lock_screen_video_url(remoteVideoURL);
        if (videoURL == nil && remoteVideoURL == nil && posterURL == nil) {
            acu_log_warning(
                    "acu: selected system background unavailable; "
                    "using black background\n");
        }
    }
    ACUShieldBackgroundView *content =
        [[ACUShieldBackgroundView alloc]
            initWithFrame:NSMakeRect(0, 0,
                                     NSWidth(screen.frame),
                                     NSHeight(screen.frame))
                 videoURL:videoURL
                posterURL:posterURL
           remoteVideoURL:remoteVideoURL];
    content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    panel.contentView = content;
    if (remoteVideoURL != nil && videoURL == nil) {
        download_lock_screen_video(remoteVideoURL);
    }

    NSTextField *title = [NSTextField labelWithString:@"ACU"];
    title.textColor = [NSColor whiteColor];
    title.font = [NSFont systemFontOfSize:32 weight:NSFontWeightSemibold];
    title.alignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;

    NSString *statusText =
        gShieldCountdown >= 0
            ? [NSString stringWithFormat:
                  localized(@"shield.countdown"),
                  gShieldCountdown]
            : localized(@"shield.active");
    NSTextField *status = [NSTextField labelWithString:statusText];
    status.tag = ACUShieldStatusTag;
    status.textColor = [NSColor colorWithWhite:0.75 alpha:1.0];
    status.font = [NSFont systemFontOfSize:16];
    status.alignment = NSTextAlignmentCenter;
    status.maximumNumberOfLines = 2;
    status.translatesAutoresizingMaskIntoConstraints = NO;

    [content addSubview:title];
    [content addSubview:status];
    NSLayoutConstraint *verticalConstraint =
        [title.centerYAnchor
            constraintEqualToAnchor:content.centerYAnchor
                           constant:ACUShieldTitleBaseOffset +
                                    gShieldMotionOffset];
    verticalConstraint.identifier =
        ACUShieldVerticalConstraintIdentifier;
    [NSLayoutConstraint activateConstraints:@[
      [title.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
      verticalConstraint,
      [status.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
      [status.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:18]
    ]];
    return panel;
}

static int rebuild_shields(void) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) {
        return 0;
    }
    NSMutableArray<NSPanel *> *newWindows = [NSMutableArray new];
    for (NSScreen *screen in screens) {
        NSPanel *panel = create_shield(screen);
        if (panel == nil) {
            for (NSPanel *window in newWindows) {
                close_shield_window(window);
            }
            return 0;
        }
        [panel setFrame:screen.frame display:YES];
        [newWindows addObject:panel];
    }
    for (NSPanel *window in newWindows) {
        [window orderFrontRegardless];
    }
    for (NSPanel *window in gShieldWindows) {
        close_shield_window(window);
    }
    gShieldWindows = newWindows;
    return 1;
}

int acu_show_shields(void) {
    __block int result = 0;
    on_main_sync(^{
      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
      result = rebuild_shields();
      if (result) {
          start_shield_motion_timer();
          start_session_lock_observer();
      }
      if (result && gScreenObserver == nil) {
          gScreenObserver = [[NSNotificationCenter defaultCenter]
              addObserverForName:NSApplicationDidChangeScreenParametersNotification
                          object:nil
                           queue:[NSOperationQueue mainQueue]
                      usingBlock:^(NSNotification *note) {
                        (void)note;
                        rebuild_shields();
                      }];
      }
    });
    return result;
}

void acu_hide_shields(void) {
    on_main_sync(^{
      stop_shield_motion_timer();
      stop_session_lock_observer();
      if (gScreenObserver != nil) {
          [[NSNotificationCenter defaultCenter] removeObserver:gScreenObserver];
          gScreenObserver = nil;
      }
      for (NSPanel *window in gShieldWindows) {
          close_shield_window(window);
      }
      gShieldWindows = nil;
    });
}

void acu_set_shield_authentication_mode(int enabled) {
    on_main_sync(^{
      for (NSPanel *window in gShieldWindows) {
          window.ignoresMouseEvents = enabled ? NO : YES;
          window.level = enabled
                             ? NSStatusWindowLevel
                             : CGWindowLevelForKey(kCGScreenSaverWindowLevelKey);
      }
    });
}

void acu_set_shield_countdown(int seconds) {
    on_main_sync(^{
      gShieldCountdown = seconds;
      for (NSPanel *window in gShieldWindows) {
          NSTextField *status =
              [window.contentView viewWithTag:ACUShieldStatusTag];
          if (status != nil) {
              status.stringValue =
                  [NSString stringWithFormat:
                      localized(@"shield.countdown"),
                      seconds];
          }
      }
    });
}

void acu_show_input_guard_failure(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (gInputGuardFailureVisible) {
          return;
      }
      gInputGuardFailureVisible = YES;
      [NSApp activateIgnoringOtherApps:YES];

      NSAlert *alert = [NSAlert new];
      alert.messageText = localized(@"alert.input_guard.title");
      alert.informativeText = localized(@"alert.input_guard.message");
      [alert addButtonWithTitle:localized(@"button.authenticate")];
      [alert addButtonWithTitle:localized(@"button.keep_shield")];
      alert.window.level =
          CGWindowLevelForKey(kCGScreenSaverWindowLevelKey) + 1;
      alert.window.collectionBehavior =
          NSWindowCollectionBehaviorCanJoinAllSpaces |
          NSWindowCollectionBehaviorFullScreenAuxiliary |
          NSWindowCollectionBehaviorStationary;
      NSInteger response = [alert runModal];
      gInputGuardFailureVisible = NO;
      if (response == NSAlertFirstButtonReturn) {
          acuGuardianEnter();
      }
    });
}

double acu_idle_seconds(void) {
    return CGEventSourceSecondsSinceLastEventType(
        kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
}

int acu_nudge_cursor(double distance, int restore_delay_ms, uint64_t marker) {
    CGEventRef current = CGEventCreate(NULL);
    if (current == NULL) {
        return 0;
    }
    CGPoint original = CGEventGetLocation(current);
    CFRelease(current);

    CGPoint moved = CGPointMake(original.x + distance, original.y);
    CGDirectDisplayID display;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(moved, 1, &display, &count) != kCGErrorSuccess ||
        count == 0) {
        moved.x = original.x - distance;
    }

    CGEventRef out =
        CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, moved, kCGMouseButtonLeft);
    CGEventRef back =
        CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, original, kCGMouseButtonLeft);
    if (out == NULL || back == NULL) {
        if (out != NULL) {
            CFRelease(out);
        }
        if (back != NULL) {
            CFRelease(back);
        }
        return 0;
    }
    CGEventSetIntegerValueField(out, kCGEventSourceUserData, (int64_t)marker);
    CGEventSetIntegerValueField(back, kCGEventSourceUserData, (int64_t)marker);
    CGEventPost(kCGHIDEventTap, out);
    usleep((useconds_t)(restore_delay_ms * 1000));
    CGEventPost(kCGHIDEventTap, back);
    CFRelease(out);
    CFRelease(back);
    return 1;
}

int acu_authenticate(void) {
    @autoreleasepool {
        on_main_sync(^{
          [NSApp activateIgnoringOtherApps:YES];
        });

        LAContext *context = [LAContext new];
        context.localizedCancelTitle = localized(@"auth.cancel");
        NSError *error = nil;
        if (![context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication
                                  error:&error]) {
            return -1;
        }

        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block BOOL success = NO;
        [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
                localizedReason:localized(@"auth.reason")
                          reply:^(BOOL authenticated, NSError *replyError) {
                            if (replyError != nil) {
                                acuLog(4, (char *)[NSString stringWithFormat:@"authentication unsuccessful: %@", replyError].UTF8String);
                            }
                            success = authenticated;
                            dispatch_semaphore_signal(done);
                          }];
        for (int attempt = 0; attempt < 20; attempt++) {
            if (refresh_authentication_pid()) {
                break;
            }
            usleep(50000);
        }
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        return success ? 1 : 0;
    }
}

#define ACU_MAX_DISPLAYS 16

// VESA MCCS VCP feature code for brightness.
#define ACU_VCP_BRIGHTNESS 0x83
#define ACU_VCP_LUMINANCE 0x10
// DDC/CI I2C addresses (8-bit write / 8-bit read).
#define ACU_DDC_WRITE_ADDRESS 0x6E
#define ACU_DDC_READ_ADDRESS 0x6F
// Apple Silicon DDC path: 7-bit address of the display, data address.
#define ACU_ARM64_DDC_7BIT_ADDRESS 0x37
#define ACU_ARM64_DDC_DATA_ADDRESS 0x51

typedef bool (*ACUDisplayServicesCanChangeBrightness)(
    CGDirectDisplayID display);
typedef int (*ACUDisplayServicesGetLinearBrightness)(
    CGDirectDisplayID display,
    float *brightness);
typedef int (*ACUDisplayServicesSetLinearBrightness)(
    CGDirectDisplayID display,
    float brightness);

typedef CFTypeRef (*ACUAVServiceCreateWithService)(
    CFAllocatorRef allocator,
    io_service_t service);
typedef int32_t (*ACUAVServiceWriteI2C)(
    CFTypeRef service,
    uint32_t packetAddress,
    uint32_t dataAddress,
    uint8_t const dataPacket[],
    uint32_t packetLength);
typedef int32_t (*ACUAVServiceReadI2C)(
    CFTypeRef service,
    uint32_t packetAddress,
    uint32_t offset,
    uint8_t dataPacket[],
    uint32_t packetLength);
typedef CFDictionaryRef (*ACUDisplayCreateInfoDictionary)(
    CGDirectDisplayID display);
typedef void (*ACUSServiceForDisplayNumber)(
    uint32_t displayNumber,
    io_service_t *service);

typedef enum {
    ACUBrightnessBackendNone,
    ACUBrightnessBackendDisplayServicesLinear,
    ACUBrightnessBackendIODisplay,
    ACUBrightnessBackendDDC,
    ACUBrightnessBackendGamma,
} ACUBrightnessBackend;

typedef struct {
    CGDirectDisplayID display;
    uint32_t vendor;
    uint32_t product;
    uint32_t serial;
    float brightness;
    uint16_t ddc_current;
    uint16_t ddc_max;
    int ddc_arm64;
    uint8_t ddc_vcp;
    ACUBrightnessBackend backend;
    int valid;
    uint32_t gamma_samples;
    CGGammaValue *gamma_red;
    CGGammaValue *gamma_green;
    CGGammaValue *gamma_blue;
} ACUDisplayEntry;

static ACUDisplayEntry gDisplayBrightness[ACU_MAX_DISPLAYS];
static BOOL gCurrentDisplaysDimmed;
static pthread_mutex_t gBrightnessMutex = PTHREAD_MUTEX_INITIALIZER;
static NSString *const ACUDimmedDisplaysKey = @"ACUDimmedDisplays";
static ACUDisplayServicesCanChangeBrightness gCanChangeBrightness;
static ACUDisplayServicesGetLinearBrightness gGetLinearBrightness;
static ACUDisplayServicesSetLinearBrightness gSetLinearBrightness;
static ACUAVServiceCreateWithService gAVServiceCreate;
static ACUAVServiceWriteI2C gAVServiceWrite;
static ACUAVServiceReadI2C gAVServiceRead;
static ACUDisplayCreateInfoDictionary gDisplayCreateInfoDictionary;
static ACUSServiceForDisplayNumber gSServiceForDisplayNumber;

static void initialize_display_services(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      void *framework = dlopen(
          "/System/Library/PrivateFrameworks/DisplayServices.framework/"
          "DisplayServices",
          RTLD_LAZY | RTLD_LOCAL);
      if (framework == NULL) {
          return;
      }
      gCanChangeBrightness =
          (ACUDisplayServicesCanChangeBrightness)dlsym(
              framework, "DisplayServicesCanChangeBrightness");
      gGetLinearBrightness =
          (ACUDisplayServicesGetLinearBrightness)dlsym(
              framework, "DisplayServicesGetLinearBrightness");
      gSetLinearBrightness =
          (ACUDisplayServicesSetLinearBrightness)dlsym(
              framework, "DisplayServicesSetLinearBrightness");
      if (gCanChangeBrightness == NULL || gGetLinearBrightness == NULL ||
          gSetLinearBrightness == NULL) {
          gCanChangeBrightness = NULL;
          gGetLinearBrightness = NULL;
          gSetLinearBrightness = NULL;
      }

      void *iokit = dlopen(
          "/System/Library/Frameworks/IOKit.framework/IOKit",
          RTLD_LAZY | RTLD_LOCAL);
      if (iokit != NULL) {
          gAVServiceCreate =
              (ACUAVServiceCreateWithService)dlsym(
                  iokit, "IOAVServiceCreateWithService");
          gAVServiceWrite =
              (ACUAVServiceWriteI2C)dlsym(iokit, "IOAVServiceWriteI2C");
          gAVServiceRead =
              (ACUAVServiceReadI2C)dlsym(iokit, "IOAVServiceReadI2C");
          if (gAVServiceCreate == NULL || gAVServiceWrite == NULL ||
              gAVServiceRead == NULL) {
              gAVServiceCreate = NULL;
              gAVServiceWrite = NULL;
              gAVServiceRead = NULL;
          }
      }

      void *coredisplay = dlopen(
          "/System/Library/PrivateFrameworks/CoreDisplay.framework/"
          "CoreDisplay",
          RTLD_LAZY | RTLD_LOCAL);
      gDisplayCreateInfoDictionary =
          (ACUDisplayCreateInfoDictionary)dlsym(
              coredisplay, "CoreDisplay_DisplayCreateInfoDictionary");
      if (gDisplayCreateInfoDictionary == NULL) {
          // The framework is part of the dyld shared cache and may have no
          // on-disk path; search all loaded images as a fallback.
          gDisplayCreateInfoDictionary =
              (ACUDisplayCreateInfoDictionary)dlsym(
                  RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
      }

      void *skylight = dlopen(
          "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
          RTLD_LAZY | RTLD_LOCAL);
      if (skylight != NULL) {
          gSServiceForDisplayNumber =
              (ACUSServiceForDisplayNumber)dlsym(
                  skylight, "CGSServiceForDisplayNumber");
      }
    });
}

static uint8_t ddc_checksum(uint8_t base, const uint8_t *data, size_t count) {
    uint8_t result = base;
    for (size_t i = 0; i < count; i++) {
        result ^= data[i];
    }
    return result;
}

// Score how well an IORegistry display node (EDID UUID + registry path)
// matches a CGDirectDisplayID. Mirrors the matching used by open-source
// DDC tools: exact display-location match dominates, EDID UUID byte fields
// (vendor, product, manufacture date, image size) add one point each.
static int arm64_service_match_score(
    CFDictionaryRef info,
    NSString *edidUUID,
    NSString *registryPath) {
    int score = 0;
    if (info == NULL) {
        return 0;
    }
    if (registryPath.length > 0) {
        CFTypeRef location = CFDictionaryGetValue(
            info, CFSTR("IODisplayLocation"));
        if (location != NULL &&
            CFGetTypeID(location) == CFStringGetTypeID() &&
            [(__bridge NSString *)location isEqualToString:registryPath]) {
            score += 10;
        }
    }
    if (edidUUID.length >= 16) {
        CFTypeRef value = CFDictionaryGetValue(info, CFSTR("DisplayVendorID"));
        if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
            int64_t vendor = 0;
            CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &vendor);
            NSString *key = [NSString stringWithFormat:@"%04X",
                (uint16_t)(vendor & 0xFFFF)];
            if ([key isEqualToString:
                    [edidUUID substringWithRange:NSRangeFromString(
                        @"0:4")]]) {
                score += 1;
            }
        }
        value = CFDictionaryGetValue(info, CFSTR("DisplayProductID"));
        if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
            int64_t product = 0;
            CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &product);
            NSString *key = [NSString stringWithFormat:@"%02X%02X",
                (uint8_t)(product & 0xFF),
                (uint8_t)((product >> 8) & 0xFF)];
            if ([key isEqualToString:
                    [edidUUID substringWithRange:NSRangeFromString(@"4:4")]]) {
                score += 1;
            }
        }
        CFTypeRef week = CFDictionaryGetValue(
            info, CFSTR("DisplayWeekOfManufacture"));
        CFTypeRef year = CFDictionaryGetValue(
            info, CFSTR("DisplayYearOfManufacture"));
        if (week != NULL && year != NULL &&
            CFGetTypeID(week) == CFNumberGetTypeID() &&
            CFGetTypeID(year) == CFNumberGetTypeID()) {
            int64_t weekValue = 0;
            int64_t yearValue = 0;
            CFNumberGetValue((CFNumberRef)week, kCFNumberSInt64Type, &weekValue);
            CFNumberGetValue((CFNumberRef)year, kCFNumberSInt64Type, &yearValue);
            NSString *key = [NSString stringWithFormat:@"%02X%02X",
                (uint8_t)(weekValue & 0xFF),
                (uint8_t)((yearValue - 1990) & 0xFF)];
            if ([key isEqualToString:
                    [edidUUID substringWithRange:NSRangeFromString(@"19:4")]]) {
                score += 1;
            }
        }
        CFTypeRef width = CFDictionaryGetValue(
            info, CFSTR("DisplayHorizontalImageSize"));
        CFTypeRef height = CFDictionaryGetValue(
            info, CFSTR("DisplayVerticalImageSize"));
        if (width != NULL && height != NULL &&
            CFGetTypeID(width) == CFNumberGetTypeID() &&
            CFGetTypeID(height) == CFNumberGetTypeID()) {
            int64_t widthValue = 0;
            int64_t heightValue = 0;
            CFNumberGetValue(
                (CFNumberRef)width, kCFNumberSInt64Type, &widthValue);
            CFNumberGetValue(
                (CFNumberRef)height, kCFNumberSInt64Type, &heightValue);
            NSString *key = [NSString stringWithFormat:@"%02X%02X",
                (uint8_t)((widthValue / 10) & 0xFF),
                (uint8_t)((heightValue / 10) & 0xFF)];
            if ([key isEqualToString:
                    [edidUUID substringWithRange:NSRangeFromString(@"30:4")]]) {
                score += 1;
            }
        }
    }
    return score;
}

// Apple Silicon exposes external display DDC through DCPAVServiceProxy
// services in the IORegistry; pair each external proxy with the EDID node
// that precedes it in the registry tree.
static CFTypeRef arm64_av_service_for_display(CGDirectDisplayID display) {
    if (gAVServiceCreate == NULL || gDisplayCreateInfoDictionary == NULL) {
        return NULL;
    }
    CFDictionaryRef info = gDisplayCreateInfoDictionary(display);
    if (info == NULL) {
        return NULL;
    }
    CFTypeRef best = NULL;
    int bestScore = -1;
    BOOL ambiguous = NO;
    uint32_t proxyCount = 0;
    uint32_t externalCount = 0, onlineCount = 0;
    CGDirectDisplayID online[ACU_MAX_DISPLAYS];
    if (CGGetOnlineDisplayList(ACU_MAX_DISPLAYS, online, &onlineCount) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < onlineCount; i++)
            if (!CGDisplayIsBuiltin(online[i])) externalCount++;
    }
    NSString *currentEDID = nil;
    NSString *currentPath = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // kIOMasterPortDefault remains the compatible default for deployment
    // targets below macOS 12.
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMasterPortDefault);
#pragma clang diagnostic pop
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IORegistryEntryCreateIterator(
            root, "IOService", kIORegistryIterateRecursively,
            &iterator) == KERN_SUCCESS) {
        io_object_t entry;
        char name[128];
        char path[512];
        while ((entry = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
            if (IORegistryEntryGetName(entry, name) == KERN_SUCCESS) {
                NSString *nameString = [NSString stringWithUTF8String:name];
                if ([nameString containsString:@"AppleCLCD2"]) {
                    CFTypeRef edid = IORegistryEntryCreateCFProperty(
                        entry, CFSTR("EDID UUID"),
                        kCFAllocatorDefault, kIORegistryIterateRecursively);
                    if (edid != NULL &&
                        CFGetTypeID(edid) == CFStringGetTypeID()) {
                        currentEDID = [(__bridge NSString *)edid copy];
                    } else {
                        currentEDID = nil;
                    }
                    if (edid != NULL) {
                        CFRelease(edid);
                    }
                    if (IORegistryEntryGetPath(
                            entry, kIOServicePlane, path) == KERN_SUCCESS) {
                        currentPath = [NSString stringWithUTF8String:path];
                    } else {
                        currentPath = nil;
                    }
                } else if ([nameString containsString:@"DCPAVServiceProxy"]) {
                    CFTypeRef location = IORegistryEntryCreateCFProperty(
                        entry, CFSTR("Location"),
                        kCFAllocatorDefault, kIORegistryIterateRecursively);
                    if (location != NULL &&
                        CFGetTypeID(location) == CFStringGetTypeID() &&
                        [(__bridge NSString *)location
                            isEqualToString:@"External"]) {
                        CFTypeRef service = gAVServiceCreate(
                            kCFAllocatorDefault, entry);
                        int score = arm64_service_match_score(
                            info, currentEDID, currentPath);
                        if (service != NULL) proxyCount++;
                        // Prefer identity matches; zero-score fallback is safe only
                        // with exactly one external display and one service.
                        if (service != NULL && score > bestScore) {
                            if (best != NULL) CFRelease(best);
                            best = service;
                            bestScore = score;
                            ambiguous = NO;
                        } else {
                            if (service != NULL && score > 0 && score == bestScore)
                                ambiguous = YES;
                            if (service != NULL) CFRelease(service);
                        }
                    }
                    if (location != NULL) {
                        CFRelease(location);
                    }
                }
            }
            IOObjectRelease(entry);
        }
        IOObjectRelease(iterator);
    }
    IOObjectRelease(root);
    if (info != NULL) {
        CFRelease(info);
    }
    if ((ambiguous || (bestScore == 0 &&
            (externalCount != 1 || proxyCount != 1))) && best != NULL) {
        CFRelease(best);
        best = NULL;
    }
    return best;
}

// Intel path: map a display to its IOFramebuffer service, preferring the
// SkyLight display service, falling back to vendor/product/serial/unit
// matching over IOFramebuffer registry entries.
static io_service_t intel_framebuffer_for_display(CGDirectDisplayID display) {
    if (CGDisplayIsBuiltin(display)) {
        return MACH_PORT_NULL;
    }
    if (gSServiceForDisplayNumber != NULL) {
        io_service_t service = MACH_PORT_NULL;
        gSServiceForDisplayNumber(display, &service);
        if (service != MACH_PORT_NULL) {
            IOItemCount count = 0;
            if (IOFBGetI2CInterfaceCount(service, &count) == kIOReturnSuccess &&
                count >= 1) {
                return service;
            }
            IOObjectRelease(service);
        }
    }
    io_iterator_t iterator = IO_OBJECT_NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    int status = IOServiceGetMatchingServices(
        kIOMasterPortDefault,
        IOServiceMatching("IOFramebuffer"),
        &iterator);
#pragma clang diagnostic pop
    if (status != KERN_SUCCESS) {
        return MACH_PORT_NULL;
    }
    io_service_t result = MACH_PORT_NULL;
    io_service_t port;
    while ((port = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        CFDictionaryRef dict = IODisplayCreateInfoDictionary(
            port, kIODisplayOnlyPreferredName);
        if (dict != NULL) {
            uint32_t vendor = 0;
            uint32_t product = 0;
            uint32_t serial = 0;
            CFTypeRef value = CFDictionaryGetValue(
                dict, CFSTR("DisplayVendorID"));
            if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t number = 0;
                CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &number);
                vendor = (uint32_t)number;
            }
            value = CFDictionaryGetValue(dict, CFSTR("DisplayProductID"));
            if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t number = 0;
                CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &number);
                product = (uint32_t)number;
            }
            value = CFDictionaryGetValue(dict, CFSTR("DisplaySerialNumber"));
            if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t number = 0;
                CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &number);
                serial = (uint32_t)number;
            }
            BOOL match = vendor == CGDisplayVendorNumber(display) &&
                product == CGDisplayModelNumber(display) &&
                serial == CGDisplaySerialNumber(display);
            if (match) {
                CFTypeRef location = CFDictionaryGetValue(
                    dict, CFSTR("IODisplayLocation"));
                if (location != NULL &&
                    CFGetTypeID(location) == CFStringGetTypeID()) {
                    NSString *text = (__bridge NSString *)location;
                    NSRange at = [text rangeOfString:@"@"];
                    NSString *unitText = nil;
                    if (at.location != NSNotFound) {
                        NSString *tail = [text substringFromIndex:
                            at.location + 1];
                        NSString *head = tail;
                        NSRange next = [head rangeOfString:@"@"];
                        if (next.location != NSNotFound) {
                            head = [head substringToIndex:next.location];
                        }
                        unitText = head;
                    }
                    if (unitText != nil &&
                        (uint32_t)[unitText integerValue] !=
                            CGDisplayUnitNumber(display)) {
                        match = NO;
                    }
                }
            }
            CFRelease(dict);
            if (match) {
                IOItemCount count = 0;
                if (IOFBGetI2CInterfaceCount(port, &count) == kIOReturnSuccess &&
                    count >= 1) {
                    result = port;
                    break;
                }
            }
        }
        IOObjectRelease(port);
    }
    IOObjectRelease(iterator);
    return result;
}

static BOOL intel_ddc_write(io_service_t framebuffer, uint8_t command, uint16_t value) {
    uint8_t data[7] = {
        0x51, 0x84, 0x03, command,
        (uint8_t)(value >> 8),
        (uint8_t)(value & 0xFF),
    };
    data[6] = ddc_checksum(ACU_DDC_WRITE_ADDRESS, data, 6);
    BOOL success = NO;
    IOItemCount count = 0;
    if (IOFBGetI2CInterfaceCount(framebuffer, &count) != kIOReturnSuccess) {
        return NO;
    }
    for (IOOptionBits bus = 0; bus < count; bus++) {
        io_service_t interface = MACH_PORT_NULL;
        if (IOFBCopyI2CInterfaceForBus(framebuffer, bus, &interface) !=
            kIOReturnSuccess) {
            continue;
        }
        IOI2CConnectRef connect = NULL;
        if (IOI2CInterfaceOpen(interface, kNilOptions, &connect) !=
            kIOReturnSuccess) {
            IOObjectRelease(interface);
            continue;
        }
        IOObjectRelease(interface);
        for (int cycle = 0; cycle < 2; cycle++) {
            usleep(10000);
            IOI2CRequest request;
            memset(&request, 0, sizeof(request));
            request.sendTransactionType = kIOI2CSimpleTransactionType;
            request.sendAddress = ACU_DDC_WRITE_ADDRESS;
            request.sendBuffer = (vm_address_t)&data[0];
            request.sendBytes = 7;
            request.replyTransactionType = kIOI2CNoTransactionType;
            request.replyBytes = 0;
            if (IOI2CSendRequest(connect, kNilOptions, &request) ==
                    kIOReturnSuccess &&
                request.result == kIOReturnSuccess) {
                success = YES;
                break;
            }
        }
        IOI2CInterfaceClose(connect, kNilOptions);
        if (success) {
            break;
        }
    }
    return success;
}

static BOOL intel_ddc_read(io_service_t framebuffer, uint8_t command, uint16_t *current, uint16_t *maximum) {
    uint8_t data[5] = {0x51, 0x82, 0x01, command};
    data[4] = ddc_checksum(ACU_DDC_WRITE_ADDRESS, data, 4);
    uint8_t reply[11];
    IOItemCount count = 0;
    if (IOFBGetI2CInterfaceCount(framebuffer, &count) != kIOReturnSuccess) {
        return NO;
    }
    for (IOOptionBits bus = 0; bus < count; bus++) {
        io_service_t interface = MACH_PORT_NULL;
        if (IOFBCopyI2CInterfaceForBus(framebuffer, bus, &interface) !=
            kIOReturnSuccess) {
            continue;
        }
        IOI2CConnectRef connect = NULL;
        if (IOI2CInterfaceOpen(interface, kNilOptions, &connect) !=
            kIOReturnSuccess) {
            IOObjectRelease(interface);
            continue;
        }
        IOObjectRelease(interface);
        for (int attempt = 0; attempt < 3; attempt++) {
            usleep(10000);
            memset(reply, 0, sizeof(reply));
            IOI2CRequest request;
            memset(&request, 0, sizeof(request));
            request.sendTransactionType = kIOI2CSimpleTransactionType;
            request.sendAddress = ACU_DDC_WRITE_ADDRESS;
            request.sendBuffer = (vm_address_t)&data[0];
            request.sendBytes = 5;
            request.minReplyDelay = 10;
            request.replyAddress = ACU_DDC_READ_ADDRESS;
            request.replySubAddress = 0x51;
            request.replyTransactionType = kIOI2CDDCciReplyTransactionType;
            request.replyBytes = sizeof(reply);
            request.replyBuffer = (vm_address_t)&reply[0];
            if (IOI2CSendRequest(connect, kNilOptions, &request) !=
                    kIOReturnSuccess ||
                request.result != kIOReturnSuccess) {
                continue;
            }
            if (reply[10] != ddc_checksum(0x50, reply, 10)) {
                continue;
            }
            if (reply[2] != 0x02) {
                continue;
            }
            if (reply[3] != 0x00) {
                // Feature not readable on this display.
                IOI2CInterfaceClose(connect, kNilOptions);
                return NO;
            }
            *maximum = (uint16_t)(reply[6] << 8) + reply[7];
            *current = (uint16_t)(reply[8] << 8) + reply[9];
            IOI2CInterfaceClose(connect, kNilOptions);
            return YES;
        }
        IOI2CInterfaceClose(connect, kNilOptions);
    }
    return NO;
}

static BOOL arm64_ddc_write(CFTypeRef service, uint8_t command, uint16_t value) {
    if (gAVServiceWrite == NULL) {
        return NO;
    }
    uint8_t send[3] = {command, (uint8_t)(value >> 8), (uint8_t)(value & 0xFF)};
    uint8_t packet[6];
    packet[0] = (uint8_t)(0x80 | (3 + 1));
    packet[1] = 3;
    packet[2] = send[0];
    packet[3] = send[1];
    packet[4] = send[2];
    packet[5] = ddc_checksum(
        (ACU_ARM64_DDC_7BIT_ADDRESS << 1) ^ ACU_ARM64_DDC_DATA_ADDRESS,
        packet, 5);
    // IOAVService supplies the source address (0x51); send the complete
    // length, Set VCP opcode, feature, value and checksum payload.
    BOOL ok = NO;
    for (int cycle = 0; cycle < 2; cycle++) {
        usleep(10000);
        if (gAVServiceWrite(
                service, ACU_ARM64_DDC_7BIT_ADDRESS, ACU_ARM64_DDC_DATA_ADDRESS,
                packet, sizeof(packet)) == 0) {
            ok = YES;
        }
        usleep(20000);
    }
    return ok;
}

static BOOL arm64_ddc_read(CFTypeRef service, uint8_t command, uint16_t *current, uint16_t *maximum) {
    if (gAVServiceWrite == NULL || gAVServiceRead == NULL) {
        return NO;
    }
    uint8_t send[1] = {command};
    uint8_t packet[4];
    packet[0] = (uint8_t)(0x80 | (1 + 1));
    packet[1] = 1;
    packet[2] = send[0];
    packet[3] = ddc_checksum(ACU_ARM64_DDC_7BIT_ADDRESS << 1, packet, 3);
    // Re-send the read command before every read: a single write followed by
    // repeated reads returns stale bus residue after the first reply.
    for (int attempt = 0; attempt < 5; attempt++) {
        for (int cycle = 0; cycle < 2; cycle++) {
            usleep(10000);
            gAVServiceWrite(
                service, ACU_ARM64_DDC_7BIT_ADDRESS, ACU_ARM64_DDC_DATA_ADDRESS,
                packet, 4);
        }
        usleep(50000);
        uint8_t reply[12];
        memset(reply, 0, sizeof(reply));
        // The offset is echoed back as the reply length byte; m1ddc and
        // BetterDisplay read with offset = input address (0x51). Using 0
        // shifts the reply and corrupts the parsed max/current values.
        if (gAVServiceRead(
                service, ACU_ARM64_DDC_7BIT_ADDRESS,
                ACU_ARM64_DDC_DATA_ADDRESS, reply,
                sizeof(reply)) != 0) {
            continue;
        }
        if (reply[0] != ACU_DDC_WRITE_ADDRESS || reply[2] != 0x02 ||
            reply[3] != 0 || reply[4] != command ||
            reply[10] != ddc_checksum(0x50, reply, 10)) {
            continue;
        }
        *maximum = (uint16_t)(reply[6] << 8) + reply[7];
        *current = (uint16_t)(reply[8] << 8) + reply[9];
        return YES;
    }
    return NO;
}

static io_service_t io_display_service(CGDirectDisplayID display) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // Apple provides no replacement for mapping a display ID to its IOKit
    // service. Keep this as a best-effort fallback for legacy display drivers.
    io_service_t framebuffer = CGDisplayIOServicePort(display);
#pragma clang diagnostic pop
    if (framebuffer != MACH_PORT_NULL) {
        return IODisplayForFramebuffer(framebuffer, 0);
    }
    return MACH_PORT_NULL;
}

static BOOL valid_brightness(float brightness) {
    return isfinite(brightness) && brightness >= 0.0f && brightness <= 1.0f;
}

static void release_display_entry(ACUDisplayEntry *entry) {
    free(entry->gamma_red);
    free(entry->gamma_green);
    free(entry->gamma_blue);
    entry->gamma_red = NULL;
    entry->gamma_green = NULL;
    entry->gamma_blue = NULL;
    entry->gamma_samples = 0;
    entry->valid = 0;
    entry->display = 0;
    entry->vendor = 0;
    entry->product = 0;
    entry->serial = 0;
    entry->brightness = 0;
    entry->ddc_current = 0;
    entry->ddc_max = 0;
    entry->ddc_arm64 = 0;
    entry->backend = ACUBrightnessBackendNone;
}

static void clear_display_brightness(void) {
    gCurrentDisplaysDimmed = NO;
    for (uint32_t i = 0; i < ACU_MAX_DISPLAYS; i++) {
        release_display_entry(&gDisplayBrightness[i]);
    }
}

static void persist_dimmed_displays(void) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (uint32_t i = 0; i < ACU_MAX_DISPLAYS; i++) {
        ACUDisplayEntry *entry = &gDisplayBrightness[i];
        if (!entry->valid) {
            continue;
        }
        NSMutableDictionary *item = [@{
            @"v": @(entry->vendor),
            @"p": @(entry->product),
            @"s": @(entry->serial),
            @"b": @(entry->backend),
            @"br": @(entry->brightness),
            @"dc": @(entry->ddc_current),
            @"dm": @(entry->ddc_max),
            @"a": @(entry->ddc_arm64),
            @"vc": @(entry->ddc_vcp),
        } mutableCopy];
        if (entry->gamma_samples > 0) {
            NSUInteger bytes = entry->gamma_samples * sizeof(CGGammaValue);
            item[@"gr"] = [NSData dataWithBytes:entry->gamma_red length:bytes];
            item[@"gg"] = [NSData dataWithBytes:entry->gamma_green length:bytes];
            item[@"gb"] = [NSData dataWithBytes:entry->gamma_blue length:bytes];
        }
        [items addObject:item];
    }
    [[NSUserDefaults standardUserDefaults]
        setObject:items forKey:ACUDimmedDisplaysKey];
    // Checkpoint before touching hardware, including across process death.
    [[NSUserDefaults standardUserDefaults] synchronize];
}

// Display IDs change on reconnection, so saved values are keyed by the
// stable EDID identity (vendor, product, serial) and re-resolved on restore.
static CGDirectDisplayID find_display_by_identity(
    uint32_t vendor,
    uint32_t product,
    uint32_t serial) {
    CGDirectDisplayID displays[ACU_MAX_DISPLAYS];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(
            ACU_MAX_DISPLAYS, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    CGDirectDisplayID match = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayVendorNumber(displays[i]) == vendor &&
            CGDisplayModelNumber(displays[i]) == product &&
            CGDisplaySerialNumber(displays[i]) == serial) {
            if (match != 0) return 0; // Identical EDIDs cannot be resolved safely.
            match = displays[i];
        }
    }
    return match;
}

static BOOL ddc_restore_value(
    int arm64,
    uint8_t vcp,
    CGDirectDisplayID display,
    uint16_t saved,
    uint16_t maximum) {
    uint16_t current = 0;
    uint16_t readMax = 0;
    BOOL ok = NO;
    if (arm64) {
        CFTypeRef service = arm64_av_service_for_display(display);
        if (service == NULL) {
            return NO;
        }
        ok = arm64_ddc_write(service, vcp, saved) &&
            arm64_ddc_read(service, vcp, &current, &readMax);
        if (ok) {
            int32_t delta = (int32_t)current - (int32_t)saved;
            if (delta < 0) {
                delta = -delta;
            }
            int32_t tolerance = maximum / 20;
            if (tolerance < 2) {
                tolerance = 2;
            }
            ok = delta <= tolerance;
        }
        CFRelease(service);
        return ok;
    }
    io_service_t framebuffer = intel_framebuffer_for_display(display);
    if (framebuffer == MACH_PORT_NULL) {
        return NO;
    }
    ok = intel_ddc_write(framebuffer, vcp, saved) &&
        intel_ddc_read(framebuffer, vcp, &current, &readMax);
    if (ok) {
        int32_t delta = (int32_t)current - (int32_t)saved;
        if (delta < 0) {
            delta = -delta;
        }
        int32_t tolerance = maximum / 20;
        if (tolerance < 2) {
            tolerance = 2;
        }
        ok = delta <= tolerance;
    }
    IOObjectRelease(framebuffer);
    return ok;
}

// Restore one saved entry. Returns NO when the display is offline or the
// write fails; the caller keeps the entry so a later reconnection (or the
// next restore attempt) can finish the job.
static BOOL restore_hardware_or_gamma_entry(ACUDisplayEntry *entry) {
    CGDirectDisplayID display = find_display_by_identity(
        entry->vendor, entry->product, entry->serial);
    switch (entry->backend) {
        case ACUBrightnessBackendDisplayServicesLinear:
            if (display == 0 || gSetLinearBrightness == NULL) {
                return NO;
            }
            return gSetLinearBrightness(
                display, entry->brightness) == kIOReturnSuccess;
        case ACUBrightnessBackendIODisplay: {
            if (display == 0) {
                return NO;
            }
            io_service_t service = io_display_service(display);
            if (service == MACH_PORT_NULL) {
                return NO;
            }
            int result = IODisplaySetFloatParameter(
                service, 0, CFSTR("brightness"), entry->brightness);
            IOObjectRelease(service);
            return result == kIOReturnSuccess;
        }
        case ACUBrightnessBackendDDC:
            if (display == 0) {
                return NO;
            }
            return ddc_restore_value(
                entry->ddc_arm64, entry->ddc_vcp, display,
                entry->ddc_current, entry->ddc_max);
        case ACUBrightnessBackendGamma:
            if (display == 0 || entry->gamma_samples == 0) {
                return NO;
            }
            return CGSetDisplayTransferByTable(
                display, entry->gamma_samples,
                entry->gamma_red, entry->gamma_green,
                entry->gamma_blue) == kCGErrorSuccess;
        default:
            return NO;
    }
}

// Both layers must restore successfully before dropping the recovery record.
static BOOL restore_display_entry(ACUDisplayEntry *entry) {
    BOOL gammaOK = YES;
    if (entry->backend != ACUBrightnessBackendGamma && entry->gamma_samples > 0) {
        CGDirectDisplayID display = find_display_by_identity(
            entry->vendor, entry->product, entry->serial);
        gammaOK = display != 0 && CGSetDisplayTransferByTable(
            display, entry->gamma_samples, entry->gamma_red,
            entry->gamma_green, entry->gamma_blue) == kCGErrorSuccess;
    }
    BOOL hardwareOK = restore_hardware_or_gamma_entry(entry);
    return gammaOK && hardwareOK;
}

// Apply additional software dimming after hardware dimming. Preserve the
// original curve in the same recovery record before changing the output.
static BOOL dim_gamma_overlay(CGDirectDisplayID display, ACUDisplayEntry *entry) {
    const uint32_t capacity = 256;
    CGGammaValue *red = calloc(capacity, sizeof(CGGammaValue));
    CGGammaValue *green = calloc(capacity, sizeof(CGGammaValue));
    CGGammaValue *blue = calloc(capacity, sizeof(CGGammaValue));
    uint32_t count = 0;
    if (!red || !green || !blue ||
        CGGetDisplayTransferByTable(display, capacity, red, green, blue, &count) != kCGErrorSuccess ||
        count == 0 || count > capacity) {
        free(red); free(green); free(blue);
        return NO;
    }
    entry->gamma_samples = count;
    entry->gamma_red = red;
    entry->gamma_green = green;
    entry->gamma_blue = blue;
    persist_dimmed_displays();
    CGGammaValue dimRed[256], dimGreen[256], dimBlue[256];
    for (uint32_t i = 0; i < count; i++) {
        dimRed[i] = red[i] * 0.20f;
        dimGreen[i] = green[i] * 0.20f;
        dimBlue[i] = blue[i] * 0.20f;
    }
    return CGSetDisplayTransferByTable(display, count, dimRed, dimGreen, dimBlue) == kCGErrorSuccess;
}

static void power_reconfiguration_callback(
    CGDirectDisplayID display,
    CGDisplayChangeSummaryFlags flags,
    void *context) {
    (void)context;
    // Color/gamma and transaction-begin notifications are not hotplug events.
    // In particular, our own dimming must not immediately trigger restoration.
    CGDisplayChangeSummaryFlags relevant = kCGDisplayAddFlag | kCGDisplayRemoveFlag |
        kCGDisplayEnabledFlag | kCGDisplayDisabledFlag | kCGDisplaySetModeFlag;
    if ((flags & kCGDisplayBeginConfigurationFlag) || !(flags & relevant)) return;
    acuLog(0, (char *)[NSString stringWithFormat:@"display reconfiguration display=0x%x flags=0x%x", display, flags].UTF8String);
    acuPowerReconfigure();
}

static void register_power_reconfiguration_callback(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      CGDisplayRegisterReconfigurationCallback(
          power_reconfiguration_callback, NULL);
    });
}

// Dim one display through the backend ladder. Returns YES when the display
// was dimmed and its original value was saved.
static BOOL dim_one_display(CGDirectDisplayID display, ACUDisplayEntry *entry) {
    entry->vendor = CGDisplayVendorNumber(display);
    entry->product = CGDisplayModelNumber(display);
    entry->serial = CGDisplaySerialNumber(display);

    // 1. DisplayServices linear brightness (built-in, Apple and
    // system-recognized DDC displays).
    float current = 0;
    if (gCanChangeBrightness != NULL &&
        gCanChangeBrightness(display)) {
        // The regular brightness value is the user-slider domain and may
        // exceed the current panel output while auto brightness is active.
        int readResult = gGetLinearBrightness(display, &current);
        if (readResult == kIOReturnSuccess &&
            valid_brightness(current)) {
            entry->display = display;
            entry->brightness = current;
            entry->backend = ACUBrightnessBackendDisplayServicesLinear;
            entry->valid = 1;
            persist_dimmed_displays();
            int writeResult = gSetLinearBrightness(display, 0.0f);
            if (writeResult == kIOReturnSuccess) {
                entry->display = display;
                entry->brightness = current;
                entry->backend =
                    ACUBrightnessBackendDisplayServicesLinear;
                entry->valid = 1;
                return YES;
            }
            acu_log_warning(
                "acu: dim display 0x%x failed: %d\n",
                display,
                writeResult);
            if (gSetLinearBrightness(display, current) != kIOReturnSuccess) return YES;
            release_display_entry(entry);
            entry->vendor = CGDisplayVendorNumber(display);
            entry->product = CGDisplayModelNumber(display);
            entry->serial = CGDisplaySerialNumber(display);
            persist_dimmed_displays();
        }
    }

    // 2. IODisplay registry brightness (legacy Intel drivers).
    io_service_t service = io_display_service(display);
    if (service != MACH_PORT_NULL) {
        current = 0;
        int readResult = IODisplayGetFloatParameter(
            service, 0, CFSTR("brightness"), &current);
        if (readResult == kIOReturnSuccess &&
            valid_brightness(current)) {
            entry->display = display;
            entry->brightness = current;
            entry->backend = ACUBrightnessBackendIODisplay;
            entry->valid = 1;
            persist_dimmed_displays();
            int writeResult = IODisplaySetFloatParameter(
                service, 0, CFSTR("brightness"), 0.0f);
            if (writeResult == kIOReturnSuccess) {
                entry->display = display;
                entry->brightness = current;
                entry->backend = ACUBrightnessBackendIODisplay;
                entry->valid = 1;
                IOObjectRelease(service);
                return YES;
            }
            acu_log_warning(
                "acu: dim display 0x%x via IODisplay failed: %d\n",
                display,
                writeResult);
            int rollback = IODisplaySetFloatParameter(
                service, 0, CFSTR("brightness"), current);
            if (rollback != kIOReturnSuccess) {
                IOObjectRelease(service);
                return YES;
            }
            release_display_entry(entry);
            entry->vendor = CGDisplayVendorNumber(display);
            entry->product = CGDisplayModelNumber(display);
            entry->serial = CGDisplaySerialNumber(display);
            persist_dimmed_displays();
        }
        IOObjectRelease(service);
    }

    // 3. Raw DDC/CI. Only dim when the current value can be read AND the
    // display honors the write (verified by reading back the target). Many displays
    // support VCP 0x10 (Luminance) and not 0x83 (Brightness).
    uint16_t ddcCurrent = 0;
    uint16_t ddcMax = 0;
    uint8_t ddcVcp = 0;
    BOOL ddcDimmed = NO;
    CFTypeRef avService = NULL;
    io_service_t framebuffer = MACH_PORT_NULL;
    if (gAVServiceCreate != NULL) {
        avService = arm64_av_service_for_display(display);
    }
    if (avService == NULL) {
        framebuffer = intel_framebuffer_for_display(display);
    }
    const uint8_t vcpCodes[2] = {ACU_VCP_LUMINANCE, ACU_VCP_BRIGHTNESS};
    for (int v = 0; v < 2 && !ddcDimmed; v++) {
        uint8_t vcp = vcpCodes[v];
        uint16_t current = 0;
        uint16_t maximum = 0;
        BOOL readOk = avService != NULL
            ? arm64_ddc_read(avService, vcp, &current, &maximum)
            : intel_ddc_read(framebuffer, vcp, &current, &maximum);
        if (!readOk) {
            continue;
        }
        entry->display = display;
        entry->backend = ACUBrightnessBackendDDC;
        entry->ddc_current = current;
        entry->ddc_max = maximum;
        entry->ddc_vcp = vcp;
        entry->ddc_arm64 = avService != NULL;
        entry->valid = 1;
        persist_dimmed_displays();
        uint16_t target = 0;
        BOOL writeOk = avService != NULL
            ? arm64_ddc_write(avService, vcp, target)
            : intel_ddc_write(framebuffer, vcp, target);
        if (!writeOk) {
            // A failed bus transaction may still have reached the display.
            break;
        }
        uint16_t checkCurrent = 0;
        uint16_t checkMax = 0;
        BOOL verified = avService != NULL
            ? arm64_ddc_read(avService, vcp, &checkCurrent, &checkMax)
            : intel_ddc_read(framebuffer, vcp, &checkCurrent, &checkMax);
        if (verified && checkCurrent == target) {
            ddcDimmed = YES;
            ddcVcp = vcp;
            ddcCurrent = current;
            ddcMax = maximum;
            entry->ddc_arm64 = avService != NULL ? 1 : 0;
        } else {
            if (ddc_restore_value(entry->ddc_arm64, vcp, display, current, maximum)) {
                entry->valid = 0;
                persist_dimmed_displays();
            } else {
                break;
            }
        }
    }
    if (avService != NULL) {
        CFRelease(avService);
    }
    if (framebuffer != MACH_PORT_NULL) {
        IOObjectRelease(framebuffer);
    }
    if (!ddcDimmed && entry->valid) return YES;
    if (ddcDimmed) {
        entry->display = display;
        entry->ddc_current = ddcCurrent;
        entry->ddc_max = ddcMax;
        entry->ddc_vcp = ddcVcp;
        entry->backend = ACUBrightnessBackendDDC;
        entry->valid = 1;
        return YES;
    }

    // 4. Gamma table software dimming (DisplayLink, TVs, virtual
    // screens, displays without DDC read support).
    uint32_t capacity = 256;
    uint32_t sampleCount = 0;
    CGGammaValue *red = calloc(capacity, sizeof(CGGammaValue));
    CGGammaValue *green = calloc(capacity, sizeof(CGGammaValue));
    CGGammaValue *blue = calloc(capacity, sizeof(CGGammaValue));
    BOOL gammaDimmed = NO;
    if (red != NULL && green != NULL && blue != NULL &&
        CGGetDisplayTransferByTable(
            display, capacity, red, green, blue, &sampleCount) ==
            kCGErrorSuccess &&
        sampleCount > 0) {
        entry->display = display;
        entry->gamma_samples = sampleCount;
        entry->gamma_red = red;
        entry->gamma_green = green;
        entry->gamma_blue = blue;
        entry->backend = ACUBrightnessBackendGamma;
        entry->valid = 1;
        persist_dimmed_displays();
        CGGammaValue dimRed[256], dimGreen[256], dimBlue[256];
        for (uint32_t i = 0; i < sampleCount; i++) {
            dimRed[i] = red[i] * 0.20f;
            dimGreen[i] = green[i] * 0.20f;
            dimBlue[i] = blue[i] * 0.20f;
        }
        gammaDimmed = CGSetDisplayTransferByTable(
            display, sampleCount, dimRed, dimGreen, dimBlue) == kCGErrorSuccess;
        if (!gammaDimmed) {
            // Retain the original curve until restoration succeeds.
            return YES;
        }
    }
    if (!gammaDimmed) {
        free(red);
        free(green);
        free(blue);
    }
    return gammaDimmed;
}

static BOOL dim_displays(bool external_only) {
    CGDirectDisplayID displays[ACU_MAX_DISPLAYS];
    uint32_t displayCount = 0;
    CGError listResult =
        CGGetOnlineDisplayList(ACU_MAX_DISPLAYS, displays, &displayCount);
    if (listResult != kCGErrorSuccess) {
        acu_log_warning(
                "acu: list displays for dimming failed: %d\n",
                listResult);
        return NO;
    }
    uint32_t count =
        displayCount > ACU_MAX_DISPLAYS ? ACU_MAX_DISPLAYS : displayCount;

    initialize_display_services();
    register_power_reconfiguration_callback();
    BOOL saved = NO;
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID display = displays[i];
        if (external_only && CGDisplayIsBuiltin(display)) {
            continue;
        }
        ACUDisplayEntry *entry = NULL;
        BOOL pendingRestore = NO;
        for (uint32_t j = 0; j < ACU_MAX_DISPLAYS; j++) {
            ACUDisplayEntry *candidate = &gDisplayBrightness[j];
            if (candidate->valid &&
                candidate->vendor == CGDisplayVendorNumber(display) &&
                candidate->product == CGDisplayModelNumber(display) &&
                candidate->serial == CGDisplaySerialNumber(display)) {
                pendingRestore = YES;
            }
            if (!candidate->valid && entry == NULL) {
                entry = candidate;
            }
        }
        // Preserve unresolved originals and avoid dimming the same screen twice.
        if (pendingRestore || entry == NULL) {
            acu_log_warning("acu: skipping dimming display 0x%x: pending recovery or no recovery slot",
                            display);
            continue;
        }
        if (dim_one_display(display, entry)) {
            if (entry->backend != ACUBrightnessBackendGamma &&
                !dim_gamma_overlay(display, entry)) {
                acu_log_warning("acu: additional gamma dimming failed for display 0x%x", display);
            }
            saved = YES;
        }
    }
    return saved;
}

static int save_power_settings_impl(bool external_only) {
    pthread_mutex_lock(&gBrightnessMutex);
    if (gCurrentDisplaysDimmed) {
        pthread_mutex_unlock(&gBrightnessMutex);
        return 1;
    }
    // Load and retry old recovery records before adding current displays.
    // Failed records remain in their slots and must not block other screens.
    [[NSUserDefaults standardUserDefaults] synchronize];
    NSArray *pending = [[NSUserDefaults standardUserDefaults]
        objectForKey:ACUDimmedDisplaysKey];
    if (pending.count > 0) {
        pthread_mutex_unlock(&gBrightnessMutex);
        BOOL restored = acu_restore_persisted_power_settings();
        pthread_mutex_lock(&gBrightnessMutex);
        if (!restored) {
            acu_log_warning("acu: pending brightness recovery retained; dimming other displays");
        }
    } else if (!gBrightnessSaved) {
        clear_display_brightness();
    }
    BOOL saved = dim_displays(external_only);
    gCurrentDisplaysDimmed = saved;
    gBrightnessSaved = gBrightnessSaved || saved;
    if (gBrightnessSaved) {
        persist_dimmed_displays();
    }
    pthread_mutex_unlock(&gBrightnessMutex);
    if (saved) {
        set_shield_background_animation_enabled(NO);
    }
    return saved ? 1 : 0;
}

int acu_save_power_settings(void) {
    return save_power_settings_impl(false);
}

// Test-only: dim external displays only, leaving the built-in display alone.
int acu_save_external_power_settings(void) {
    return save_power_settings_impl(true);
}

int acu_restore_power_settings(void) {
    pthread_mutex_lock(&gBrightnessMutex);
    gCurrentDisplaysDimmed = NO;
    if (!gBrightnessSaved) {
        pthread_mutex_unlock(&gBrightnessMutex);
        return 1;
    }
    BOOL restored = YES;
    initialize_display_services();
    for (uint32_t i = 0; i < ACU_MAX_DISPLAYS; i++) {
        ACUDisplayEntry *entry = &gDisplayBrightness[i];
        if (!entry->valid) {
            continue;
        }
        if (restore_display_entry(entry)) {
            release_display_entry(entry);
            continue;
        }
        acu_log_warning(
            "acu: restore display 0x%x brightness failed\n",
            entry->display);
        restored = NO;
    }
    persist_dimmed_displays();
    if (restored) {
        gBrightnessSaved = NO;
        clear_display_brightness();
        [[NSUserDefaults standardUserDefaults]
            removeObjectForKey:ACUDimmedDisplaysKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
    pthread_mutex_unlock(&gBrightnessMutex);
    if (restored) {
        set_shield_background_animation_enabled(YES);
    }
    return restored ? 1 : 0;
}

// Report whether any dimmed display recovery records are persisted.
int acu_has_persisted_power_settings(void) {
    @autoreleasepool {
        [[NSUserDefaults standardUserDefaults] synchronize];
        NSArray *items = [[NSUserDefaults standardUserDefaults]
            objectForKey:ACUDimmedDisplaysKey];
        return ([items isKindOfClass:[NSArray class]] && items.count > 0) ? 1 : 0;
    }
}

// Restore brightness recorded by a previous process (Guardian killed,
// crash, restart), including saved gamma transfer tables.
int acu_restore_persisted_power_settings(void) {
    @autoreleasepool {
        [[NSUserDefaults standardUserDefaults] synchronize];
        NSArray<NSDictionary *> *items =
            [[NSUserDefaults standardUserDefaults]
                objectForKey:ACUDimmedDisplaysKey];
        if (items.count == 0) {
            return 1;
        }
        pthread_mutex_lock(&gBrightnessMutex);
        clear_display_brightness();
        uint32_t index = 0;
        for (NSDictionary *item in items) {
            if (index >= ACU_MAX_DISPLAYS) {
                break;
            }
            ACUDisplayEntry *entry = &gDisplayBrightness[index];
            entry->backend =
                (ACUBrightnessBackend)[item[@"b"] intValue];
            entry->vendor = (uint32_t)[item[@"v"] intValue];
            entry->product = (uint32_t)[item[@"p"] intValue];
            entry->serial = (uint32_t)[item[@"s"] intValue];
            entry->brightness = [item[@"br"] floatValue];
            entry->ddc_current = (uint16_t)[item[@"dc"] intValue];
            entry->ddc_max = (uint16_t)[item[@"dm"] intValue];
            entry->ddc_arm64 = [item[@"a"] intValue];
            entry->ddc_vcp = (uint8_t)[item[@"vc"] intValue];
            if (entry->backend == ACUBrightnessBackendGamma || item[@"gr"] != nil) {
                NSData *red = item[@"gr"], *green = item[@"gg"], *blue = item[@"gb"];
                if (![red isKindOfClass:[NSData class]] ||
                    ![green isKindOfClass:[NSData class]] ||
                    ![blue isKindOfClass:[NSData class]] || red.length == 0 ||
                    red.length % sizeof(CGGammaValue) != 0 ||
                    red.length != green.length || red.length != blue.length) {
                    continue;
                }
                entry->gamma_samples = (uint32_t)(red.length / sizeof(CGGammaValue));
                entry->gamma_red = malloc(red.length);
                entry->gamma_green = malloc(red.length);
                entry->gamma_blue = malloc(red.length);
                if (!entry->gamma_red || !entry->gamma_green || !entry->gamma_blue) {
                    release_display_entry(entry);
                    continue;
                }
                memcpy(entry->gamma_red, red.bytes, red.length);
                memcpy(entry->gamma_green, green.bytes, red.length);
                memcpy(entry->gamma_blue, blue.bytes, red.length);
            }
            entry->valid = 1;
            index++;
        }
        gBrightnessSaved = index > 0;
        BOOL restored = YES;
        initialize_display_services();
        for (uint32_t i = 0; i < index; i++) {
            ACUDisplayEntry *entry = &gDisplayBrightness[i];
            if (restore_display_entry(entry)) {
                release_display_entry(entry);
            } else {
                restored = NO;
            }
        }
        persist_dimmed_displays();
        if (restored) {
            gBrightnessSaved = NO;
            clear_display_brightness();
            [[NSUserDefaults standardUserDefaults]
                removeObjectForKey:ACUDimmedDisplaysKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
        }
        pthread_mutex_unlock(&gBrightnessMutex);
        return restored ? 1 : 0;
    }
}

// Test-only entry points for the DDC layer.
uint8_t acu_ddc_checksum(uint8_t base, const uint8_t *data, uint32_t count) {
    return ddc_checksum(base, data, count);
}

int acu_ddc_probe(uint32_t display_id, uint16_t *current, uint16_t *maximum) {
    initialize_display_services();
    if (gAVServiceCreate == NULL) {
        return 0;
    }
    CFTypeRef service =
        arm64_av_service_for_display((CGDirectDisplayID)display_id);
    if (service == NULL) {
        return 0;
    }
    const uint8_t vcpCodes[2] = {ACU_VCP_LUMINANCE, ACU_VCP_BRIGHTNESS};
    BOOL ok = NO;
    for (int v = 0; v < 2; v++) {
        if (arm64_ddc_read(service, vcpCodes[v], current, maximum)) {
            ok = YES;
            break;
        }
    }
    CFRelease(service);
    return ok ? 1 : 0;
}

int acu_ddc_set_brightness(uint32_t display_id, uint16_t value) {
    initialize_display_services();
    if (gAVServiceCreate == NULL) {
        return 0;
    }
    CFTypeRef service =
        arm64_av_service_for_display((CGDirectDisplayID)display_id);
    if (service == NULL) {
        return 0;
    }
    uint16_t current = 0, maximum = 0;
    BOOL ok = NO;
    const uint8_t vcpCodes[2] = {ACU_VCP_LUMINANCE, ACU_VCP_BRIGHTNESS};
    for (int v = 0; v < 2; v++) {
        if (arm64_ddc_read(service, vcpCodes[v], &current, &maximum)) {
            ok = arm64_ddc_write(service, vcpCodes[v], value);
            break;
        }
    }
    CFRelease(service);
    return ok ? 1 : 0;
}

// DisplayManagement framework (Lunar's primary brightness backend).
static void *gDMHandle = NULL;
static bool (*DMGetDisplayBrightnessSupport)(uint32_t) = NULL;
static int (*DMSetDisplayBrightness)(uint32_t, float) = NULL;
static int (*DMGetDisplayBrightness)(uint32_t, float *) = NULL;

static void initialize_display_management(void) {
    if (gDMHandle != NULL) {
        return;
    }
    gDMHandle = dlopen(
        "/System/Library/Frameworks/DisplayManagement.framework/DisplayManagement",
        RTLD_LAZY);
    if (gDMHandle == NULL) {
        return;
    }
    DMGetDisplayBrightnessSupport =
        (bool (*)(uint32_t))dlsym(gDMHandle, "DMGetDisplayBrightnessSupport");
    DMSetDisplayBrightness =
        (int (*)(uint32_t, float))dlsym(gDMHandle, "DMSetDisplayBrightness");
    DMGetDisplayBrightness =
        (int (*)(uint32_t, float *))dlsym(gDMHandle, "DMGetDisplayBrightness");
}

int acu_dm_supports(uint32_t display_id) {
    initialize_display_management();
    if (DMGetDisplayBrightnessSupport == NULL) {
        return 0;
    }
    return DMGetDisplayBrightnessSupport(display_id) ? 1 : 0;
}

int acu_dm_set(uint32_t display_id, float value) {
    initialize_display_management();
    if (DMSetDisplayBrightness == NULL) {
        return 0;
    }
    return DMSetDisplayBrightness(display_id, value) == 0 ? 1 : 0;
}

int acu_dm_get(uint32_t display_id, float *value) {
    initialize_display_management();
    if (DMGetDisplayBrightness == NULL) {
        return 0;
    }
    return DMGetDisplayBrightness(display_id, value) == 0 ? 1 : 0;
}

uint32_t acu_online_display_ids(uint32_t *ids, uint32_t max_count) {
    CGDirectDisplayID displays[ACU_MAX_DISPLAYS];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(
            ACU_MAX_DISPLAYS, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    uint32_t limit = count < max_count ? count : max_count;
    for (uint32_t i = 0; i < limit; i++) {
        ids[i] = (uint32_t)displays[i];
    }
    return limit;
}

int acu_display_is_builtin(uint32_t display_id) {
    return CGDisplayIsBuiltin((CGDirectDisplayID)display_id) ? 1 : 0;
}

int acu_clamshell_persisted(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:ACUClamshellEnabledKey] ? 1 : 0;
}

void acu_set_clamshell_persisted(int enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled != 0 forKey:ACUClamshellEnabledKey];
}

int acu_keep_awake_persisted(void) {
    id stored =
        [[NSUserDefaults standardUserDefaults]
            objectForKey:ACUKeepAwakeEnabledKey];
    return stored == nil ? 0 : ([stored boolValue] ? 1 : 0);
}

void acu_set_keep_awake_persisted(int enabled) {
    [[NSUserDefaults standardUserDefaults]
        setBool:enabled != 0
         forKey:ACUKeepAwakeEnabledKey];
}

int acu_bluetooth_presence_enabled(void) {
    return bluetooth_presence_enabled() ? 1 : 0;
}

void acu_set_bluetooth_presence_enabled(int enabled) {
    [[NSUserDefaults standardUserDefaults]
        setBool:enabled != 0
         forKey:ACUBluetoothPresenceEnabledKey];
    on_main_sync(^{
      update_bluetooth_presence_menu();
    });
}

void acu_set_bluetooth_presence_status(const char *status) {
    if (status == NULL) {
        return;
    }
    @autoreleasepool {
        NSString *value = [NSString stringWithUTF8String:status];
        on_main_sync(^{
          gBluetoothPresenceStatusItem.title = value;
        });
    }
}

char *acu_bluetooth_presence_address(void) {
    @autoreleasepool {
        NSString *address = bluetooth_presence_address();
        return address.length > 0 ? strdup(address.UTF8String) : NULL;
    }
}

int acu_bluetooth_connection_status(const char *address) {
    if (address == NULL || address[0] == '\0') {
        return -1;
    }
    @autoreleasepool {
        IOBluetoothHostController *controller =
            [IOBluetoothHostController defaultController];
        if (controller == nil ||
            controller.powerState != kBluetoothHCIPowerStateON) {
            return -1;
        }
        NSString *value = [NSString stringWithUTF8String:address];
        IOBluetoothDevice *device =
            [IOBluetoothDevice deviceWithAddressString:value];
        if (device == nil || !device.isPaired) {
            return -1;
        }
        return device.isConnected ? 1 : 0;
    }
}

void acu_bluetooth_connect(const char *address) {
    if (address == NULL || address[0] == '\0') {
        return;
    }
    @autoreleasepool {
        NSString *value = [NSString stringWithUTF8String:address];
        if (gBluetoothConnectionsInFlight == nil) {
            gBluetoothConnectionsInFlight = [NSMutableSet new];
            gBluetoothConnectionDelegate =
                [ACUBluetoothConnectionDelegate new];
        }
        @synchronized(gBluetoothConnectionsInFlight) {
            if ([gBluetoothConnectionsInFlight containsObject:value]) {
                return;
            }
            [gBluetoothConnectionsInFlight addObject:value];
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
          @autoreleasepool {
              IOBluetoothDevice *device =
                  [IOBluetoothDevice deviceWithAddressString:value];
              if (device == nil || !device.isPaired || device.isConnected) {
                  @synchronized(gBluetoothConnectionsInFlight) {
                      [gBluetoothConnectionsInFlight removeObject:value];
                  }
                  return;
              }
              IOReturn result =
                  [device openConnection:gBluetoothConnectionDelegate];
              if (result != kIOReturnSuccess) {
                  @synchronized(gBluetoothConnectionsInFlight) {
                      [gBluetoothConnectionsInFlight removeObject:value];
                  }
              }
          }
        });
    }
}

int acu_set_bluetooth_disconnect_watch(const char *address) {
    @autoreleasepool {
        NSString *requestedAddress =
            address != NULL && address[0] != '\0'
                ? [NSString stringWithUTF8String:address]
                : nil;
        __block BOOL registered = NO;
        on_main_sync(^{
          if (requestedAddress.length == 0) {
              [gBluetoothDisconnectNotification unregister];
              gBluetoothDisconnectNotification = nil;
              gBluetoothDisconnectObserver = nil;
              gBluetoothDisconnectAddress = nil;
              registered = YES;
              return;
          }
          if (gBluetoothDisconnectNotification != nil &&
              [requestedAddress caseInsensitiveCompare:
                                    gBluetoothDisconnectAddress] ==
                  NSOrderedSame) {
              registered = YES;
              return;
          }

          [gBluetoothDisconnectNotification unregister];
          gBluetoothDisconnectNotification = nil;
          gBluetoothDisconnectObserver = nil;
          gBluetoothDisconnectAddress = nil;

          IOBluetoothDevice *device =
              [IOBluetoothDevice deviceWithAddressString:requestedAddress];
          if (device == nil || !device.isPaired) {
              return;
          }

          gBluetoothDisconnectObserver =
              [[ACUBluetoothDisconnectObserver alloc]
                  initWithAddress:requestedAddress];
          gBluetoothDisconnectAddress = [requestedAddress copy];
          IOBluetoothUserNotification *notification =
              [device registerForDisconnectNotification:
                          gBluetoothDisconnectObserver
                                               selector:
                          @selector(deviceDisconnected:fromDevice:)];
          if (notification == nil) {
              gBluetoothDisconnectObserver = nil;
              gBluetoothDisconnectAddress = nil;
              return;
          }

          if (!device.isConnected) {
              [notification unregister];
              gBluetoothDisconnectObserver = nil;
              gBluetoothDisconnectAddress = nil;
              return;
          }

          gBluetoothDisconnectNotification = notification;
          registered = YES;
        });
        return registered ? 1 : 0;
    }
}

int acu_gamma_white_level(uint32_t display, float *value) {
    CGGammaValue red[256], green[256], blue[256];
    uint32_t count = 0;
    if (CGGetDisplayTransferByTable(display, 256, red, green, blue, &count) != kCGErrorSuccess || count == 0 || count > 256) return 0;
    *value = (red[count - 1] + green[count - 1] + blue[count - 1]) / 3.0f;
    return 1;
}
