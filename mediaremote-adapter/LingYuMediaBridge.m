//
//  LingYuMediaBridge.m
//  LingYu multi-client MediaRemote bridge loaded by /usr/bin/perl
//  Enables simultaneous tracking of all active macOS media clients,
//  music-app priority selection, automatic fallback on pause, and
//  targeted MRPlayerPath playback commands on macOS 15.4+ / 26.x.
//

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <unistd.h>

typedef void (*MRRegisterNotificationsFn)(dispatch_queue_t);
typedef void (*MRUnregisterNotificationsFn)(void);
typedef void (*MRGetClientsFn)(dispatch_queue_t, void (^)(CFArrayRef));
typedef void (*MRGetActiveClientFn)(dispatch_queue_t, void (^)(id));

static void *gMRHandle = NULL;
static MRRegisterNotificationsFn gRegisterNotifications = NULL;
static MRUnregisterNotificationsFn gUnregisterNotifications = NULL;
static MRGetClientsFn gGetClients = NULL;
static MRGetActiveClientFn gGetActiveClient = NULL;

static Class gMROriginClass = Nil;
static Class gMRPlayerPathClass = Nil;
static Class gMRNowPlayingRequestClass = Nil;

static NSString *gOptPlaybackPositionKey = nil;
static NSString *gOptShuffleModeKey = nil;
static NSString *gOptRepeatModeKey = nil;
static NSString *gOptPlaybackRateKey = nil;

static dispatch_queue_t gWorkQueue = NULL;
static dispatch_queue_t gFetchQueue = NULL;
static dispatch_source_t gDebounceTimer = NULL;
static dispatch_source_t gSafetyTimer = NULL;

static NSMutableDictionary<NSNumber *, id> *gCachedClientsByPid = nil;
static NSMutableDictionary<NSNumber *, NSString *> *gSentArtworkSigByPid = nil;
static NSString *gLastFingerprint = nil;
static NSUInteger gLastClientCount = 0;
static BOOL gSnapshotInFlight = NO;
static BOOL gSnapshotPending = NO;
static volatile sig_atomic_t gShouldStop = 0;

static NSString *resolveMRStringConstant(void *handle, const char *symbolName, NSString *fallback) {
    if (!handle) return fallback;
    CFStringRef *symPtr = (CFStringRef *)dlsym(handle, symbolName);
    if (symPtr && *symPtr) {
        return (__bridge NSString *)(*symPtr);
    }
    return fallback;
}

static BOOL loadMediaRemoteSymbols(void) {
    if (gMRHandle) return YES;
    gMRHandle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (!gMRHandle) {
        fprintf(stderr, "LingYuMediaBridge: failed to dlopen MediaRemote.framework\n");
        return NO;
    }

    gRegisterNotifications = (MRRegisterNotificationsFn)dlsym(gMRHandle, "MRMediaRemoteRegisterForNowPlayingNotifications");
    gUnregisterNotifications = (MRUnregisterNotificationsFn)dlsym(gMRHandle, "MRMediaRemoteUnregisterForNowPlayingNotifications");
    gGetClients = (MRGetClientsFn)dlsym(gMRHandle, "MRMediaRemoteGetNowPlayingClients");
    gGetActiveClient = (MRGetActiveClientFn)dlsym(gMRHandle, "MRMediaRemoteGetNowPlayingClient");

    gMROriginClass = objc_getClass("MROrigin");
    gMRPlayerPathClass = objc_getClass("MRPlayerPath");
    gMRNowPlayingRequestClass = objc_getClass("MRNowPlayingRequest");

    gOptPlaybackPositionKey = resolveMRStringConstant(gMRHandle, "kMRMediaRemoteOptionPlaybackPosition", @"kMRMediaRemoteOptionPlaybackPosition");
    gOptShuffleModeKey = resolveMRStringConstant(gMRHandle, "kMRMediaRemoteOptionShuffleMode", @"kMRMediaRemoteOptionShuffleMode");
    gOptRepeatModeKey = resolveMRStringConstant(gMRHandle, "kMRMediaRemoteOptionRepeatMode", @"kMRMediaRemoteOptionRepeatMode");
    gOptPlaybackRateKey = resolveMRStringConstant(gMRHandle, "kMRMediaRemoteOptionPlaybackRate", @"kMRMediaRemoteOptionPlaybackRate");

    if (!gGetClients || !gMROriginClass || !gMRPlayerPathClass || !gMRNowPlayingRequestClass) {
        fprintf(stderr, "LingYuMediaBridge: missing required MediaRemote symbols\n");
        return NO;
    }
    return YES;
}

