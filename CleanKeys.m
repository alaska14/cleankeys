#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <unistd.h>

extern int DisplayServicesGetBrightness(CGDirectDisplayID display, float *brightness);
extern int DisplayServicesSetBrightness(CGDirectDisplayID display, float brightness);

static id gKeyboardClient = nil;
static CFMachPortRef gEventTap = NULL;

#pragma mark - Hardware Audio & Display Controls

static BOOL setDeviceVolumeOnElement(AudioDeviceID deviceID, UInt32 element, float delta) {
    AudioObjectPropertyAddress volAddr = {
        kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyScopeOutput,
        element
    };
    if (!AudioObjectHasProperty(deviceID, &volAddr)) return NO;

    Boolean isSettable = false;
    if (AudioObjectIsPropertySettable(deviceID, &volAddr, &isSettable) != noErr || !isSettable) {
        return NO;
    }

    Float32 vol = 0;
    UInt32 size = sizeof(vol);
    if (AudioObjectGetPropertyData(deviceID, &volAddr, 0, NULL, &size, &vol) != noErr) {
        return NO;
    }

    vol += delta;
    if (vol < 0.0f) vol = 0.0f;
    if (vol > 1.0f) vol = 1.0f;
    return (AudioObjectSetPropertyData(deviceID, &volAddr, 0, NULL, sizeof(vol), &vol) == noErr);
}

// Like macOS: pressing a volume key while muted unmutes the output.
static void unmuteDeviceIfNeeded(AudioDeviceID deviceID) {
    UInt32 elements[] = { kAudioObjectPropertyElementMain, 1, 2 };
    for (int i = 0; i < 3; i++) {
        AudioObjectPropertyAddress muteAddr = { kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, elements[i] };
        if (!AudioObjectHasProperty(deviceID, &muteAddr)) continue;
        UInt32 mute = 0;
        UInt32 size = sizeof(mute);
        if (AudioObjectGetPropertyData(deviceID, &muteAddr, 0, NULL, &size, &mute) == noErr && mute) {
            Boolean settable = false;
            if (AudioObjectIsPropertySettable(deviceID, &muteAddr, &settable) == noErr && settable) {
                mute = 0;
                AudioObjectSetPropertyData(deviceID, &muteAddr, 0, NULL, sizeof(mute), &mute);
            }
        }
    }
}

// AppleScript fallback. Runs asynchronously on the main queue *after* the event-tap
// callback has returned, so a slow AppleScript can never stall the tap (macOS disables
// taps that take too long, which would drop key presses).
static void adjustVolumeViaAppleScriptAsync(float delta) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAppleScript *asGet = [[NSAppleScript alloc] initWithSource:@"output volume of (get volume settings)"];
        NSAppleEventDescriptor *res = [asGet executeAndReturnError:nil];
        if (!res) return;
        int currentVol = (int)[res int32Value];
        int change = (int)roundf(delta * 100.0f);
        if (change == 0) change = (delta > 0) ? 1 : -1;
        int newVol = currentVol + change;
        if (newVol < 0) newVol = 0;
        if (newVol > 100) newVol = 100;
        NSString *setSrc = [NSString stringWithFormat:@"set volume output volume %d without output muted", newVol];
        [[[NSAppleScript alloc] initWithSource:setSrc] executeAndReturnError:nil];
    });
}

BOOL adjustVolume(float delta) {
    // 1. Direct CoreAudio HAL control
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID deviceID = kAudioObjectUnknown;
    UInt32 size = sizeof(deviceID);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &deviceID) == noErr && deviceID != kAudioObjectUnknown) {
        // Try master channel (0) first
        if (setDeviceVolumeOnElement(deviceID, kAudioObjectPropertyElementMain, delta)) {
            unmuteDeviceIfNeeded(deviceID);
            return YES;
        }

        // Fall back to discrete stereo channels (1 & 2)
        // Essential for AirPods, Bluetooth headphones, external USB DACs & monitors
        BOOL ch1 = setDeviceVolumeOnElement(deviceID, 1, delta);
        BOOL ch2 = setDeviceVolumeOnElement(deviceID, 2, delta);
        if (ch1 || ch2) {
            unmuteDeviceIfNeeded(deviceID);
            return YES;
        }
    }

    // 2. High-level AppleScript fallback (bypasses HUD and talks directly to macOS sound server)
    adjustVolumeViaAppleScriptAsync(delta);
    return YES;
}

static BOOL setDeviceMuteOnElement(AudioDeviceID deviceID, UInt32 element) {
    AudioObjectPropertyAddress muteAddr = {
        kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput,
        element
    };
    if (!AudioObjectHasProperty(deviceID, &muteAddr)) return NO;

    Boolean isSettable = false;
    if (AudioObjectIsPropertySettable(deviceID, &muteAddr, &isSettable) != noErr || !isSettable) {
        return NO;
    }

    UInt32 mute = 0;
    UInt32 size = sizeof(mute);
    if (AudioObjectGetPropertyData(deviceID, &muteAddr, 0, NULL, &size, &mute) != noErr) {
        return NO;
    }

    mute = !mute;
    return (AudioObjectSetPropertyData(deviceID, &muteAddr, 0, NULL, sizeof(mute), &mute) == noErr);
}

