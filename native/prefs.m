// What Pulse remembers, and the login item. Main thread only.
#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>

#include "pulse.h"

static BOOL at_login;

// The opening event is only there while the app finishes launching.
void pulse_watch_launch(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        NSAppleEventDescriptor *event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
        at_login = event.eventID == kAEOpenApplication && [event paramDescriptorForKeyword:keyAEPropData].enumCodeValue == keyAELaunchedAsLogInItem;
    }];
}

uint32_t pulse_opened_at_login(void) { return at_login; }

static NSString *name(const uint8_t *key, size_t len) { return [[NSString alloc] initWithBytes:key length:len encoding:NSUTF8StringEncoding]; }

int32_t pulse_pref(const uint8_t *key, size_t len, int32_t fallback) {
    @autoreleasepool {
        id value = [NSUserDefaults.standardUserDefaults objectForKey:name(key, len)];
        return [value isKindOfClass:NSNumber.class] ? [value intValue] : fallback;
    }
}

void pulse_set_pref(const uint8_t *key, size_t len, int32_t value) {
    @autoreleasepool { [NSUserDefaults.standardUserDefaults setInteger:value forKey:name(key, len)]; }
}

uint32_t pulse_login(void) {
    // The bare binary has no bundle to register.
    if (!NSBundle.mainBundle.bundleIdentifier) return PULSE_LOGIN_OFF;
    switch (SMAppService.mainAppService.status) {
        case SMAppServiceStatusEnabled: return PULSE_LOGIN_ON;
        case SMAppServiceStatusRequiresApproval: return PULSE_LOGIN_ASK;
        default: return PULSE_LOGIN_OFF;
    }
}

uint32_t pulse_set_login(uint32_t on) {
    if (!NSBundle.mainBundle.bundleIdentifier) return PULSE_LOGIN_REFUSED;
    @autoreleasepool {
        NSError *error = nil;
        BOOL done = on ? [SMAppService.mainAppService registerAndReturnError:&error] : [SMAppService.mainAppService unregisterAndReturnError:&error];
        uint32_t now = pulse_login();
        return !done && on && now == PULSE_LOGIN_OFF ? PULSE_LOGIN_REFUSED : now;
    }
}