static id makePlayerPathForClient(id client) {
    if (!client) return nil;
    id localOrigin = ((id(*)(id, SEL))objc_msgSend)(gMROriginClass, sel_registerName("localOrigin"));
    if (!localOrigin) return nil;
    id allocPath = ((id(*)(id, SEL))objc_msgSend)(gMRPlayerPathClass, sel_registerName("alloc"));
    return ((id(*)(id, SEL, id, id, id))objc_msgSend)(
        allocPath,
        sel_registerName("initWithOrigin:client:player:"),
        localOrigin,
        client,
        nil
    );
}

static id makeRequestForClient(id client) {
    id path = makePlayerPathForClient(client);
    if (!path) return nil;
    id allocReq = ((id(*)(id, SEL))objc_msgSend)(gMRNowPlayingRequestClass, sel_registerName("alloc"));
    return ((id(*)(id, SEL, id))objc_msgSend)(
        allocReq,
        sel_registerName("initWithPlayerPath:"),
        path
    );
}

static NSString *iso8601StringFromDate(NSDate *date) {
    if (!date) return nil;
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    return [formatter stringFromDate:date];
}

static NSString *safeString(id val) {
    if ([val isKindOfClass:[NSString class]]) return (NSString *)val;
    return @"";
}

static NSNumber *safeNumber(id val) {
    if ([val isKindOfClass:[NSNumber class]]) {
        double d = [(NSNumber *)val doubleValue];
        if (isfinite(d)) return (NSNumber *)val;
    }
    return nil;
}

static void emitJSONDictionary(NSDictionary *dict) {
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (!json || err) return;
    @synchronized([NSProcessInfo processInfo]) {
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
        fflush(stdout);
    }
}