BOOL toggleMute(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID deviceID = kAudioObjectUnknown;
    UInt32 size = sizeof(deviceID);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &deviceID) == noErr && deviceID != kAudioObjectUnknown) {
        if (setDeviceMuteOnElement(deviceID, kAudioObjectPropertyElementMain)) {
            return YES;
        }
        BOOL ch1 = setDeviceMuteOnElement(deviceID, 1);
        BOOL ch2 = setDeviceMuteOnElement(deviceID, 2);
        if (ch1 || ch2) return YES;
    }

    // High-level AppleScript fallback (async, so the event tap is never stalled)
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAppleScript *asGet = [[NSAppleScript alloc] initWithSource:@"output muted of (get volume settings)"];
        NSAppleEventDescriptor *res = [asGet executeAndReturnError:nil];
        if (!res) return;
        BOOL isMuted = (BOOL)[res booleanValue];
        NSString *setSrc = [NSString stringWithFormat:@"set volume output muted %s", isMuted ? "false" : "true"];
        [[[NSAppleScript alloc] initWithSource:setSrc] executeAndReturnError:nil];
    });
    return YES;
}

#pragma mark - Display brightness (per display, follows the mouse)

// How brightness is changed for a display, chosen automatically:
//   Native  : the built-in screen and Apple displays (DisplayServices)
//   DDC     : external monitors, real hardware backlight via DDC/CI over the display cable
//   Gamma   : real displays without DDC (software dimming through the colour tables)
//   Overlay : virtual displays such as an iPad used via Sidecar (a click-through black layer)
// The DDC/I2C protocol and the display-to-service lookup follow the approach of the MIT-licensed
// m1ddc project (https://github.com/waydabber/m1ddc), reimplemented here.
typedef NS_ENUM(NSInteger, CKMode) { CKModeResolving, CKModeNative, CKModeDDC, CKModeGamma, CKModeOverlay };

typedef CFTypeRef CKAVServiceRef;
static CKAVServiceRef (*pAVCreateWithService)(CFAllocatorRef, io_service_t);
static IOReturn (*pAVReadI2C)(CKAVServiceRef, uint32_t, uint32_t, void *, uint32_t);
static IOReturn (*pAVWriteI2C)(CKAVServiceRef, uint32_t, uint32_t, void *, uint32_t);
static CFDictionaryRef (*pDisplayInfo)(CGDirectDisplayID);
static bool (*pCanChangeBrightness)(CGDirectDisplayID);

static const float kMinSoftwareLevel = 0.08f;   // software dimming never goes fully black
static const float kBrightnessStep   = 0.0625f; // 16 steps, like macOS
static int gForceSoftware = 0;                  // --demo-dim only: 1 = gamma where possible, 2 = overlay

#define CKLOG(...) do { if (log) [log appendFormat:__VA_ARGS__]; } while (0)

static void loadDisplayPrivateSymbols(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        pAVCreateWithService = (CKAVServiceRef (*)(CFAllocatorRef, io_service_t))dlsym(RTLD_DEFAULT, "IOAVServiceCreateWithService");
        pAVReadI2C  = (IOReturn (*)(CKAVServiceRef, uint32_t, uint32_t, void *, uint32_t))dlsym(RTLD_DEFAULT, "IOAVServiceReadI2C");
        pAVWriteI2C = (IOReturn (*)(CKAVServiceRef, uint32_t, uint32_t, void *, uint32_t))dlsym(RTLD_DEFAULT, "IOAVServiceWriteI2C");
        pDisplayInfo = (CFDictionaryRef (*)(CGDirectDisplayID))dlsym(RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
        pCanChangeBrightness = (bool (*)(CGDirectDisplayID))dlsym(RTLD_DEFAULT, "DisplayServicesCanChangeBrightness");
    });
}

// Real hardware displays have an IORegistry location; virtual ones (Sidecar, AirPlay) do not.
static BOOL displayIsRealHardware(CGDirectDisplayID did) {
    if (CGDisplayIsBuiltin(did)) return YES;
    if (!pDisplayInfo) return YES;
    CFDictionaryRef info = pDisplayInfo(did);
    if (!info) return NO;
    BOOL real = ((__bridge NSDictionary *)info)[@"IODisplayLocation"] != nil;
    CFRelease(info);
    return real;
}

#pragma mark DDC/CI

#define CK_DDC_DATA_ADDRESS 0x51
#define CK_VCP_LUMINANCE    0x10

static BOOL ddcWriteVCP(CKAVServiceRef svc, uint32_t chip, uint8_t vcp, uint16_t value) {
    uint8_t pkt[6] = { 0x84, 0x03, vcp, (uint8_t)(value >> 8), (uint8_t)(value & 0xFF), 0 };
    pkt[5] = 0x6E ^ CK_DDC_DATA_ADDRESS ^ pkt[0] ^ pkt[1] ^ pkt[2] ^ pkt[3] ^ pkt[4];
    for (int i = 0; i < 2; i++) { // twice: some monitors drop the first packet
        usleep(10000);
        if (pAVWriteI2C(svc, chip, CK_DDC_DATA_ADDRESS, pkt, sizeof(pkt)) != kIOReturnSuccess) return NO;
    }
    return YES;
}

