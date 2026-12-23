// edid_override.m - Inject a custom EDID to unlock high refresh rates on Apple Silicon Macs
// Build: clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit -framework AppKit -o edid_override edid_override.m
//
// Run with --help for usage
//
@import Foundation;
@import CoreGraphics;
@import AppKit;
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

typedef CFTypeRef IOAVServiceRef;
typedef IOAVServiceRef (*CreateFunc)(CFAllocatorRef, io_service_t);
typedef IOReturn (*SetVEDIDFunc)(IOAVServiceRef, uint32_t, CFDataRef);
typedef IOReturn (*CopyEDIDFunc)(IOAVServiceRef, CFDataRef *);

static void *g_iokit = NULL;
static NSString *g_edidPath = nil; // Explicit EDID file, nil to use the installed ones
static NSMutableDictionary *g_attempts = nil;    // Monitor ID -> injections since the EDID was last seen active
static NSMutableDictionary *g_pausedUntil = nil; // Monitor ID -> date until which injection is paused

static NSString *launchAgentPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/com.edid-override.plist"];
}

static NSString *installDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".config/edid-override"];
}

static NSString *installedBinaryPath(void) {
    return [installDir() stringByAppendingPathComponent:@"edid_override"];
}

static NSString *installedEDIDPath(NSString *monitorID) {
    NSString *fileName = [monitorID stringByAppendingPathExtension:@"bin"];
    return [[installDir() stringByAppendingPathComponent:@"edids"] stringByAppendingPathComponent:fileName];
}

static NSString *currentExecutablePath(void) {
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    if (size == 0) {
        return nil;
    }

    char *buffer = malloc(size);
    if (!buffer) {
        return nil;
    }

    NSString *result = nil;
    if (_NSGetExecutablePath(buffer, &size) == 0) {
        result = [[[NSFileManager defaultManager] stringWithFileSystemRepresentation:buffer length:strlen(buffer)] stringByResolvingSymlinksInPath];
    }
    free(buffer);
    return result;
}

static BOOL isInstalledBinaryInvocation(void) {
    NSString *exePath = currentExecutablePath();
    if (!exePath) {
        return NO;
    }
    return [exePath isEqualToString:[installedBinaryPath() stringByResolvingSymlinksInPath]];
}

static NSString *launchAgentPlistContent(void) {
    return [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "    <key>Label</key>\n"
        "    <string>com.edid-override</string>\n"
        "    <key>ProgramArguments</key>\n"
        "    <array>\n"
        "        <string>%@</string>\n"
        "        <string>--daemon</string>\n"
        "    </array>\n"
        "    <key>RunAtLoad</key>\n"
        "    <true/>\n"
        "    <key>KeepAlive</key>\n"
        "    <true/>\n"
        "    <key>StandardOutPath</key>\n"
        "    <string>/tmp/edid-override.log</string>\n"
        "    <key>StandardErrorPath</key>\n"
        "    <string>/tmp/edid-override.log</string>\n"
        "</dict>\n"
        "</plist>\n", installedBinaryPath()];
}