static NSDictionary *querySingleClient(id client, BOOL useArtworkCache) {
    int32_t pid = ((int32_t(*)(id, SEL))objc_msgSend)(client, sel_registerName("processIdentifier"));
    NSString *bundleId = safeString(((id(*)(id, SEL))objc_msgSend)(client, sel_registerName("bundleIdentifier")));
    NSString *parentBundleId = safeString(((id(*)(id, SEL))objc_msgSend)(client, sel_registerName("parentApplicationBundleIdentifier")));
    NSString *displayName = safeString(((id(*)(id, SEL))objc_msgSend)(client, sel_registerName("displayName")));

    id req = makeRequestForClient(client);
    if (!req) return nil;

    __block BOOL isPlaying = NO;
    __block uint32_t playbackState = 0;
    __block NSDictionary *info = nil;
    __block id metaObj = nil;

    dispatch_group_t grp = dispatch_group_create();

    dispatch_group_enter(grp);
    ((void(*)(id, SEL, dispatch_queue_t, void (^)(BOOL, NSError *)))objc_msgSend)(
        req,
        sel_registerName("requestIsPlayingOnQueue:completion:"),
        gFetchQueue,
        ^(BOOL playing, NSError *err) {
            isPlaying = playing;
            dispatch_group_leave(grp);
        }
    );

    dispatch_group_enter(grp);
    ((void(*)(id, SEL, dispatch_queue_t, void (^)(uint32_t, NSError *)))objc_msgSend)(
        req,
        sel_registerName("requestPlaybackStateOnQueue:completion:"),
        gFetchQueue,
        ^(uint32_t st, NSError *err) {
            playbackState = st;
            dispatch_group_leave(grp);
        }
    );

    dispatch_group_enter(grp);
    ((void(*)(id, SEL, dispatch_queue_t, void (^)(NSDictionary *, NSError *)))objc_msgSend)(
        req,
        sel_registerName("requestNowPlayingInfoOnQueue:completion:"),
        gFetchQueue,
        ^(NSDictionary *dict, NSError *err) {
            if ([dict isKindOfClass:[NSDictionary class]]) {
                info = [dict copy];
            }
            dispatch_group_leave(grp);
        }
    );

    dispatch_group_enter(grp);
    ((void(*)(id, SEL, dispatch_queue_t, void (^)(id, NSError *)))objc_msgSend)(
        req,
        sel_registerName("requestNowPlayingItemMetadataOnQueue:completion:"),
        gFetchQueue,
        ^(id meta, NSError *err) {
            metaObj = meta;
            dispatch_group_leave(grp);
        }
    );

    dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));

    NSString *title = safeString(info[@"kMRMediaRemoteNowPlayingInfoTitle"]);
    NSString *artist = safeString(info[@"kMRMediaRemoteNowPlayingInfoArtist"]);
    NSString *album = safeString(info[@"kMRMediaRemoteNowPlayingInfoAlbum"]);
    NSNumber *duration = safeNumber(info[@"kMRMediaRemoteNowPlayingInfoDuration"]);
    NSNumber *elapsedTime = safeNumber(info[@"kMRMediaRemoteNowPlayingInfoElapsedTime"]);
    NSNumber *playbackRate = safeNumber(info[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"]);
    NSNumber *shuffleMode = safeNumber(info[@"kMRMediaRemoteNowPlayingInfoShuffleMode"]);
    NSNumber *repeatMode = safeNumber(info[@"kMRMediaRemoteNowPlayingInfoRepeatMode"]);

    NSDate *timestampDate = nil;
    id rawTs = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
    if ([rawTs isKindOfClass:[NSDate class]]) {
        timestampDate = (NSDate *)rawTs;
    }

    // Derive reliable playing flag: MRPlaybackStatePlaying == 1
    BOOL effectivePlaying = isPlaying || (playbackState == 1);
    if (!effectivePlaying && playbackRate && playbackRate.doubleValue > 0.01 && playbackState == 0) {
        effectivePlaying = YES;
    }

    // Determine artwork signature for cache deduplication
    NSString *artworkIdentifier = @"";
    BOOL artworkAvailable = NO;
    if (metaObj) {
        SEL artIdSel = sel_registerName("artworkIdentifier");
        if ([metaObj respondsToSelector:artIdSel]) {
            id rawArtId = ((id(*)(id, SEL))objc_msgSend)(metaObj, artIdSel);
            artworkIdentifier = safeString(rawArtId);
        }
        SEL artAvailSel = sel_registerName("artworkAvailable");
        if ([metaObj respondsToSelector:artAvailSel]) {
            artworkAvailable = ((BOOL(*)(id, SEL))objc_msgSend)(metaObj, artAvailSel);
        }
    }

    NSData *inlineArt = [info[@"kMRMediaRemoteNowPlayingInfoArtworkData"] isKindOfClass:[NSData class]]
        ? (NSData *)info[@"kMRMediaRemoteNowPlayingInfoArtworkData"]
        : nil;

    NSString *artSig = [NSString stringWithFormat:@"%@|%@|%@|%@|%d",
                        artworkIdentifier, title, artist, album, (artworkAvailable || inlineArt.length > 0) ? 1 : 0];
    NSNumber *pidKey = @(pid);
    NSString *prevArtSig = useArtworkCache ? gSentArtworkSigByPid[pidKey] : nil;

    BOOL artworkUnchanged = NO;
    NSString *artworkBase64 = nil;

    if (useArtworkCache && prevArtSig && [prevArtSig isEqualToString:artSig]) {
        artworkUnchanged = YES;
    } else {
        NSData *artData = inlineArt;
        if ((!artData || artData.length == 0) && (artworkAvailable || title.length > 0)) {
            __block NSData *fetchedData = nil;
            dispatch_semaphore_t artSem = dispatch_semaphore_create(0);
            ((void(*)(id, SEL, dispatch_queue_t, void (^)(id, NSError *)))objc_msgSend)(
                req,
                sel_registerName("requestNowPlayingItemArtworkOnQueue:completion:"),
                gFetchQueue,
                ^(id artObj, NSError *err) {
                    if (artObj && [artObj respondsToSelector:sel_registerName("imageData")]) {
                        id d = ((id(*)(id, SEL))objc_msgSend)(artObj, sel_registerName("imageData"));
                        if ([d isKindOfClass:[NSData class]]) {
                            fetchedData = (NSData *)d;
                        }
                    }
                    dispatch_semaphore_signal(artSem);
                }
            );
            dispatch_semaphore_wait(artSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
            artData = fetchedData;
        }
        if (artData && artData.length > 0) {
            artworkBase64 = [artData base64EncodedStringWithOptions:0];
        }
        if (useArtworkCache) {
            gSentArtworkSigByPid[pidKey] = artSig;
        }
    }

    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithCapacity:16];
    entry[@"pid"] = @(pid);
    entry[@"bundleIdentifier"] = bundleId;
    entry[@"parentBundleIdentifier"] = parentBundleId;
    entry[@"displayName"] = displayName;
    entry[@"playing"] = @(effectivePlaying);
    entry[@"playbackState"] = @(playbackState);
    entry[@"title"] = title;
    entry[@"artist"] = artist;
    entry[@"album"] = album;
    if (duration) entry[@"duration"] = duration;
    if (elapsedTime) entry[@"elapsedTime"] = elapsedTime;
    if (playbackRate) entry[@"playbackRate"] = playbackRate;
    if (shuffleMode) entry[@"shuffleMode"] = shuffleMode;
    if (repeatMode) entry[@"repeatMode"] = repeatMode;
    NSString *tsStr = iso8601StringFromDate(timestampDate);
    if (tsStr) entry[@"timestamp"] = tsStr;
    entry[@"artworkUnchanged"] = @(artworkUnchanged);
    if (artworkBase64) entry[@"artworkData"] = artworkBase64;
    entry[@"artSig"] = artSig;

    return entry;
}

static NSDictionary *collectSnapshot(BOOL useArtworkCache) {
    __block int32_t activePid = -1;
    __block NSArray *clients = nil;

    dispatch_group_t grp = dispatch_group_create();
    if (gGetActiveClient) {
        dispatch_group_enter(grp);
        gGetActiveClient(gFetchQueue, ^(id c) {
            if (c) {
                activePid = ((int32_t(*)(id, SEL))objc_msgSend)(c, sel_registerName("processIdentifier"));
            }
            dispatch_group_leave(grp);
        });
    }

    dispatch_group_enter(grp);
    gGetClients(gFetchQueue, ^(CFArrayRef arr) {
        if (arr) {
            clients = [(__bridge NSArray *)arr copy];
        }
        dispatch_group_leave(grp);
    });

    dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));

    NSMutableDictionary<NSNumber *, id> *newClientMap = [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *clientEntries = [NSMutableArray array];
    NSMutableSet<NSNumber *> *livePids = [NSMutableSet set];

    for (id c in clients) {
        int32_t pid = ((int32_t(*)(id, SEL))objc_msgSend)(c, sel_registerName("processIdentifier"));
        if (pid <= 0) continue;
        NSNumber *pidKey = @(pid);
        newClientMap[pidKey] = c;
        [livePids addObject:pidKey];

        NSDictionary *entry = querySingleClient(c, useArtworkCache);
        if (entry) {
            [clientEntries addObject:entry];
        }
    }

    // Prune artwork cache for exited clients
    if (useArtworkCache) {
        NSArray<NSNumber *> *existingKeys = [gSentArtworkSigByPid.allKeys copy];
        for (NSNumber *k in existingKeys) {
            if (![livePids containsObject:k]) {
                [gSentArtworkSigByPid removeObjectForKey:k];
            }
        }
    }

    @synchronized(gCachedClientsByPid) {
        [gCachedClientsByPid removeAllObjects];
        [gCachedClientsByPid addEntriesFromDictionary:newClientMap];
    }

    gLastClientCount = clientEntries.count;

    return @{
        @"activePid": @(activePid),
        @"clients": clientEntries
    };
}