static BOOL ddcReadVCP(CKAVServiceRef svc, uint32_t chip, uint8_t vcp, uint16_t *current, uint16_t *maximum) {
    for (int attempt = 0; attempt < 3; attempt++) {
        uint8_t req[4] = { 0x82, 0x01, vcp, 0 };
        req[3] = 0x6E ^ CK_DDC_DATA_ADDRESS ^ req[0] ^ req[1] ^ req[2];
        usleep(10000);
        if (pAVWriteI2C(svc, chip, CK_DDC_DATA_ADDRESS, req, sizeof(req)) != kIOReturnSuccess) continue;
        usleep(chip == 0xB7 ? 50000 : 40000); // the monitor needs time to prepare its reply
        uint8_t reply[12] = { 0 };
        if (pAVReadI2C(svc, chip, CK_DDC_DATA_ADDRESS, reply, sizeof(reply)) != kIOReturnSuccess) continue;
        uint16_t mx = (uint16_t)((reply[6] << 8) | reply[7]);
        uint16_t cv = (uint16_t)((reply[8] << 8) | reply[9]);
        if (reply[2] != 0x02 || reply[4] != vcp || mx == 0 || cv > mx) continue; // not a valid "VCP reply"
        *maximum = mx; *current = cv;
        return YES;
    }
    return NO;
}

static BOOL isMCDP29XXProxy(io_service_t proxy) {
    io_registry_entry_t parent = MACH_PORT_NULL;
    if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) != KERN_SUCCESS) return NO;
    CFTypeRef cls = IORegistryEntryCreateCFProperty(parent, CFSTR("EPICProviderClass"), kCFAllocatorDefault, 0);
    BOOL result = cls && CFGetTypeID(cls) == CFStringGetTypeID() &&
                  CFStringCompare(cls, CFSTR("AppleDCPMCDP29XX"), 0) == kCFCompareEqualTo;
    if (cls) CFRelease(cls);
    IOObjectRelease(parent);
    return result;
}