static int ensureLaunchAgentEnabled(void) {
    NSString *binaryPath = installedBinaryPath();
    NSString *plistPath = launchAgentPath();
    NSString *plistContent = launchAgentPlistContent();
    NSFileManager *fm = [NSFileManager defaultManager];

    if (![fm fileExistsAtPath:binaryPath]) {
        fprintf(stderr, "edid_override not found at %s\n", binaryPath.UTF8String);
        fprintf(stderr, "Run install.sh first to compile and install.\n");
        return 1;
    }

    NSString *existing = [NSString stringWithContentsOfFile:plistPath encoding:NSUTF8StringEncoding error:nil];
    if (![existing isEqualToString:plistContent]) {
        NSString *launchAgentsDir = [plistPath stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:launchAgentsDir
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];

        NSError *writeError = nil;
        [plistContent writeToFile:plistPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
        if (writeError) {
            fprintf(stderr, "Failed to write LaunchAgent: %s\n", writeError.localizedDescription.UTF8String);
            return 1;
        }
    }

    if (system("launchctl list com.edid-override >/dev/null 2>&1") != 0) {
        NSString *loadCmd = [NSString stringWithFormat:@"launchctl load '%@'", plistPath];
        if (system(loadCmd.UTF8String) != 0) {
            fprintf(stderr, "Failed to load LaunchAgent.\n");
            return 1;
        }
        printf("LaunchAgent installed and loaded.\n");
        printf("EDID override daemon will start automatically.\n");
    }

    return 0;
}

// Returns the byte that makes the sum of all bytes 0, so it is 0 for data that includes its checksum
static uint8_t checksum(const uint8_t *bytes, int count) {
    uint8_t sum = 0;
    for (int i = 0; i < count; i++) {
        sum += bytes[i];
    }
    return -sum;
}

// Returns nil if the file can't be read or is not an intact EDID
static NSData *readEDIDFile(NSString *path) {
    static const uint8_t header[8] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    NSData *edid = [NSData dataWithContentsOfFile:path];
    if (edid.length == 0 || edid.length % 128 != 0) {
        return nil;
    }
    const uint8_t *bytes = edid.bytes;
    if (memcmp(bytes, header, sizeof(header)) != 0) {
        return nil;
    }
    for (NSUInteger offset = 0; offset < edid.length; offset += 128) {
        if (checksum(bytes + offset, 128) != 0) {
            return nil;
        }
    }
    return edid;
}

// EDID bytes 8-11 hold the manufacturer and product code, e.g. "10AC0843" for a Dell U4025QW
static NSString *monitorIDFromEDID(NSData *edid) {
    if (edid.length < 12) {
        return nil;
    }
    const uint8_t *bytes = edid.bytes;
    return [NSString stringWithFormat:@"%02X%02X%02X%02X", bytes[8], bytes[9], bytes[10], bytes[11]];
}

// Returns the EDID to apply to a monitor, or nil if there is none for it
static NSData *edidForMonitor(NSString *monitorID) {
    if (!monitorID) {
        return nil;
    }
    NSString *path = g_edidPath ? g_edidPath : installedEDIDPath(monitorID);
    NSData *edid = readEDIDFile(path);
    // Never apply an EDID made for another model
    if (![monitorIDFromEDID(edid) isEqualToString:monitorID]) {
        return nil;
    }
    return edid;
}

static CFArrayRef copyExternalAVServices(void) {
    CreateFunc pCreate = dlsym(g_iokit, "IOAVServiceCreateWithService");
    CFMutableArrayRef services = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    io_iterator_t iter;
    IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter);
    io_service_t s;
    while ((s = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFMutableDictionaryRef props = NULL;
        IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0);
        if (props) {
            CFStringRef loc = CFDictionaryGetValue(props, CFSTR("Location"));
            if (loc && CFStringCompare(loc, CFSTR("External"), 0) == kCFCompareEqualTo) {
                IOAVServiceRef avSvc = pCreate(kCFAllocatorDefault, s);
                if (avSvc) {
                    CFArrayAppendValue(services, avSvc);
                    CFRelease(avSvc);
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(iter);
    return services;
}

static NSData *currentEDID(IOAVServiceRef avSvc) {
    CopyEDIDFunc copyEDID = dlsym(g_iokit, "IOAVServiceCopyEDID");
    CFDataRef edid = NULL;
    copyEDID(avSvc, &edid);
    if (!edid) {
        return nil;
    }
    return (__bridge NSData *)CFAutorelease(edid);
}

static int injectEDID(IOAVServiceRef avSvc, NSData *edid) {
    SetVEDIDFunc setVEDID = dlsym(g_iokit, "IOAVServiceSetVirtualEDIDMode");

    // Reset any existing override first
    setVEDID(avSvc, 0, NULL);
    usleep(500000);

    // Inject
    CFDataRef edidCF = CFDataCreate(kCFAllocatorDefault, edid.bytes, edid.length);
    IOReturn r = setVEDID(avSvc, 1, edidCF);
    CFRelease(edidCF);
    if (r != 0) {
        fprintf(stderr, "Injection failed: 0x%x\n", r);
        return 1;
    }
    printf("EDID injected successfully.\n");

    // Verify
    if ([currentEDID(avSvc) isEqualToData:edid]) {
        printf("Verified: EDID matches.\n");
    } else {
        printf("Warning: EDID readback doesn't match.\n");
    }
    return 0;
}

static BOOL isPaused(NSString *monitorID) {
    return [g_pausedUntil[monitorID] timeIntervalSinceNow] > 0;
}

static void clearAttempts(NSString *monitorID) {
    [g_attempts removeObjectForKey:monitorID];
    [g_pausedUntil removeObjectForKey:monitorID];
}

// A display that never takes its EDID would flicker on every attempt, so pause after 3 in a row
static BOOL mayAttempt(NSString *monitorID) {
    if (isPaused(monitorID)) {
        return NO;
    }
    int attempts = [g_attempts[monitorID] intValue];
    if (attempts == 3) {
        printf("Monitor %s: EDID not accepted after 3 attempts, pausing for 10 minutes.\n", monitorID.UTF8String);
        g_pausedUntil[monitorID] = [NSDate dateWithTimeIntervalSinceNow:600];
        [g_attempts removeObjectForKey:monitorID];
        return NO;
    }
    g_attempts[monitorID] = @(attempts + 1);
    return YES;
}

// Applies the matching EDID to every external display that has one
static int applyOverrides(void) {
    if (g_edidPath && !readEDIDFile(g_edidPath)) {
        fprintf(stderr, "Not a valid EDID file: %s\n", g_edidPath.UTF8String);
        return 1;
    }

    int matched = 0;
    int failed = 0;
    CFArrayRef services = copyExternalAVServices();
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        IOAVServiceRef avSvc = CFArrayGetValueAtIndex(services, i);
        NSData *current = currentEDID(avSvc);
        NSString *monitorID = monitorIDFromEDID(current);
        if (!monitorID) {
            fprintf(stderr, "Cannot read EDID of external display %ld, skipping.\n", (long)i);
            continue;
        }

        NSData *edid = edidForMonitor(monitorID);
        if (!edid) {
            printf("Monitor %s: no EDID for this model, skipping.\n", monitorID.UTF8String);
            continue;
        }

        matched++;
        if ([current isEqualToData:edid]) {
            printf("Monitor %s: EDID already active, skipping.\n", monitorID.UTF8String);
            clearAttempts(monitorID);
            continue;
        }
        if (!mayAttempt(monitorID)) {
            continue;
        }
        printf("Monitor %s: injecting %lu byte EDID...\n", monitorID.UTF8String, (unsigned long)edid.length);
        if (injectEDID(avSvc, edid) != 0) {
            failed = 1;
        }
    }
    CFRelease(services);

    if (matched == 0) {
        fprintf(stderr, "No connected display matches.\n");
        // Fine for installed EDIDs: their monitors may be connected later
        return g_edidPath ? 1 : 0;
    }
    return failed;
}

// Silent check for the daemon's timer, so it only logs when there is something to do
static BOOL isOverrideMissing(void) {
    BOOL missing = NO;
    CFArrayRef services = copyExternalAVServices();
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *current = currentEDID(CFArrayGetValueAtIndex(services, i));
        NSString *monitorID = monitorIDFromEDID(current);
        NSData *edid = edidForMonitor(monitorID);
        if (!edid) {
            continue;
        }
        if ([current isEqualToData:edid]) {
            clearAttempts(monitorID);
        } else if (!isPaused(monitorID)) {
            missing = YES;
        }
    }
    CFRelease(services);
    return missing;
}

static int doReset(void) {
    // Stop the daemon first so it doesn't re-inject the EDID
    NSString *plistPath = launchAgentPath();
    int stopped = 0;
    if ([[NSFileManager defaultManager] fileExistsAtPath:plistPath]) {
        printf("Stopping EDID override daemon...\n");
        NSString *cmd = [NSString stringWithFormat:@"launchctl unload '%@' 2>/dev/null", plistPath];
        system(cmd.UTF8String);
        stopped = 1;
        usleep(500000);
    }

    CFArrayRef services = copyExternalAVServices();
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    // Clear every display: an override applied from a file has no installed EDID to match
    SetVEDIDFunc setVEDID = dlsym(g_iokit, "IOAVServiceSetVirtualEDIDMode");
    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        IOReturn r = setVEDID(CFArrayGetValueAtIndex(services, i), 0, NULL);
        if (r != 0) {
            fprintf(stderr, "Reset failed: 0x%x\n", r);
            failed = 1;
        }
    }
    CFRelease(services);
    if (failed) {
        return 1;
    }

    printf("Virtual EDID override cleared.\n");
    if (stopped) {
        printf("To re-enable, run: %s/edid_override\n", installDir().UTF8String);
    }
    return 0;
}

static int doEnable(void) {
    if (ensureLaunchAgentEnabled() != 0) {
        return 1;
    }
    return applyOverrides();
}

// Finds an 18-byte descriptor in the EDID by tag, or returns NULL
static const uint8_t *descriptorFromEDID(NSData *edid, uint8_t tag) {
    const uint8_t *bytes = edid.bytes;
    for (int offset = 54; offset <= 108; offset += 18) {
        const uint8_t *field = bytes + offset;
        if (field[0] == 0 && field[1] == 0 && field[2] == 0 && field[3] == tag) {
            return field;
        }
    }
    return NULL;
}

// Reads a text field from the EDID: tag 0xFC is the monitor name, 0xFF the serial number
static NSString *textFromEDID(NSData *edid, uint8_t tag) {
    const uint8_t *field = descriptorFromEDID(edid, tag);
    if (!field) {
        return @"unknown";
    }

    // Up to 13 characters, ended by a newline if shorter
    char text[14] = {0};
    for (int i = 0; i < 13 && field[5 + i] != '\n'; i++) {
        text[i] = field[5 + i];
    }
    NSString *result = [NSString stringWithCString:text encoding:NSUTF8StringEncoding];
    if (!result) {
        result = [NSString stringWithCString:text encoding:NSISOLatin1StringEncoding];
    }
    return [result stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

// Decodes the 3-letter manufacturer code, e.g. "DEL" for Dell
static NSString *manufacturerFromEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    int code = bytes[8] << 8 | bytes[9];
    char first = '@' + (code >> 10 & 31);
    char second = '@' + (code >> 5 & 31);
    char third = '@' + (code & 31);
    return [NSString stringWithFormat:@"%c%c%c", first, second, third];
}

static NSString *buildDateFromEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    int week = bytes[16];
    int year = 1990 + bytes[17];
    if (week >= 1 && week <= 54) {
        return [NSString stringWithFormat:@"week %d, %d", week, year];
    }
    return [NSString stringWithFormat:@"%d", year];
}

// Returns the active display this EDID belongs to, or kCGNullDirectDisplay
static CGDirectDisplayID displayForEDID(NSData *edid) {
    const uint8_t *bytes = edid.bytes;
    uint32_t vendor = bytes[8] << 8 | bytes[9];
    uint32_t model = bytes[10] | bytes[11] << 8;
    uint32_t serial = bytes[12] | bytes[13] << 8 | bytes[14] << 16 | (uint32_t)bytes[15] << 24;

    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    CGGetActiveDisplayList(16, displays, &count);
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        if (CGDisplayVendorNumber(d) == vendor && CGDisplayModelNumber(d) == model && CGDisplaySerialNumber(d) == serial) {
            return d;
        }
    }
    return kCGNullDirectDisplay;
}

