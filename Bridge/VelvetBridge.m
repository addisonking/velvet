// loaded into /usr/bin/perl (apple-signed) so MediaRemote hands us now playing info.
// stdout: binary VLV1 frames ([magic:4][jsonLen:4][artLen:4][json][raw artwork])
//         or newline-delimited json when VELVET_BRIDGE_JSON=1.
// stdin: "cmd <n>", "seek <seconds>", "refresh".
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

static void (*MRGetInfo)(dispatch_queue_t, void (^)(CFDictionaryRef));
static void (*MRGetIsPlaying)(dispatch_queue_t, void (^)(Boolean));
static void (*MRGetClient)(dispatch_queue_t, void (^)(id));
static CFStringRef (*MRClientBundle)(id);
static CFStringRef (*MRClientParentBundle)(id);
static Boolean (*MRSendCommand)(int, CFDictionaryRef);
static void (*MRSetElapsed)(double);
static void (*MRRegister)(dispatch_queue_t);
static id (*MRLocalOrigin)(void);
static void (*MRSupportedCommands)(id, dispatch_queue_t, void (^)(CFArrayRef));
static int (*MRCommandInfoGetCommand)(id);
static Boolean (*MRCommandInfoGetEnabled)(id);

static dispatch_queue_t workQueue;
static dispatch_queue_t mrQueue;

static BOOL jsonMode = NO;
static BOOL inFlight = NO;
static uint64_t refreshGen = 0;
static BOOL pending = NO;
static BOOL pendingForce = NO;
static uint64_t timerGen = 0;
static uint64_t lastFinishNs = 0;

static uint64_t lastArtHash = 0;
static NSUInteger lastArtLen = 0;
static NSData *lastJson = nil;