// Finds the I2C service that talks to this display's monitor (Apple Silicon).
static BOOL findAVServiceForDisplay(CGDirectDisplayID did, CKAVServiceRef *outService, uint32_t *outChip, NSMutableString *log) {
    if (!pDisplayInfo || !pAVCreateWithService || !pAVReadI2C || !pAVWriteI2C) {
        CKLOG(@"  DDC unavailable on this system (missing IOAVService / CoreDisplay symbols)\n");
        return NO;
    }
    CFDictionaryRef info = pDisplayInfo(did);
    if (!info) return NO;
    NSString *location = [((__bridge NSDictionary *)info)[@"IODisplayLocation"] copy];
    CFRelease(info);
    if (!location) return NO;

    io_registry_entry_t adapter = IORegistryEntryCopyFromPath(kIOMainPortDefault, (__bridge CFStringRef)location);
    if (adapter == MACH_PORT_NULL) return NO;
    uint64_t adapterID = 0;
    BOOL haveID = IORegistryEntryGetRegistryEntryID(adapter, &adapterID) == KERN_SUCCESS;
    IOObjectRelease(adapter);
    if (!haveID) return NO;

    io_iterator_t iter = 0;
    if (IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane,
                                      kIORegistryIterateRecursively, &iter) != KERN_SUCCESS) return NO;
    BOOL framebufferMatches = NO, found = NO;
    io_service_t svc;
    while (!found && (svc = IOIteratorNext(iter)) != MACH_PORT_NULL) {
        if (IOObjectConformsTo(svc, "IOMobileFramebuffer")) {
            uint64_t fbID = 0;
            framebufferMatches = IORegistryEntryGetRegistryEntryID(svc, &fbID) == KERN_SUCCESS && fbID == adapterID;
            IOObjectRelease(svc);
            continue;
        }
        io_name_t name = { 0 };
        IORegistryEntryGetName(svc, name);
        if (framebufferMatches && strcmp(name, "DCPAVServiceProxy") == 0) {
            CFTypeRef loc = IORegistryEntrySearchCFProperty(svc, kIOServicePlane, CFSTR("Location"),
                                                            kCFAllocatorDefault, kIORegistryIterateRecursively);
            BOOL external = loc && CFGetTypeID(loc) == CFStringGetTypeID() &&
                            CFStringCompare(loc, CFSTR("External"), 0) == kCFCompareEqualTo;
            if (loc) CFRelease(loc);
            if (external) {
                CKAVServiceRef avs = pAVCreateWithService(kCFAllocatorDefault, svc);
                if (avs) {
                    *outService = avs;
                    *outChip = isMCDP29XXProxy(svc) ? 0xB7 : 0x37;
                    found = YES;
                }
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return found;
}

#pragma mark Backend detection

typedef struct { CKMode mode; float level; CKAVServiceRef service; uint32_t chip; uint16_t maxValue; } CKBackend;

static CKBackend detectBackend(CGDirectDisplayID did, NSMutableString *log) {
    loadDisplayPrivateSymbols();
    CKBackend r = { CKModeOverlay, 1.0f, NULL, 0x37, 0 };
    BOOL builtin = CGDisplayIsBuiltin(did) != 0;
    BOOL real = displayIsRealHardware(did);
    CKLOG(@"  builtin=%d realHardware=%d\n", builtin, real);
    if (gForceSoftware) { r.mode = (real && gForceSoftware == 1) ? CKModeGamma : CKModeOverlay; return r; }

    if (builtin || real) {
        float b = 0.0f;
        BOOL can = (builtin || !pCanChangeBrightness) ? YES : pCanChangeBrightness(did);
        int rc = can ? DisplayServicesGetBrightness(did, &b) : -1;
        CKLOG(@"  DisplayServices: canChange=%d get=%d value=%.3f\n", can, rc, b);
        if (can && rc == 0) { r.mode = CKModeNative; r.level = b; return r; }
    }
    if (real && !builtin) {
        CKAVServiceRef svc = NULL; uint32_t chip = 0x37;
        if (findAVServiceForDisplay(did, &svc, &chip, log)) {
            uint16_t cur = 0, mx = 0;
            if (ddcReadVCP(svc, chip, CK_VCP_LUMINANCE, &cur, &mx)) {
                CKLOG(@"  DDC: brightness read ok (%u of %u, chip 0x%X)\n", cur, mx, chip);
                r.mode = CKModeDDC; r.level = (float)cur / (float)mx;
                r.service = svc; r.chip = chip; r.maxValue = mx;
                return r;
            }
            CKLOG(@"  DDC: service found but the monitor did not answer a brightness read -> software dimming\n");
            CFRelease(svc);
        } else {
            CKLOG(@"  DDC: no I2C service found for this display -> software dimming\n");
        }
    }
    // Colour-table dimming needs a real display. An Apple-made display that macOS cannot dim natively is,
    // in practice, an iPad used through Sidecar, which only the overlay can dim.
    BOOL appleButNotNative = !builtin && CGDisplayVendorNumber(did) == 0x610;
    r.mode = (real && !appleButNotNative) ? CKModeGamma : CKModeOverlay;
    return r;
}

#pragma mark CKDisplay

static NSMutableDictionary<NSNumber *, id> *gDisplays;           // displayID -> CKDisplay
static NSMutableDictionary<NSString *, NSNumber *> *gSoftLevels; // display UUID -> software brightness (survives reconnects)

static NSString *uuidForDisplay(CGDirectDisplayID did) {
    CFUUIDRef u = CGDisplayCreateUUIDFromDisplayID(did);
    if (!u) return [NSString stringWithFormat:@"display-%u", did];
    NSString *str = (__bridge_transfer NSString *)CFUUIDCreateString(kCFAllocatorDefault, u);
    CFRelease(u);
    return str;
}

static NSScreen *screenForDisplayID(CGDirectDisplayID did) {
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == did) return screen;
    }
    return nil;
}

// The display the mouse pointer is on (brightness keys always act on that one).
static CGDirectDisplayID displayUnderMouse(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = e ? CGEventGetLocation(e) : CGPointZero;
    if (e) CFRelease(e);
    CGDirectDisplayID found = 0; uint32_t n = 0;
    if (e && CGGetDisplaysWithPoint(p, 1, &found, &n) == kCGErrorSuccess && n == 1) return found;
    return CGMainDisplayID();
}

static float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

@interface CKDisplay : NSObject
+ (CKDisplay *)displayForID:(CGDirectDisplayID)did;
+ (void)refreshAll;
+ (void)tearDownAll;
- (void)adjustBy:(float)delta;
@end

@implementation CKDisplay {
    CGDirectDisplayID _did;
    NSString *_uuid;
    CKMode _mode;
    float _level;
    float _queuedDelta;
    CKAVServiceRef _service;
    uint32_t _chip;
    uint16_t _maxValue;
    dispatch_queue_t _ddcQueue;
    int _pendingDDC;
    BOOL _ddcWorkerRunning;
    NSWindow *_overlay;
    BOOL _gammaActive;
}

+ (dispatch_queue_t)resolveQueue {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("net.monolab.cleankeys.resolve", DISPATCH_QUEUE_SERIAL); });
    return q;
}

+ (CKDisplay *)displayForID:(CGDirectDisplayID)did {
    if (!gDisplays) { gDisplays = [NSMutableDictionary dictionary]; gSoftLevels = [NSMutableDictionary dictionary]; }
    CKDisplay *d = gDisplays[@(did)];
    if (!d) {
        d = [[CKDisplay alloc] initWithDisplayID:did];
        gDisplays[@(did)] = d;
        [d resolveAsync];
    }
    return d;
}