static void printDisplayMode(CGDirectDisplayID display) {
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
    if (!current) {
        printf("  Current mode:   unknown\n");
        return;
    }
    size_t width = CGDisplayModeGetWidth(current);
    size_t height = CGDisplayModeGetHeight(current);
    size_t pixelWidth = CGDisplayModeGetPixelWidth(current);
    printf("  Current mode:   %zux%zu%s @ %.0f Hz\n", width, height,
           pixelWidth > width ? " HiDPI" : "", CGDisplayModeGetRefreshRate(current));
    CGDisplayModeRelease(current);

    // HiDPI modes are only listed with this option
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options);
    if (!modes) {
        return;
    }
    NSMutableSet *rates = [NSMutableSet set];
    for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (CGDisplayModeGetWidth(mode) == width && CGDisplayModeGetHeight(mode) == height &&
            CGDisplayModeGetPixelWidth(mode) == pixelWidth) {
            [rates addObject:@(lround(CGDisplayModeGetRefreshRate(mode)))];
        }
    }
    CFRelease(modes);
    NSArray *sorted = [rates.allObjects sortedArrayUsingSelector:@selector(compare:)];
    printf("  Rates offered:  %s Hz at this size\n", [sorted componentsJoinedByString:@", "].UTF8String);
}

static int doStatus(void) {
    CFArrayRef services = copyExternalAVServices();
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *current = currentEDID(CFArrayGetValueAtIndex(services, i));
        if (current.length < 128) {
            fprintf(stderr, "External display %ld: cannot read EDID\n", (long)i + 1);
            failed = 1;
            continue;
        }

        NSString *monitorID = monitorIDFromEDID(current);
        NSData *installed = edidForMonitor(monitorID);
        const char *status = "none installed for this monitor";
        if (installed && [current isEqualToData:installed]) {
            status = "ACTIVE";
        } else if (installed) {
            status = "installed but not active";
        }

        printf("External display %ld: %s\n", (long)i + 1, textFromEDID(current, 0xFC).UTF8String);
        printf("  Monitor ID:     %s\n", monitorID.UTF8String);
        printf("  Manufacturer:   %s\n", manufacturerFromEDID(current).UTF8String);
        printf("  Serial number:  %s\n", textFromEDID(current, 0xFF).UTF8String);
        printf("  Built:          %s\n", buildDateFromEDID(current).UTF8String);
        CGDirectDisplayID display = displayForEDID(current);
        if (display != kCGNullDirectDisplay) {
            printDisplayMode(display);
        }
        printf("  EDID size:      %lu bytes\n", (unsigned long)current.length);
        printf("  Custom EDID:    %s\n", status);
        if (installed) {
            printf("  Custom file:    %s\n", installedEDIDPath(monitorID).UTF8String);
        }
    }
    CFRelease(services);
    return failed;
}