static NSString *fingerprintForSnapshot(NSDictionary *snapshot) {
    NSMutableString *fp = [NSMutableString stringWithFormat:@"a:%@|", snapshot[@"activePid"]];
    NSArray *clients = snapshot[@"clients"];
    for (NSDictionary *c in clients) {
        // Round elapsedTime to 0.5s buckets in fingerprint to prevent noise while catching seeks
        double elapsed = [c[@"elapsedTime"] doubleValue];
        long elapsedBucket = llround(elapsed * 2.0);
        [fp appendFormat:@"p:%@;b:%@;pb:%@;st:%@;t:%@;ar:%@;al:%@;d:%.1f;e:%ld;r:%.2f;sh:%@;rp:%@;as:%@;au:%@|",
         c[@"pid"], c[@"bundleIdentifier"], c[@"playing"], c[@"playbackState"],
         c[@"title"], c[@"artist"], c[@"album"],
         [c[@"duration"] doubleValue], elapsedBucket, [c[@"playbackRate"] doubleValue],
         c[@"shuffleMode"] ?: @(-1), c[@"repeatMode"] ?: @(-1),
         c[@"artSig"] ?: @"", c[@"artworkUnchanged"]];
    }
    return fp;
}

static void performSnapshotNow(BOOL forceEmit) {
    if (gShouldStop) return;
    if (gSnapshotInFlight) {
        gSnapshotPending = YES;
        return;
    }
    gSnapshotInFlight = YES;
    gSnapshotPending = NO;

    dispatch_async(gWorkQueue, ^{
        @autoreleasepool {
            NSDictionary *snapshot = collectSnapshot(YES);
            NSString *fp = fingerprintForSnapshot(snapshot);
            BOOL shouldEmit = forceEmit || !gLastFingerprint || ![fp isEqualToString:gLastFingerprint];
            if (shouldEmit) {
                gLastFingerprint = fp;
                // Strip internal artSig field before sending over stdout
                NSMutableArray *cleanClients = [NSMutableArray array];
                for (NSDictionary *c in snapshot[@"clients"]) {
                    NSMutableDictionary *m = [c mutableCopy];
                    [m removeObjectForKey:@"artSig"];
                    [cleanClients addObject:m];
                }
                emitJSONDictionary(@{
                    @"activePid": snapshot[@"activePid"],
                    @"clients": cleanClients
                });
            }

            gSnapshotInFlight = NO;
            if (gSnapshotPending && !gShouldStop) {
                gSnapshotPending = NO;
                performSnapshotNow(NO);
            }
        }
    });
}