+ (void)refreshAll {
    [self tearDownAll];
    uint32_t count = 0; CGDirectDisplayID ids[16];
    if (CGGetOnlineDisplayList(16, ids, &count) != kCGErrorSuccess) return;
    for (uint32_t i = 0; i < count; i++) [self displayForID:ids[i]]; // resolves and re-applies software dimming
}

+ (void)tearDownAll {
    BOOL anyGamma = NO;
    for (CKDisplay *d in gDisplays.allValues) { anyGamma = anyGamma || d->_gammaActive; [d tearDown]; }
    [gDisplays removeAllObjects];
    if (anyGamma) CGDisplayRestoreColorSyncSettings();
}

- (instancetype)initWithDisplayID:(CGDirectDisplayID)did {
    if ((self = [super init])) {
        _did = did;
        _uuid = uuidForDisplay(did);
        _mode = CKModeResolving;
        _pendingDDC = -1;
        _ddcQueue = dispatch_queue_create("net.monolab.cleankeys.ddc", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)tearDown {
    [_overlay orderOut:nil];
    _overlay = nil;
    if (_service) { CFRelease(_service); _service = NULL; }
}

- (void)resolveAsync {
    _mode = CKModeResolving;
    CGDirectDisplayID did = _did;
    dispatch_async([CKDisplay resolveQueue], ^{
        CKBackend b = detectBackend(did, nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gDisplays[@(did)] != self) { if (b.service) CFRelease(b.service); return; } // torn down meanwhile
            self->_mode = b.mode; self->_level = b.level;
            self->_service = b.service; self->_chip = b.chip; self->_maxValue = b.maxValue;
            if (b.mode == CKModeGamma || b.mode == CKModeOverlay) {
                self->_level = gSoftLevels[self->_uuid] ? gSoftLevels[self->_uuid].floatValue : 1.0f;
                [self applySoftware];
            }
            float queued = self->_queuedDelta; self->_queuedDelta = 0;
            if (queued != 0) [self applyDelta:queued];
        });
    });
}

- (void)adjustBy:(float)delta {
    if (_mode == CKModeResolving) { _queuedDelta += delta; return; } // applied as soon as detection finishes
    [self applyDelta:delta];
}

- (void)applyDelta:(float)delta {
    switch (_mode) {
        case CKModeNative: {
            float b = 0.0f;
            if (DisplayServicesGetBrightness(_did, &b) == 0)
                DisplayServicesSetBrightness(_did, clampf(b + delta, 0.0f, 1.0f));
            break;
        }
        case CKModeDDC:
            _level = clampf(_level + delta, 0.0f, 1.0f);
            [self writeDDCLatest];
            break;
        case CKModeGamma:
        case CKModeOverlay:
            _level = clampf(_level + delta, kMinSoftwareLevel, 1.0f);
            gSoftLevels[_uuid] = @(_level);
            [self applySoftware];
            break;
        case CKModeResolving:
            break;
    }
}

// DDC is slow (tens of milliseconds), so writes happen on a background queue and only the latest value is sent.
- (void)writeDDCLatest {
    int value = (int)lroundf(_level * _maxValue);
    @synchronized (self) {
        _pendingDDC = value;
        if (_ddcWorkerRunning) return;
        _ddcWorkerRunning = YES;
    }
    CKAVServiceRef svc = (CKAVServiceRef)CFRetain(_service);
    uint32_t chip = _chip;
    dispatch_async(_ddcQueue, ^{
        for (;;) {
            int v;
            @synchronized (self) {
                v = self->_pendingDDC;
                if (v < 0) { self->_ddcWorkerRunning = NO; break; }
                self->_pendingDDC = -1;
            }
            ddcWriteVCP(svc, chip, CK_VCP_LUMINANCE, (uint16_t)v);
        }
        CFRelease(svc);
    });
}

- (void)applySoftware {
    if (_level >= 0.999f) { [self clearSoftware]; return; }
    if (_mode == CKModeGamma) {
        CGGammaValue v = _level;
        if (CGSetDisplayTransferByFormula(_did, 0, v, 1, 0, v, 1, 0, v, 1) == kCGErrorSuccess) {
            _gammaActive = YES;
            [_overlay orderOut:nil];
            return;
        }
        _mode = CKModeOverlay; // this display refuses gamma changes: use the overlay instead
    }
    NSScreen *screen = screenForDisplayID(_did);
    if (!screen) return;
    if (!_overlay) {
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered defer:NO];
        w.releasedWhenClosed = NO;
        w.opaque = NO;
        w.hasShadow = NO;
        w.ignoresMouseEvents = YES;
        w.level = (NSWindowLevel)CGShieldingWindowLevel();
        w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                               NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        _overlay = w;
    }
    [_overlay setFrame:screen.frame display:NO];
    _overlay.backgroundColor = [NSColor colorWithWhite:0.0 alpha:1.0 - _level];
    [_overlay orderFrontRegardless];
}

- (void)clearSoftware {
    [_overlay orderOut:nil];
    if (_gammaActive) {
        _gammaActive = NO;
        CGDisplayRestoreColorSyncSettings();
        for (CKDisplay *other in gDisplays.allValues) // that call reset every display: re-apply the others
            if (other != self && other->_gammaActive) [other applySoftware];
    }
}