// Saves the EDID of every external display to edids/private/ next to this program
static int doDump(void) {
    CFArrayRef services = copyExternalAVServices();
    if (CFArrayGetCount(services) == 0) {
        fprintf(stderr, "No external display found.\n");
        CFRelease(services);
        return 1;
    }

    NSString *dir = [[currentExecutablePath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"edids/private"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    int failed = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        NSData *edid = currentEDID(CFArrayGetValueAtIndex(services, i));
        if (edid.length < 128) {
            fprintf(stderr, "External display %ld: cannot read EDID\n", (long)i + 1);
            failed = 1;
            continue;
        }

        NSString *name = textFromEDID(edid, 0xFC);
        if ([edid isEqualToData:edidForMonitor(monitorIDFromEDID(edid))]) {
            fprintf(stderr, "%s: custom EDID is active, run --reset first to dump the factory one\n", name.UTF8String);
            failed = 1;
            continue;
        }

        NSString *lowercase = name.lowercaseString;
        NSString *slug = [lowercase stringByReplacingOccurrencesOfString:@"[^\\p{L}\\p{N}]+"
                                                              withString:@"-"
                                                                 options:NSRegularExpressionSearch
                                                                   range:NSMakeRange(0, lowercase.length)];
        NSString *path = [NSString stringWithFormat:@"%@/%@-edid-dump.bin", dir, slug];
        NSError *error = nil;
        if ([edid writeToFile:path options:NSDataWritingWithoutOverwriting error:&error]) {
            printf("%s: saved %s\n", name.UTF8String, path.UTF8String);
        } else {
            fprintf(stderr, "%s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
            failed = 1;
        }
    }
    CFRelease(services);
    return failed;
}

static int doPrintID(NSString *path) {
    NSData *edid = readEDIDFile(path);
    if (!edid) {
        fprintf(stderr, "Not a valid EDID file: %s\n", path.UTF8String);
        return 1;
    }
    printf("%s\n", monitorIDFromEDID(edid).UTF8String);
    return 0;
}

// Reads a display limit of this Mac, or returns INFINITY if macOS doesn't report it
static double macPixelLimit(CFStringRef name) {
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    CFTypeRef value = IORegistryEntrySearchCFProperty(root, kIOServicePlane, name, kCFAllocatorDefault, kIORegistryIterateRecursively);
    IOObjectRelease(root);
    if (!value) {
        return INFINITY;
    }
    double limit = [(__bridge NSNumber *)value doubleValue];
    CFRelease(value);
    return limit;
}

// Returns the highest refresh rate the monitor reports, or INFINITY if it doesn't
static double monitorMaxRefreshRate(NSData *edid) {
    const uint8_t *range = descriptorFromEDID(edid, 0xFD);
    if (!range) {
        return INFINITY;
    }
    return range[6] + (range[4] & 2 ? 255 : 0);
}

static void putUInt16(uint8_t *out, int value) {
    out[0] = value & 0xFF;
    out[1] = value >> 8;
}

// Writes a 20-byte DisplayID Type I timing with standard CVT reduced blanking, and returns its pixel clock in Hz
static double writeTiming(uint8_t *out, int width, int height, double hz) {
    // CVT-RB: 160 pixels of horizontal blanking, and at least 460 us of vertical blanking
    int hBlank = 160;
    double lineTime = (1e6 / hz - 460) / height;
    int vBlank = MAX((int)(460 / lineTime) + 1, 19);
    double clockMHz = (width + hBlank) * (double)(height + vBlank) * hz / 1e6;
    int clock = (int)(clockMHz * 4) * 25; // Units of 10 kHz, in steps of 0.25 MHz

    // The position in this table is the DisplayID aspect ratio code, 8 means undefined
    static const int ratios[8][2] = {{1, 1}, {5, 4}, {4, 3}, {15, 9}, {16, 9}, {16, 10}, {64, 27}, {256, 135}};
    int ratio = 0;
    while (ratio < 8 && width * ratios[ratio][1] != height * ratios[ratio][0]) {
        ratio++;
    }

    // All values are stored minus 1
    putUInt16(out, (clock - 1) & 0xFFFF);
    out[2] = (clock - 1) >> 16;
    out[3] = ratio;
    putUInt16(out + 4, width - 1);
    putUInt16(out + 6, hBlank - 1);
    putUInt16(out + 8, (48 - 1) | 0x8000); // Horizontal front porch, positive sync
    putUInt16(out + 10, 32 - 1);           // Horizontal sync width
    putUInt16(out + 12, height - 1);
    putUInt16(out + 14, vBlank - 1);
    putUInt16(out + 16, 3 - 1);            // Vertical front porch, negative sync
    putUInt16(out + 18, 10 - 1);           // Vertical sync width
    return clock * 1e4;
}

// Creates a copy of an EDID file with extra modes, by adding one DisplayID extension block
static int doAddModes(NSString *path, int modeCount, const char *modes[]) {
    NSData *edid = readEDIDFile(path);
    if (!edid) {
        fprintf(stderr, "Not a valid EDID file: %s\n", path.UTF8String);
        return 1;
    }
    const uint8_t *original = edid.bytes;
    if (edid.length != 128 * (1 + original[126])) {
        fprintf(stderr, "Unsupported EDID: it declares %d extension blocks but has %lu\n",
                original[126], (unsigned long)edid.length / 128 - 1);
        return 1;
    }
    if (modeCount > 5) {
        fprintf(stderr, "At most 5 modes fit in one block.\n");
        return 1;
    }

    // DisplayID 1.2 block holding one list of Type I timings
    int timingBytes = 20 * modeCount;
    int sectionBytes = 3 + timingBytes;
    uint8_t block[128] = {0x70, 0x12, sectionBytes, 0x03, 0x00, 0x03, 0x01, timingBytes};
    NSMutableString *suffix = [NSMutableString string];
    for (int i = 0; i < modeCount; i++) {
        int width, height;
        double hz;
        char extra;
        if (sscanf(modes[i], "%dx%d@%lf%c", &width, &height, &hz, &extra) != 3 ||
            width < 640 || width > 16384 || height < 480 || height > 16384 || !(hz >= 20 && hz <= 500)) {
            fprintf(stderr, "Invalid mode: %s (expected WIDTHxHEIGHT@HZ, like 5120x2160@110)\n", modes[i]);
            return 1;
        }

        double clock = writeTiming(block + 8 + 20 * i, width, height, hz);
        [suffix appendFormat:@"-%.0fhz", hz];
        printf("%s: pixel clock %.2f MHz\n", modes[i], clock / 1e6);
        if (clock > macPixelLimit(CFSTR("MaxTotalPixelRate")) ||
            width * (double)height * hz > macPixelLimit(CFSTR("MaxActivePixelRate"))) {
            printf("  Warning: over the limit of this Mac, macOS will probably not offer it\n");
        }
        if (hz > monitorMaxRefreshRate(edid)) {
            printf("  Warning: the monitor reports a maximum of %.0f Hz, it may show a black screen\n", monitorMaxRefreshRate(edid));
        }
    }
    block[5 + sectionBytes] = checksum(block + 1, 4 + sectionBytes);
    block[127] = checksum(block, 127);

    NSMutableData *custom = [NSMutableData dataWithData:edid];
    uint8_t *bytes = custom.mutableBytes;
    bytes[126]++;
    bytes[127] = checksum(bytes, 127);
    [custom appendBytes:block length:sizeof(block)];

    NSString *output = [NSString stringWithFormat:@"%@%@.bin", path.stringByDeletingPathExtension, suffix];
    NSError *error = nil;
    if (![custom writeToFile:output options:NSDataWritingWithoutOverwriting error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    printf("Created %s\n", output.UTF8String);
    printf("Install it with: ./install.sh %s '%s'\n", monitorIDFromEDID(edid).UTF8String, output.UTF8String);
    return 0;
}

// Callback for display reconfiguration events (wake, plug, etc.)
static void displayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *context) {
    // Try re-injection on any meaningful display change
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return; // Wait for the end of reconfiguration
    }

    // Stagger retries: try at 1s, 3s, and 5s after the event
    // The display may not be ready immediately, especially in clamshell mode
    int delays[] = {1, 3, 5};
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}

// Objective-C helper for NSWorkspace wake notifications
@interface WakeObserver : NSObject
@end

@implementation WakeObserver
- (void)onWake:(NSNotification *)note {
    printf("[%s] System wake detected, re-injecting EDID...\n",
           [NSDate.now descriptionWithLocale:nil].UTF8String);
    // Stagger retries after wake — display may take a moment to be ready
    int delays[] = {1, 3, 5, 8};
    for (int i = 0; i < 4; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}

- (void)onDisplayWake:(NSNotification *)note {
    printf("[%s] Screens wake detected, re-injecting EDID...\n",
           [NSDate.now descriptionWithLocale:nil].UTF8String);
    int delays[] = {1, 3, 5};
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverrides();
        });
    }
}
@end

