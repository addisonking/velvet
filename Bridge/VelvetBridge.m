// loaded into /usr/bin/perl (apple-signed) so MediaRemote hands us now playing info.
// stdout: one json object per line. stdin: "cmd <n>", "seek <seconds>", "refresh".
#import <Foundation/Foundation.h>
#include <dlfcn.h>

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

static NSString *lastArtKey;
static BOOL pending;

static void emit(NSDictionary *obj) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static id jsonSafe(id v) {
    if ([v isKindOfClass:NSString.class] || [v isKindOfClass:NSNumber.class]) return v;
    if ([v isKindOfClass:NSDate.class]) return @([(NSDate *)v timeIntervalSince1970]);
    return nil;
}

static void refresh(void) {
    MRGetInfo(dispatch_get_main_queue(), ^(CFDictionaryRef ref) {
        NSDictionary *info = (__bridge NSDictionary *)ref;
        MRGetIsPlaying(dispatch_get_main_queue(), ^(Boolean playing) {
            MRGetClient(dispatch_get_main_queue(), ^(id client) {
                NSMutableDictionary *out = [NSMutableDictionary dictionary];
                if (info.count == 0) {
                    lastArtKey = nil;
                    emit(@{@"type": @"empty"});
                    return;
                }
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
                if (art.length) {
                    NSString *ident = info[@"kMRMediaRemoteNowPlayingInfoArtworkIdentifier"];
                    NSString *key = [NSString stringWithFormat:@"%@|%@|%@|%lu", ident ?: @"", info[@"kMRMediaRemoteNowPlayingInfoTitle"] ?: @"", info[@"kMRMediaRemoteNowPlayingInfoArtist"] ?: @"", (unsigned long)art.length];
                    if (![key isEqualToString:lastArtKey]) {
                        lastArtKey = key;
                        out[@"ArtworkData"] = [art base64EncodedStringWithOptions:0];
                    }
                }
                if (!MRSupportedCommands || !MRLocalOrigin) { emit(out); return; }
                MRSupportedCommands(MRLocalOrigin(), dispatch_get_main_queue(), ^(CFArrayRef arr) {
                    NSMutableArray *cmds = [NSMutableArray array];
                    for (id c in (__bridge NSArray *)arr) {
                        if (!MRCommandInfoGetEnabled || MRCommandInfoGetEnabled(c)) [cmds addObject:@(MRCommandInfoGetCommand(c))];
                    }
                    out[@"commands"] = cmds;
                    emit(out);
                });
            });
        });
    });
}

static void schedule(void) {
    if (pending) return;
    pending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        pending = NO;
        refresh();
    });
}

static void handle(NSString *line) {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    NSString *cmd = parts.firstObject;
    if ([cmd isEqualToString:@"cmd"] && parts.count > 1) {
        MRSendCommand([parts[1] intValue], NULL);
    } else if ([cmd isEqualToString:@"seek"] && parts.count > 1) {
        MRSetElapsed([parts[1] doubleValue]);
    } else if ([cmd isEqualToString:@"refresh"]) {
        lastArtKey = nil;
    }
    schedule();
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

    setvbuf(stdout, NULL, _IOFBF, 1 << 20);
    MRRegister(dispatch_get_main_queue());

    NSArray *names = @[
        @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
        @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
        @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
        @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
        @"kMRMediaRemoteNowPlayingPlaybackQueueChangedNotification",
        @"kMRMediaRemoteSupportedCommandsDidChangeNotification",
    ];
    for (NSString *name in names) {
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) { schedule(); }];
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char buf[512];
        while (fgets(buf, sizeof buf, stdin)) {
            NSString *line = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            dispatch_async(dispatch_get_main_queue(), ^{ handle(line); });
        }
        exit(0); // parent went away
    });

    // safety net in case a notification gets dropped
    [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) { schedule(); }];
    refresh();
    [[NSRunLoop mainRunLoop] run];
}