@end

static void displayConfigurationChanged(CGDirectDisplayID did, CGDisplayChangeSummaryFlags flags, void *ctx) {
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    static BOOL pending = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pending) return;
        pending = YES; // several callbacks fire per change: rebuild once, after things settle
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            pending = NO;
            [CKDisplay refreshAll];
        });
    });
}

// Brightness keys: always handled here (so Apple's popup never shows), on the display under the mouse.
static void adjustDisplayBrightnessOn(CGDirectDisplayID did, float delta) {
    [[CKDisplay displayForID:did] adjustBy:delta];
}

BOOL adjustDisplayBrightness(float delta) {
    adjustDisplayBrightnessOn(displayUnderMouse(), delta);
    return YES;
}

static void printDiagnostics(void) {
    loadDisplayPrivateSymbols();
    uint32_t count = 0; CGDirectDisplayID ids[16];
    CGGetOnlineDisplayList(16, ids, &count);
    CGDirectDisplayID mouse = displayUnderMouse();
    printf("CleanKeys display diagnostics: %u online display(s)\n", count);
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID did = ids[i];
        NSMutableString *log = [NSMutableString string];
        CKBackend b = detectBackend(did, log);
        const char *modes[] = { "resolving", "native (DisplayServices)", "DDC hardware backlight", "software (gamma)", "software (overlay)" };
        CGSize size = CGDisplayBounds(did).size;
        printf("\n[%u] id=%u uuid=%s%s%s\n    %.0fx%.0f vendor=0x%X model=0x%X\n%s    => brightness keys use: %s\n",
               i + 1, did, uuidForDisplay(did).UTF8String, did == CGMainDisplayID() ? " (main)" : "",
               did == mouse ? " (mouse here)" : "", size.width, size.height,
               CGDisplayVendorNumber(did), CGDisplayModelNumber(did), log.UTF8String, modes[b.mode]);
        if (b.service) CFRelease(b.service);
    }
}

// Everything a bug report needs about this Mac's displays, as text for the issue body.
static NSString *bugReportDiagnostics(void) {
    loadDisplayPrivateSymbols();
    NSMutableString *out = [NSMutableString string];
    uint32_t count = 0; CGDirectDisplayID ids[16];
    CGGetOnlineDisplayList(16, ids, &count);
    CGDirectDisplayID mouse = displayUnderMouse();
    [out appendFormat:@"Displays: %u online, mouse on display id %u\n", count, mouse];
    const char *modes[] = { "resolving", "native (DisplayServices)", "DDC hardware backlight", "software (gamma)", "software (overlay)" };
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID did = ids[i];
        CKBackend b = detectBackend(did, nil);
        CGSize size = CGDisplayBounds(did).size;
        [out appendFormat:@"  id=%u %.0fx%.0f vendor=0x%X builtin=%d -> %s%s\n",
                          did, size.width, size.height, CGDisplayVendorNumber(did),
                          CGDisplayIsBuiltin(did) ? 1 : 0, modes[b.mode],
                          did == mouse ? " (mouse here)" : ""];
        if (b.service) CFRelease(b.service);
    }
    return out;
}

BOOL adjustKeyboardBrightness(float delta) {
    if (!gKeyboardClient) {
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreBrightness.framework"] load];
        gKeyboardClient = [[NSClassFromString(@"KeyboardBrightnessClient") alloc] init];
    }
    if (!gKeyboardClient) return NO;

    SEL selGet = @selector(brightnessForKeyboard:);
    SEL selSet = @selector(setBrightness:forKeyboard:);
    SEL selSetAuto = @selector(enableAutoBrightness:forKeyboard:);
    if (![gKeyboardClient respondsToSelector:selGet] || ![gKeyboardClient respondsToSelector:selSet]) return NO;

    if ([gKeyboardClient respondsToSelector:selSetAuto]) {
        ((BOOL (*)(id, SEL, BOOL, unsigned long))[gKeyboardClient methodForSelector:selSetAuto])(gKeyboardClient, selSetAuto, NO, 1);
    }

    float current = ((float (*)(id, SEL, unsigned long))[gKeyboardClient methodForSelector:selGet])(gKeyboardClient, selGet, 1);
    float next = current + delta;
    if (next < 0.0f) next = 0.0f;
    if (next > 1.0f) next = 1.0f;
    ((void (*)(id, SEL, float, unsigned long))[gKeyboardClient methodForSelector:selSet])(gKeyboardClient, selSet, next, 1);
    return YES;
}

#pragma mark - Event Tap Callback

// Media keys whose key-down CleanKeys handled itself. Their key-up must be swallowed too; but a key-down
// we let through must keep its key-up, otherwise macOS thinks the key is stuck and keeps repeating it.
static NSMutableSet<NSNumber *> *gConsumedKeys;