static int doDaemon(void) {
    // Write each line to the log file right away
    setvbuf(stdout, NULL, _IOLBF, 0);
    printf("Starting EDID override daemon...\n");

    // Initial injection
    applyOverrides();

    // Register for display change notifications
    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, NULL);

    // Register for system wake notifications (works in clamshell mode)
    WakeObserver *observer = [[WakeObserver alloc] init];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:observer
        selector:@selector(onWake:)
        name:NSWorkspaceDidWakeNotification
        object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:observer
        selector:@selector(onDisplayWake:)
        name:NSWorkspaceScreensDidWakeNotification
        object:nil];

    printf("Watching for display changes and system wake...\n");

    // Safety net: check every 5 seconds
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            if (isOverrideMissing()) {
                printf("[%s] EDID mismatch detected, re-injecting...\n",
                       [NSDate.now descriptionWithLocale:nil].UTF8String);
                applyOverrides();
            }
        }
    });
    dispatch_resume(timer);

    // Run the main loop forever
    [[NSRunLoop mainRunLoop] run];
    return 0;
}

static void printUsage(FILE *out) {
    fprintf(out,
        "Usage: edid_override [COMMAND]\n"
        "\n"
        "  (no command)              Apply the installed EDIDs, and start the daemon if installed\n"
        "  FILE                      Apply an EDID file once, to the monitor model it was made for\n"
        "  --status                  Show ID, name, mode and EDID status of each external display\n"
        "  --dump                    Save the EDID of each external display to edids/private/\n"
        "  --add-modes FILE MODE...  Create a custom EDID from FILE with extra modes, like 5120x2160@110\n"
        "  --id FILE                 Print the monitor ID of an EDID file\n"
        "  --enable                  Start the daemon and apply the installed EDIDs\n"
        "  --reset                   Stop the daemon and clear the override on all external displays\n"
        "  --daemon                  Keep running, and re-apply on display wake or reconnect\n"
        "  --help                    Show this help\n"
        "\n"
        "Installed EDIDs are looked up by monitor ID: ~/.config/edid-override/edids/<MONITOR_ID>.bin\n");
}