static uint64_t hashArtwork(NSData *art) {
    const uint8_t *bytes = (const uint8_t *)art.bytes;
    NSUInteger len = art.length;
    uint64_t h = 14695981039346656037ULL ^ (uint64_t)len;
    if (len == 0 || !bytes) return h;

    // full 64-bit word hash (0.08ms per MB, zero sampling collisions)
    NSUInteger words = len / 8;
    for (NSUInteger i = 0; i < words; i++) {
        uint64_t w;
        memcpy(&w, bytes + i * 8, 8);
        h ^= w;
        h *= 1099511628211ULL;
    }
    for (NSUInteger i = words * 8; i < len; i++) {
        h ^= bytes[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void emitFrame(NSData *json, NSData *art) {
    if (!json) return;
    if (jsonMode) {
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
        fflush(stdout);
        return;
    }
    uint32_t hdr[3];
    hdr[0] = 0x31564C56u; // 'VLV1'
    hdr[1] = (uint32_t)json.length;
    hdr[2] = (uint32_t)art.length;
    fwrite(hdr, 1, sizeof(hdr), stdout);
    fwrite(json.bytes, 1, json.length, stdout);
    if (art.length > 0) {
        fwrite(art.bytes, 1, art.length, stdout);
    }
    fflush(stdout);
}

static id jsonSafe(id v) {
    if ([v isKindOfClass:NSString.class]) return v;
    if ([v isKindOfClass:NSNumber.class]) {
        double d = [(NSNumber *)v doubleValue];
        return isfinite(d) ? v : nil;
    }
    if ([v isKindOfClass:NSDate.class]) {
        double t = [(NSDate *)v timeIntervalSince1970];
        return isfinite(t) ? @(t) : nil;
    }
    return nil;
}

static void schedule(BOOL force);

static void refresh(BOOL force) {
    inFlight = YES;
    uint64_t gen = ++refreshGen;

    // watchdog so a dropped MediaRemote XPC completion can never permanently stall the bridge
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), workQueue, ^{
        if (inFlight && refreshGen == gen) {
            inFlight = NO;
            if (pending) {
                BOOL nextForce = pendingForce;
                pending = NO;
                pendingForce = NO;
                schedule(nextForce);
            }
        }
    });

    dispatch_group_t group = dispatch_group_create();
    __block NSDictionary *info = nil;
    __block Boolean playing = false;
    __block id client = nil;
    __block NSArray *supported = nil;

    dispatch_group_enter(group);
    MRGetInfo(mrQueue, ^(CFDictionaryRef ref) {
        if (ref) info = [(__bridge NSDictionary *)ref copy];
        dispatch_group_leave(group);
    });

    dispatch_group_enter(group);
    MRGetIsPlaying(mrQueue, ^(Boolean p) {
        playing = p;
        dispatch_group_leave(group);
    });

    dispatch_group_enter(group);
    MRGetClient(mrQueue, ^(id c) {
        client = c;
        dispatch_group_leave(group);
    });

    if (MRSupportedCommands && MRLocalOrigin) {
        dispatch_group_enter(group);
        MRSupportedCommands(MRLocalOrigin(), mrQueue, ^(CFArrayRef arr) {
            if (arr) supported = [(__bridge NSArray *)arr copy];
            dispatch_group_leave(group);
        });
    }

    dispatch_group_notify(group, workQueue, ^{
        if (refreshGen != gen) return;

        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        NSData *artToSend = nil;

        if (info.count == 0) {
            lastArtHash = 0;
            lastArtLen = 0;
            out[@"type"] = @"empty";
        } else {
            out[@"type"] = @"info";
            out[@"playing"] = @(playing);
            if (client) {
                NSString *bundle = (__bridge NSString *)MRClientBundle(client);
                NSString *parent = MRClientParentBundle ? (__bridge NSString *)MRClientParentBundle(client) : nil;
                if (bundle) out[@"bundle"] = bundle;
                if (parent) out[@"parent"] = parent;
            }
            for (NSString *key in info) {
                if ([key hasSuffix:@"ArtworkData"]) continue;
                NSString *name = [key stringByReplacingOccurrencesOfString:@"kMRMediaRemoteNowPlayingInfo" withString:@""];
                id v = jsonSafe(info[key]);
                if (v) out[name] = v;
            }
            NSData *art = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
            if (art.length > 0) {
                uint64_t h = hashArtwork(art);
                if (!force && art.length == lastArtLen && h == lastArtHash) {
                    out[@"ArtworkSame"] = @YES;
                } else {
                    lastArtLen = art.length;
                    lastArtHash = h;
                    if (jsonMode) {
                        out[@"ArtworkData"] = [art base64EncodedStringWithOptions:0];
                    } else {
                        artToSend = art;
                    }
                }
            }
            if (supported) {
                NSMutableArray *cmds = [NSMutableArray arrayWithCapacity:supported.count];
                for (id c in supported) {
                    if (!MRCommandInfoGetEnabled || MRCommandInfoGetEnabled(c)) {
                        [cmds addObject:@(MRCommandInfoGetCommand(c))];
                    }
                }
                out[@"commands"] = cmds;
            }
        }

        NSData *json = [NSJSONSerialization dataWithJSONObject:out options:NSJSONWritingSortedKeys error:nil];
        if (json && (force || artToSend != nil || !lastJson || ![json isEqualToData:lastJson])) {
            lastJson = json;
            emitFrame(json, artToSend);
        }

        inFlight = NO;
        lastFinishNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (pending) {
            BOOL nextForce = pendingForce;
            pending = NO;
            pendingForce = NO;
            schedule(nextForce);
        }
    });
}

// leading-edge dispatch: first notification runs immediately (0ms), burst follow-ups coalesce to 4ms
static void schedule(BOOL force) {
    if (inFlight) {
        pending = YES;
        if (force) pendingForce = YES;
        return;
    }
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t minGapNs = 4ULL * NSEC_PER_MSEC;
    if (force || lastFinishNs == 0 || (now - lastFinishNs) >= minGapNs) {
        timerGen++; // invalidate any queued coalesce timer
        refresh(force);
        return;
    }
    if (force) pendingForce = YES;
    uint64_t myTimer = ++timerGen;
    uint64_t delayNs = minGapNs - (now - lastFinishNs);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs), workQueue, ^{
        if (timerGen != myTimer || inFlight) return;
        BOOL f = pendingForce;
        pendingForce = NO;
        refresh(f);
    });
}