static void scheduleDebouncedSnapshot(uint64_t delayMs) {
    if (gShouldStop || !gDebounceTimer) return;
    dispatch_source_set_timer(
        gDebounceTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)),
        DISPATCH_TIME_FOREVER,
        20 * NSEC_PER_MSEC
    );
}

static BOOL dispatchTargetedCommand(int32_t targetPid, uint32_t cmd, NSDictionary *options) {
    id client = nil;
    @synchronized(gCachedClientsByPid) {
        client = gCachedClientsByPid[@(targetPid)];
    }

    // If not cached yet (e.g. one-shot mode), fetch live client list once
    if (!client && targetPid > 0) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block id found = nil;
        gGetClients(gFetchQueue, ^(CFArrayRef arr) {
            NSArray *clients = (__bridge NSArray *)arr;
            for (id c in clients) {
                int32_t pid = ((int32_t(*)(id, SEL))objc_msgSend)(c, sel_registerName("processIdentifier"));
                if (pid == targetPid) {
                    found = c;
                    break;
                }
            }
            dispatch_semaphore_signal(sem);
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
        client = found;
    }

    id req = nil;
    if (client) {
        req = makeRequestForClient(client);
    } else {
        id localOrigin = ((id(*)(id, SEL))objc_msgSend)(gMROriginClass, sel_registerName("localOrigin"));
        id allocReq = ((id(*)(id, SEL))objc_msgSend)(gMRNowPlayingRequestClass, sel_registerName("alloc"));
        req = ((id(*)(id, SEL, id))objc_msgSend)(allocReq, sel_registerName("initWithOrigin:"), localOrigin);
    }
    if (!req) return NO;

    __block BOOL ok = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    ((void(*)(id, SEL, uint32_t, NSDictionary *, dispatch_queue_t, void (^)(NSError *)))objc_msgSend)(
        req,
        sel_registerName("sendCommand:options:queue:completion:"),
        cmd,
        options ?: @{},
        gFetchQueue,
        ^(NSError *err) {
            ok = (err == nil);
            dispatch_semaphore_signal(sem);
        }
    );
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
    return ok;
}

static void handleStdinCommandLine(NSString *line) {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (err || ![obj isKindOfClass:[NSDictionary class]]) return;

    NSDictionary *dict = (NSDictionary *)obj;
    NSString *action = safeString(dict[@"action"]);
    if ([action isEqualToString:@"refresh"]) {
        performSnapshotNow(YES);
        return;
    }

    NSNumber *cmdNum = safeNumber(dict[@"cmd"]);
    if (!cmdNum) return;
    uint32_t cmd = (uint32_t)cmdNum.unsignedIntValue;
    int32_t pid = [safeNumber(dict[@"pid"]) intValue];

    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
    NSNumber *pos = safeNumber(dict[@"position"]);
    if (pos && gOptPlaybackPositionKey) {
        opts[gOptPlaybackPositionKey] = pos;
    }
    NSNumber *shuffle = safeNumber(dict[@"shuffleMode"]);
    if (shuffle && gOptShuffleModeKey) {
        opts[gOptShuffleModeKey] = shuffle;
    }
    NSNumber *repeat = safeNumber(dict[@"repeatMode"]);
    if (repeat && gOptRepeatModeKey) {
        opts[gOptRepeatModeKey] = repeat;
    }
    NSNumber *rate = safeNumber(dict[@"playbackRate"]);
    if (rate && gOptPlaybackRateKey) {
        opts[gOptPlaybackRateKey] = rate;
    }

    dispatch_async(gFetchQueue, ^{
        @autoreleasepool {
            (void)dispatchTargetedCommand(pid, cmd, opts);
            scheduleDebouncedSnapshot(120);
        }
    });
}

static void handleTerminationSignal(int sig) {
    (void)sig;
    gShouldStop = 1;
    CFRunLoopStop(CFRunLoopGetMain());
}

void bridge_get(void) {
    @autoreleasepool {
        if (!loadMediaRemoteSymbols()) {
            exit(1);
        }
        gFetchQueue = dispatch_queue_create("com.lingyu.mediabridge.fetch", DISPATCH_QUEUE_CONCURRENT);
        gCachedClientsByPid = [NSMutableDictionary dictionary];
        gSentArtworkSigByPid = [NSMutableDictionary dictionary];

        NSDictionary *snapshot = collectSnapshot(NO);
        NSMutableArray *cleanClients = [NSMutableArray array];
        for (NSDictionary *c in snapshot[@"clients"]) {
            NSMutableDictionary *m = [c mutableCopy];
            [m removeObjectForKey:@"artSig"];
            [cleanClients addObject:m];
        }
        emitJSONDictionary(@{
            @"activePid": snapshot[@"activePid"],
            @"clients": cleanClients
        });
    }
}

void bridge_stream(void) {
    @autoreleasepool {
        if (!loadMediaRemoteSymbols()) {
            exit(1);
        }

        signal(SIGINT, handleTerminationSignal);
        signal(SIGTERM, handleTerminationSignal);
        signal(SIGPIPE, handleTerminationSignal);

        gWorkQueue = dispatch_queue_create("com.lingyu.mediabridge.work", DISPATCH_QUEUE_SERIAL);
        gFetchQueue = dispatch_queue_create("com.lingyu.mediabridge.fetch", DISPATCH_QUEUE_CONCURRENT);
        gCachedClientsByPid = [NSMutableDictionary dictionary];
        gSentArtworkSigByPid = [NSMutableDictionary dictionary];

        gDebounceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gWorkQueue);
        dispatch_source_set_event_handler(gDebounceTimer, ^{
            performSnapshotNow(NO);
        });
        dispatch_resume(gDebounceTimer);

        // Lightweight safety refresh every 2.5s ONLY when >=2 clients exist
        // (catches background non-active client state transitions with negligible CPU)
        gSafetyTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gWorkQueue);
        dispatch_source_set_timer(
            gSafetyTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500 * NSEC_PER_MSEC)),
            (uint64_t)(2500 * NSEC_PER_MSEC),
            400 * NSEC_PER_MSEC
        );
        dispatch_source_set_event_handler(gSafetyTimer, ^{
            if (gLastClientCount >= 2) {
                performSnapshotNow(NO);
            }
        });
        dispatch_resume(gSafetyTimer);

        if (gRegisterNotifications) {
            gRegisterNotifications(gWorkQueue);
        }

        NSArray<NSString *> *notifNames = @[
            resolveMRStringConstant(gMRHandle, "kMRMediaRemoteNowPlayingInfoDidChangeNotification", @"kMRMediaRemoteNowPlayingInfoDidChangeNotification"),
            resolveMRStringConstant(gMRHandle, "kMRMediaRemoteNowPlayingApplicationDidChangeNotification", @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification"),
            resolveMRStringConstant(gMRHandle, "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification", @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"),
            resolveMRStringConstant(gMRHandle, "kMRMediaRemoteNowPlayingPlaybackQueueDidChangeNotification", @"kMRMediaRemoteNowPlayingPlaybackQueueDidChangeNotification"),
            resolveMRStringConstant(gMRHandle, "kMRMediaRemoteNowPlayingApplicationClientStateDidChange", @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange"),
            resolveMRStringConstant(gMRHandle, "kMRMediaRemotePlayerPlaybackStateDidChangeNotification", @"kMRMediaRemotePlayerPlaybackStateDidChangeNotification"),
        ];

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSMutableArray *tokens = [NSMutableArray array];
        for (NSString *name in notifNames) {
            id tok = [nc addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                (void)note;
                scheduleDebouncedSnapshot(80);
            }];
            if (tok) [tokens addObject:tok];
        }

        // Background stdin reader: receives JSON commands from LingYu & exits cleanly on EOF
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            char buf[4096];
            while (!gShouldStop && fgets(buf, sizeof(buf), stdin) != NULL) {
                @autoreleasepool {
                    NSString *line = [[NSString stringWithUTF8String:buf]
                                      stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (line.length > 0) {
                        handleStdinCommandLine(line);
                    }
                }
            }
            gShouldStop = 1;
            CFRunLoopStop(CFRunLoopGetMain());
        });

        // Initial immediate snapshot
        performSnapshotNow(YES);

        // Run main loop until stdin closes or signal arrives
        while (!gShouldStop) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
        }

        for (id tok in tokens) {
            [nc removeObserver:tok];
        }
        if (gUnregisterNotifications) {
            gUnregisterNotifications();
        }
        if (gDebounceTimer) dispatch_source_cancel(gDebounceTimer);
        if (gSafetyTimer) dispatch_source_cancel(gSafetyTimer);
    }
}