CGEventRef cleanKeysEventCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        [gConsumedKeys removeAllObjects];
        if (gEventTap) CGEventTapEnable(gEventTap, true);
        return event;
    }

    if (type == (CGEventType)14) { // NX_SYSDEFINED
        NSEvent *nsEvent = [NSEvent eventWithCGEvent:event];
        if (nsEvent.subtype == 8) { // NX_SUBTYPE_AUX_CONTROL_BUTTONS
            if (!gConsumedKeys) gConsumedKeys = [NSMutableSet set];
            NSInteger data1 = [nsEvent data1];
            int keyCode = (data1 & 0xFFFF0000) >> 16;
            int keyFlags = data1 & 0x0000FFFF;
            int keyState = (keyFlags & 0xFF00) >> 8;
            BOOL isKeyDown = (keyState == 0x0A || keyState == 0x01);

            // Shift + Option fine step (1/4 tick = 1/64th step)
            BOOL fineStep = ((nsEvent.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagOption)) == (NSEventModifierFlagShift | NSEventModifierFlagOption));
            float volDelta = fineStep ? 0.015625f : 0.0625f;
            float brightDelta = fineStep ? kBrightnessStep / 4.0f : kBrightnessStep;
            float keybDelta = fineStep ? 0.025f : 0.10f;

            if (isKeyDown) {
                BOOL handled = NO;
                switch (keyCode) {
                    case NX_KEYTYPE_SOUND_UP:         handled = adjustVolume(volDelta); break;
                    case NX_KEYTYPE_SOUND_DOWN:       handled = adjustVolume(-volDelta); break;
                    case NX_KEYTYPE_MUTE:             handled = toggleMute(); break;
                    case NX_KEYTYPE_BRIGHTNESS_UP:    handled = adjustDisplayBrightness(brightDelta); break;
                    case NX_KEYTYPE_BRIGHTNESS_DOWN:  handled = adjustDisplayBrightness(-brightDelta); break;
                    case NX_KEYTYPE_ILLUMINATION_UP:  handled = adjustKeyboardBrightness(keybDelta); break;
                    case NX_KEYTYPE_ILLUMINATION_DOWN:handled = adjustKeyboardBrightness(-keybDelta); break;
                    default: break;
                }
                if (handled) {
                    [gConsumedKeys addObject:@(keyCode)];
                    return NULL;
                }
            } else if (keyState == 0x0B) { // Key release
                if ([gConsumedKeys containsObject:@(keyCode)]) {
                    [gConsumedKeys removeObject:@(keyCode)];
                    return NULL;
                }
            }
        }
    }
    return event;
}

#pragma mark - Application Delegate (Completely Headless & Non-Invasive)

#import "UpdateChecker.h"

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (strong, nonatomic) NSTimer *permissionTimer;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification {
    // 1. Single Instance Check: If already running, offer a frictionless Quit dialog
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleId) bundleId = @"com.monolab.cleankeys";

    NSArray<NSRunningApplication *> *instances = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleId];
    pid_t myPid = [[NSProcessInfo processInfo] processIdentifier];

    NSRunningApplication *existingInstance = nil;
    for (NSRunningApplication *app in instances) {
        if (app.processIdentifier != myPid) {
            existingInstance = app;
            break;
        }
    }

    if (existingInstance) {
        // A headless app has no menu, so this dialog is its only surface: it carries the update
        // and bug-report paths as well as keep-running / quit.
        NSString *current = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
        NSString *latest = [MonoLabUpdates latestKnownVersion];
        BOOL offerUpdate = [MonoLabUpdates updateAvailable] && latest.length > 0;

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"CleanKeys is Active";
        alert.informativeText = offerUpdate
            ? [NSString stringWithFormat:@"CleanKeys %@ is running silently in the background — %@ is available.\n\nKeep it running, update it, or quit.", current, latest]
            : @"CleanKeys is running silently in the background with zero menu bar clutter, keeping your screen clean.\n\nWould you like to keep it running or quit?";
        [alert addButtonWithTitle:@"Keep Running"];
        if (offerUpdate) [alert addButtonWithTitle:[NSString stringWithFormat:@"Update to %@...", latest]];
        [alert addButtonWithTitle:@"Report a Bug..."];
        [alert addButtonWithTitle:@"Quit CleanKeys"];
        alert.alertStyle = NSAlertStyleInformational;

        [NSApp activateIgnoringOtherApps:YES];
        NSInteger chosen = [alert runModal] - NSAlertFirstButtonReturn;
        NSInteger updateIndex = offerUpdate ? 1 : -1;
        NSInteger bugIndex = offerUpdate ? 2 : 1;
        NSInteger quitIndex = offerUpdate ? 3 : 2;

        if (chosen == quitIndex) {
            [existingInstance terminate];
            [self sendNotificationWithTitle:@"CleanKeys Stopped" message:@"CleanKeys has been quit. Normal macOS popups restored."];
        } else if (chosen == updateIndex) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://monolabapps.gumroad.com/l/cleankeys"]];
        } else if (chosen == bugIndex) {
            [MonoLabUpdates reportProblem];
        }
        [NSApp terminate:nil];
        return;
    }

    // 2. Start Headless Event Interceptor
    [self ensureAutoStart];
    [self checkAccessibilityPermissions];

    // 3. Detect how each display's brightness can be controlled, and keep that up to date
    CGDisplayRegisterReconfigurationCallback(displayConfigurationChanged, NULL);
    [CKDisplay refreshAll];

    // Update check: once a day, one notification per new version, silent when offline.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [MonoLabUpdates silentCheck];
    });
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [CKDisplay tearDownAll]; // removes software dimming (overlays / gamma)
}