static void handle(NSString *line) {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    NSString *cmd = parts.firstObject;
    if ([cmd isEqualToString:@"cmd"] && parts.count > 1) {
        MRSendCommand([parts[1] intValue], NULL);
        schedule(YES);
    } else if ([cmd isEqualToString:@"seek"] && parts.count > 1) {
        MRSetElapsed([parts[1] doubleValue]);
        schedule(YES);
    } else if ([cmd isEqualToString:@"refresh"]) {
        lastArtHash = 0;
        lastArtLen = 0;
        lastJson = nil;
        schedule(YES);
    }
}

void velvet_main(void) {
    void *mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!mr) { fprintf(stderr, "no MediaRemote\n"); exit(1); }
    MRGetInfo = dlsym(mr, "MRMediaRemoteGetNowPlayingInfo");
    MRGetIsPlaying = dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    MRGetClient = dlsym(mr, "MRMediaRemoteGetNowPlayingClient");
    MRClientBundle = dlsym(mr, "MRNowPlayingClientGetBundleIdentifier");
    MRClientParentBundle = dlsym(mr, "MRNowPlayingClientGetParentAppBundleIdentifier");
    MRSendCommand = dlsym(mr, "MRMediaRemoteSendCommand");
    MRSetElapsed = dlsym(mr, "MRMediaRemoteSetElapsedTime");
    MRRegister = dlsym(mr, "MRMediaRemoteRegisterForNowPlayingNotifications");
    MRLocalOrigin = dlsym(mr, "MRMediaRemoteGetLocalOrigin");
    MRSupportedCommands = dlsym(mr, "MRMediaRemoteGetSupportedCommandsForOrigin");
    MRCommandInfoGetCommand = dlsym(mr, "MRMediaRemoteCommandInfoGetCommand");
    MRCommandInfoGetEnabled = dlsym(mr, "MRMediaRemoteCommandInfoGetEnabled");
    if (!MRCommandInfoGetCommand) MRSupportedCommands = NULL;
    if (!MRGetInfo || !MRGetIsPlaying || !MRGetClient || !MRSendCommand || !MRRegister) { fprintf(stderr, "missing symbols\n"); exit(1); }

    const char *jm = getenv("VELVET_BRIDGE_JSON");
    jsonMode = (jm && jm[0] == '1');

    workQueue = dispatch_queue_create("velvet.bridge.work", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    mrQueue = dispatch_queue_create("velvet.bridge.mr", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INTERACTIVE, 0));

    setvbuf(stdout, NULL, _IOFBF, 1 << 20);
    MRRegister(workQueue);

    const char *symNames[] = {
        "kMRMediaRemoteNowPlayingInfoDidChangeNotification",
        "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
        "kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
        "kMRMediaRemoteOriginNowPlayingApplicationDidChangeNotification",
        "kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
        "kMRMediaRemotePlayerNowPlayingInfoDidChangeNotification",
        "kMRMediaRemotePlayerIsPlayingDidChangeNotification",
        "kMRMediaRemoteSupportedCommandsDidChangeNotification",
        NULL
    };
    NSMutableSet *observed = [NSMutableSet set];
    for (int i = 0; symNames[i]; i++) {
        CFStringRef *sym = (CFStringRef *)dlsym(mr, symNames[i]);
        NSString *name = (sym && *sym) ? (__bridge NSString *)(*sym) : [NSString stringWithUTF8String:symNames[i]];
        if (!name || [observed containsObject:name]) continue;
        [observed addObject:name];
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            dispatch_async(workQueue, ^{ schedule(NO); });
        }];
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char buf[512];
        while (fgets(buf, sizeof buf, stdin)) {
            NSString *line = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            dispatch_async(workQueue, ^{ handle(line); });
        }
        exit(0); // parent went away
    });

    // safety net in case a notification gets dropped (suppressed if state is unchanged)
    dispatch_source_t safety = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, workQueue);
    dispatch_source_set_timer(safety, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(safety, ^{ schedule(NO); });
    dispatch_resume(safety);

    dispatch_async(workQueue, ^{ refresh(YES); });
    [[NSRunLoop mainRunLoop] run];
}