static NSString *pathFromArgument(const char *argument) {
    return [[NSString stringWithUTF8String:argument] stringByExpandingTildeInPath];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        g_attempts = [NSMutableDictionary dictionary];
        g_pausedUntil = [NSMutableDictionary dictionary];

        if (argc > 1) {
            if (strcmp(argv[1], "--help") == 0) {
                printUsage(stdout);
                return 0;
            }
            if (strcmp(argv[1], "--reset") == 0) return doReset();
            if (strcmp(argv[1], "--enable") == 0) return doEnable();
            if (strcmp(argv[1], "--status") == 0) return doStatus();
            if (strcmp(argv[1], "--dump") == 0) return doDump();
            if (strcmp(argv[1], "--id") == 0 && argc == 3) return doPrintID(pathFromArgument(argv[2]));
            if (strcmp(argv[1], "--add-modes") == 0 && argc > 3) {
                return doAddModes(pathFromArgument(argv[2]), argc - 3, argv + 3);
            }
            if (strcmp(argv[1], "--daemon") == 0) {
                if (argc > 2) {
                    g_edidPath = pathFromArgument(argv[2]);
                }
                return doDaemon();
            }
            if (strncmp(argv[1], "--", 2) == 0) {
                fprintf(stderr, "Unknown command or missing argument: %s\n\n", argv[1]);
                printUsage(stderr);
                return 1;
            }
            g_edidPath = pathFromArgument(argv[1]);
            return applyOverrides();
        }

        if (isInstalledBinaryInvocation()) {
            return doEnable();
        }
        return applyOverrides();
    }
}