- (void)checkAccessibilityPermissions {
    if (AXIsProcessTrusted()) {
        [self startEventTap];
    } else {
        // Every rebuild produces a new ad-hoc code signature, and macOS ties the Accessibility grant to
        // that signature: a fresh build is untrusted and, without this call, waits forever in silence
        // while the media keys fall back to macOS and its pop-ups. Ask macOS for the grant once per
        // launch so the user gets a visible prompt instead of an app that appears to do nothing.
        NSDictionary *options = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES };
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);

        // Continuous background polling so when the user toggles it in Settings, it starts immediately
        self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
            if (AXIsProcessTrusted()) {
                [timer invalidate];
                self.permissionTimer = nil;
                [self startEventTap];
            }
        }];
    }
}

- (void)startEventTap {
    if (gEventTap) return;

    CGEventMask mask = CGEventMaskBit(14); // NX_SYSDEFINED
    // The tap sits at the HID point (the earliest event layer), not at the session point, so CleanKeys
    // sees a media key before any other app's tap and its pop-up never fires. At the session point the
    // first tap in the chain wins, so other display tools can take the brightness keys first and draw
    // their own OSD over CleanKeys' silence (BetterDisplay 5 was doing exactly that, verified).
    gEventTap = CGEventTapCreate(
        kCGHIDEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        cleanKeysEventCallback,
        NULL
    );
    if (!gEventTap) { // never leave the app inert over a layer problem: the session point still silences macOS
        gEventTap = CGEventTapCreate(
            kCGSessionEventTap,
            kCGHeadInsertEventTap,
            kCGEventTapOptionDefault,
            mask,
            cleanKeysEventCallback,
            NULL
        );
    }

    if (gEventTap) {
        CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gEventTap, 0);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
        CGEventTapEnable(gEventTap, true);
        CFRelease(source);
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startEventTap];
        });
    }
}

- (void)sendNotificationWithTitle:(NSString *)title message:(NSString *)msg {
    NSString *script = [NSString stringWithFormat:@"display notification \"%@\" with title \"%@\"", msg, title];
    NSAppleScript *as = [[NSAppleScript alloc] initWithSource:script];
    [as executeAndReturnError:nil];
}

- (void)ensureAutoStart {
    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
    if (![defs boolForKey:@"hasConfiguredAutoStart"]) {
        [defs setBool:YES forKey:@"hasConfiguredAutoStart"];
        NSString *appPath = [[NSBundle mainBundle] bundlePath];
        if (appPath && [appPath hasPrefix:@"/Applications"]) {
            NSString *script = [NSString stringWithFormat:
                @"tell application \"System Events\"\n"
                @"  if not (exists (login item \"CleanKeys\")) then\n"
                @"    make login item at end with properties {path:\"%@\", hidden:false}\n"
                @"  end if\n"
                @"end tell", appPath];
            NSAppleScript *as = [[NSAppleScript alloc] initWithSource:script];
            [as executeAndReturnError:nil];
        }
    }
}

@end

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        NSMutableArray<NSString *> *monolabArgs = [NSMutableArray array];
        for (int i = 0; i < argc; i++) [monolabArgs addObject:@(argv[i])];
        [MonoLabUpdates configureWithAppKey:@"CleanKeys"
                                 productURL:@"https://monolabapps.gumroad.com/l/cleankeys"
                                       repo:@"cleankeys"
                                diagnostics:^NSString *{ return bugReportDiagnostics(); }];
        if ([MonoLabUpdates handleArguments:monolabArgs]) return 0;

        NSApplication *app = [NSApplication sharedApplication];
        for (int i = 1; i < argc; i++) {
            // CleanKeys --diagnose : print how each connected display's brightness is controlled, then exit
            if (strcmp(argv[i], "--diagnose") == 0) { printDiagnostics(); return 0; }
            // CleanKeys --demo-dim [overlay] : dim every display by 50% with software dimming for 5 seconds, then restore
            if (strcmp(argv[i], "--demo-dim") == 0) {
                [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
                gForceSoftware = (i + 1 < argc && strcmp(argv[i + 1], "overlay") == 0) ? 2 : 1;
                [CKDisplay refreshAll];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    uint32_t n = 0; CGDirectDisplayID ids[16]; CGGetOnlineDisplayList(16, ids, &n);
                    for (uint32_t k = 0; k < n; k++) for (int step = 0; step < 8; step++) adjustDisplayBrightnessOn(ids[k], -kBrightnessStep);
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [CKDisplay tearDownAll];
                    exit(0);
                });
                [app run];
                return 0;
            }
        }
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
