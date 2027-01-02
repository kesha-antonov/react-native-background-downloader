#import "RNBackgroundDownloader.h"
#import "RNBGDTaskConfig.h"
#import "RNBGDUploadTaskConfig.h"
#import <MMKV/MMKV.h>
#import <React/RCTBridge.h>
#import <React/RCTUtils.h>

#ifdef RCT_NEW_ARCH_ENABLED
#import <RNBackgroundDownloaderSpec/RNBackgroundDownloaderSpec.h>
#import <ReactCommon/TurboModule.h>
#endif

#define ID_TO_CONFIG_MAP_KEY @"com.kesha_antonov.bgdownloadidmap"
#define ID_TO_UPLOAD_CONFIG_MAP_KEY @"com.kesha_antonov.bguploadidmap"
// Finished uploads kept until JS has their response, by upload id
#define FINISHED_UPLOADS_KEY @"com.kesha_antonov.bguploadfinished"
// Finished downloads kept until JS has them, by download id
#define FINISHED_DOWNLOADS_KEY @"com.kesha_antonov.bgdownloadfinished"
#define PROGRESS_INTERVAL_KEY @"progressInterval"
#define PROGRESS_MIN_BYTES_KEY @"progressMinBytes"
#define MAX_PARALLEL_DOWNLOADS_KEY @"maxParallelDownloads"
// Persisted map of downloads whose finished file could not be moved to its destination
// yet because the device was locked (Data Protection). The move is retried when protected
// data becomes available / on next launch. See issue #101.
#define PENDING_MOVES_MAP_KEY @"com.kesha_antonov.bgdpendingmoves"
// Keys used before the move to com.kesha_antonov; moved to the new keys on launch
// so downloads and uploads running across the update are not forgotten
#define LEGACY_KEY_PREFIX @"com.eko."
#define KEY_PREFIX @"com.kesha_antonov."

// Session configuration constants
static const NSInteger kMaxConnectionsPerHost = 4;
static const NSTimeInterval kRequestTimeoutSeconds = 60 * 60;        // 1 hour - max time to get new data
static const NSTimeInterval kResourceTimeoutSeconds = 60 * 60 * 24;  // 1 day - max time to download resource

// Progress reporting constants
static const NSTimeInterval kTaskReconciliationDelay = 0.1;  // Delay to allow session tasks to stabilize
static const float kProgressReportThreshold = 0.01f;         // Report progress every 1% change
// Fallback for the background completion handler; iOS gives a background launch about 30 s
static const NSTimeInterval kCompletionHandlerTimeout = 25.0;
static const NSTimeInterval kSessionInvalidationTimeout = 5.0; // Max wait for a replaced session to go away
// A download that gets no data for this long while the app is in the foreground is
// restarted from where it stopped: the system can take many minutes to do it itself
static const NSTimeInterval kStallTimeout = 20.0;
static const NSTimeInterval kStallCheckInterval = 5.0;
// Times in a row a download cut off by the network continues from its resume data
static const NSInteger kMaxNetworkResumes = 5;
// Upload response bodies past this are cut off before they reach JS
static const NSUInteger kMaxUploadResponseBytes = 1024 * 1024;
// Chunk size when copying an upload part out of the source file
static const NSUInteger kPartCopyChunkBytes = 4 * 1024 * 1024;

// DLog accepts taskId as first parameter to help debugging
// Only logs if isLogsEnabled is true (works in both DEBUG and RELEASE builds)
// Note: Cannot be used in class methods (+) since it references self->isLogsEnabled
#define DLog( taskId, s, ... ) do { if (self->isLogsEnabled) { NSLog( @"<%p %@:(%d)> %@ %@", self, [[NSString stringWithUTF8String:__FILE__] lastPathComponent], __LINE__, [NSString stringWithFormat:(s), ##__VA_ARGS__], ((id)(taskId) ? [NSString stringWithFormat:@"taskId:%@", (id)(taskId)] : @"taskId:NULL") ); } } while(0)

// Static log macro for class methods - always logs when DEBUG is enabled
#ifdef DEBUG
#define DLogStatic( taskId, s, ... ) do { NSLog( @"<%@ %@:(%d)> %@ %@", @"RNBackgroundDownloader", [[NSString stringWithUTF8String:__FILE__] lastPathComponent], __LINE__, [NSString stringWithFormat:(s), ##__VA_ARGS__], ((id)(taskId) ? [NSString stringWithFormat:@"taskId:%@", (id)(taskId)] : @"taskId:NULL") ); } while(0)
#else
#define DLogStatic( taskId, s, ... ) do { } while(0)
#endif

// The background session's delegate. A JS reload creates a new module instance, but the
// session must outlive the old one: invalidating it cancels every transfer in it, and its
// delegate can't be changed. So the delegate is this object, which hands every call to
// the newest module instance.
@interface RNBGDSessionDelegate : NSObject
@property (atomic, strong) RNBackgroundDownloader *target;
+ (instancetype)shared;
@end

@implementation RNBGDSessionDelegate

+ (instancetype)shared
{
    static RNBGDSessionDelegate *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [RNBGDSessionDelegate new];
    });
    return shared;
}

- (BOOL)respondsToSelector:(SEL)selector
{
    return [super respondsToSelector:selector] || [RNBackgroundDownloader instancesRespondToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector
{
    return self.target;
}

@end

// The session every module instance uses, guarded by the RNBGDSessionDelegate class
static NSURLSession *sharedSession;

// The system's completion handler for a background launch, and what it waits for. Only
// touched on the main queue.
static CompletionHandler storedCompletionHandler;
// Set when the session has delivered every event of the background launch
static BOOL backgroundEventsFinished = NO;
// Tasks whose done or failed event was sent during the launch, not yet passed to completeHandler
static NSMutableSet<NSString *> *idsAwaitingCompleteHandler;

// Calls the completion handler once the session has delivered its events and JS has
// handled every task that ended in them, so the app isn't suspended mid-way. Main queue.
static void callCompletionHandlerIfDone(void) {
    if (storedCompletionHandler == nil || !backgroundEventsFinished || idsAwaitingCompleteHandler.count > 0) {
        return;
    }
    CompletionHandler handler = storedCompletionHandler;
    storedCompletionHandler = nil;
    backgroundEventsFinished = NO;
    handler();
}

@implementation RNBackgroundDownloader {
    MMKV *mmkv;
    NSURLSession *urlSession;
    NSURLSessionConfiguration *sessionConfig;
    NSNumber *sharedLock;
    NSMutableDictionary<NSNumber *, RNBGDTaskConfig *> *taskToConfigMap;
    NSMutableDictionary<NSString *, NSURLSessionDownloadTask *> *idToTaskMap;
    NSMutableDictionary<NSString *, NSData *> *idToResumeDataMap;
    NSMutableDictionary<NSString *, NSNumber *> *idToPercentMap;
    NSMutableDictionary<NSString *, NSDictionary *> *progressReports;
    NSMutableDictionary<NSString *, NSNumber *> *idToLastBytesMap;
    NSMutableSet<NSString *> *idsToPauseSet;
    // Tracks tasks that have already been retried once after a decode error (-1015)
    NSMutableSet<NSString *> *decodeErrorRetriedIds;
    // Stores updated headers for paused tasks (set via updateTaskHeaders)
    NSMutableDictionary<NSString *, NSDictionary *> *idToUpdatedHeadersMap;
    float progressInterval;
    int64_t progressMinBytes;
    NSDate *lastProgressReportedAt;
    BOOL isBridgeListenerInited;
    BOOL hasListeners;
    // Tracks whether the session has been fully activated (warmed up)
    BOOL isSessionActivated;
    // Queue of download operations waiting for session activation
    NSMutableArray<dispatch_block_t> *pendingDownloads;
    // Controls whether debug logs are sent to JS
    BOOL isLogsEnabled;
    // A session being invalidated to be replaced with one with a new configuration, and
    // the signal that it's gone (see -lazyRegisterSession)
    NSURLSession *replacedSession;
    dispatch_semaphore_t replacedSessionInvalidated;
    // When each download last received data, for the stall check
    NSMutableDictionary<NSString *, NSDate *> *idToLastDataAt;
    // Downloads being restarted after a stall; their cancel isn't a pause or a failure
    NSMutableSet<NSString *> *idsBeingRestarted;
    // Times each download continued after the network cut it off, since it last got data
    NSMutableDictionary<NSString *, NSNumber *> *idToNetworkResumeCount;
    NSTimeInterval stallTimeout;
    BOOL isAppActive;
    BOOL hasReconciledTasks;
    dispatch_source_t stallTimer;

    // Downloads that finished but whose file couldn't be moved to its destination because
    // the device was locked. Keyed by configId -> staging/destination info. Retried on
    // UIApplicationProtectedDataDidBecomeAvailable, app foreground, and launch. See #101.
    NSMutableDictionary<NSString *, NSDictionary *> *pendingMoves;

#ifdef RCT_NEW_ARCH_ENABLED
    // Queue of events that arrived before the TurboModule event emitter callback was set.
    // This prevents crashes (std::bad_function_call / SIGABRT) when NSURLSession delegate
    // callbacks fire before JS has registered event listeners.
    NSMutableArray<NSDictionary *> *pendingEmitEvents;
    // React Native destroyed the C++ module that events go through (see -invalidate)
    BOOL isInvalidated;
#else
    // Events waiting for the bridge, in the order they were sent (see -sendEventWithName:body:)
    NSMutableArray<NSDictionary *> *pendingBridgeEvents;
    int bridgeRetryCount;
#endif

    // Upload-specific instance variables
    NSMutableDictionary<NSNumber *, RNBGDUploadTaskConfig *> *uploadTaskToConfigMap;
    NSMutableDictionary<NSString *, NSURLSessionUploadTask *> *idToUploadTaskMap;
    NSMutableDictionary<NSString *, NSNumber *> *idToUploadPercentMap;
    NSMutableDictionary<NSString *, NSDictionary *> *uploadProgressReports;
    NSMutableDictionary<NSString *, NSNumber *> *idToUploadLastBytesMap;
    NSMutableSet<NSString *> *idsToUploadPauseSet;
    NSDate *lastUploadProgressReportedAt;
    // Response bodies, per session task (the parts of an upload run at the same time)
    NSMutableDictionary<NSNumber *, NSMutableData *> *uploadResponseDataByTask;
    // Bytes each running part task has sent; an upload with parts reports their sum
    NSMutableDictionary<NSNumber *, NSNumber *> *uploadPartBytesSent;
    // The running part tasks of each upload with partUrls
    NSMutableDictionary<NSString *, NSMutableArray<NSURLSessionUploadTask *> *> *idToUploadPartTasks;
    // Finished uploads kept until JS has their response (persisted): an upload can finish
    // while the app isn't running, and an S3 upload needs its parts' ETags to complete
    NSMutableDictionary<NSString *, RNBGDUploadTaskConfig *> *finishedUploads;
    // Finished downloads kept until JS has them (persisted): iOS launches the app when a
    // download finishes, and the event is sent before JS knows about the download
    NSMutableDictionary<NSString *, NSDictionary *> *finishedDownloads;
}

RCT_EXPORT_MODULE();

// Enable interop layer so NativeModules.RNBackgroundDownloader is available
// This is required for NativeEventEmitter to work with TurboModules
+ (BOOL)requiresMainQueueSetup {
    return NO;
}

#pragma mark - Helper methods

- (RNBGDTaskConfig *)configForTask:(NSURLSessionTask *)task {
    return taskToConfigMap[@(task.taskIdentifier)];
}

// The only way to add a download to taskToConfigMap. After a relaunch the session can give a
// new task the identifier that a paused download is saved under. That download has no task,
// so it moves to a negative key, which no task has. Must hold sharedLock
- (void)setConfig:(RNBGDTaskConfig *)taskConfig forTask:(NSURLSessionTask *)task {
    NSNumber *key = @(task.taskIdentifier);
    NSNumber *oldKey = nil;
    while ((oldKey = [self findTaskKeyById:taskConfig.id]) != nil) {
        [taskToConfigMap removeObjectForKey:oldKey];
    }

    RNBGDTaskConfig *paused = taskToConfigMap[key];
    if (paused.hasResumeData) {
        NSInteger freeKey = -1;
        while (taskToConfigMap[@(freeKey)] != nil) {
            freeKey--;
        }
        taskToConfigMap[@(freeKey)] = paused;
        // Its task, if any, was of an earlier session: pause, resume and stop go by its id
        [idToTaskMap removeObjectForKey:paused.id];
    }
    taskToConfigMap[key] = taskConfig;
}

- (RNBGDUploadTaskConfig *)uploadConfigForTask:(NSURLSessionTask *)task {
    return uploadTaskToConfigMap[@(task.taskIdentifier)];
}

- (dispatch_queue_t)methodQueue
{
    return dispatch_queue_create("com.kesha_antonov.backgrounddownloader", DISPATCH_QUEUE_SERIAL);
}

#ifndef RCT_NEW_ARCH_ENABLED
- (NSArray<NSString *> *)supportedEvents {
    return @[
        @"downloadBegin",
        @"downloadProgress",
        @"downloadComplete",
        @"downloadFailed",
        @"uploadBegin",
        @"uploadProgress",
        @"uploadComplete",
        @"uploadFailed",
        @"nativeDebugLog"
    ];
}
#endif

// Helper method to send debug logs to JS
- (void)sendDebugLog:(NSString *)message taskId:(NSString *)taskId {
    // Only send logs if logging is enabled
    if (!isLogsEnabled) {
        return;
    }

    NSDictionary *body = @{
        @"message": message ?: @"",
        @"taskId": taskId ?: @"",
        @"timestamp": @([[NSDate date] timeIntervalSince1970] * 1000)
    };
#ifdef RCT_NEW_ARCH_ENABLED
    // For new architecture, we'd need to add this to the spec
    // For now, just log to NSLog (body prepared for future use)
    (void)body; // Suppress unused variable warning
    NSLog(@"[RNBD-Native] %@ taskId:%@", message, taskId);
#else
    [self sendEventWithName:@"nativeDebugLog" body:body];
#endif
}

#ifndef RCT_NEW_ARCH_ENABLED
// Maximum retry attempts for queued events when bridge isn't ready
static const int kMaxEventRetries = 50;  // 50 retries * 100ms = 5 seconds max wait

// Old architecture override to ensure events are sent
// Check if bridge is valid and loaded before sending events
- (void)sendEventWithName:(NSString *)eventName body:(id)body {
    [self trackTerminalEvent:eventName body:body];
    @synchronized (pendingBridgeEvents) {
        // While events wait for the bridge, later ones wait behind them, so JS gets them in
        // order (e.g. begin before progress, progress before complete)
        if (pendingBridgeEvents.count > 0 || ![self isBridgeReady]) {
            DLog(nil, @"[RNBackgroundDownloader] - Bridge not ready, queueing event: %@", eventName);
            [pendingBridgeEvents addObject:@{@"name": eventName, @"body": body ?: [NSNull null]}];
            if (pendingBridgeEvents.count == 1) {
                bridgeRetryCount = 0;
                [self scheduleBridgeEventsFlush];
            }
            return;
        }
        [super sendEventWithName:eventName body:body];
    }
}

// This prevents crashes on first app install when events fire before JS is ready
- (BOOL)isBridgeReady {
    return self.bridge != nil && self.bridge.isValid;
}

- (void)scheduleBridgeEventsFlush {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self flushBridgeEvents];
    });
}

- (void)flushBridgeEvents {
    @synchronized (pendingBridgeEvents) {
        if (pendingBridgeEvents.count == 0) {
            return;
        }
        if (![self isBridgeReady]) {
            if (++bridgeRetryCount < kMaxEventRetries) {
                [self scheduleBridgeEventsFlush];
            } else {
                DLog(nil, @"[RNBackgroundDownloader] - Bridge not ready after %d attempts, dropping %lu events", kMaxEventRetries, (unsigned long)pendingBridgeEvents.count);
                [pendingBridgeEvents removeAllObjects];
            }
            return;
        }
        for (NSDictionary *event in pendingBridgeEvents) {
            id body = event[@"body"];
            [super sendEventWithName:event[@"name"] body:body == [NSNull null] ? nil : body];
        }
        [pendingBridgeEvents removeAllObjects];
    }
}
#endif

- (NSDictionary *)constantsToExport {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return @{
        @"documents": [paths firstObject],
        @"TaskRunning": @(NSURLSessionTaskStateRunning), // 0
        @"TaskSuspended": @(NSURLSessionTaskStateSuspended), // 1
        @"TaskCanceling": @(NSURLSessionTaskStateCanceling), // 2
        @"TaskCompleted": @(NSURLSessionTaskStateCompleted) // 3
    };
}

#ifdef RCT_NEW_ARCH_ENABLED
- (NSDictionary *)getConstants {
    return [self constantsToExport];
}
#endif

- (id)init {
    DLog(nil, @"[RNBackgroundDownloader] - [init]");
#ifdef RCT_NEW_ARCH_ENABLED
    // New architecture uses generated base class
    self = [super init];
#else
    // Use initWithDisabledObservation to bypass listener count check
    // This ensures events are always sent even when JS uses DeviceEventEmitter
    // instead of NativeEventEmitter (which would call addListener)
    self = [super initWithDisabledObservation];
#endif
    if (self) {
        [MMKV initializeMMKV:nil];
        mmkv = [MMKV mmkvWithID:@"RNBackgroundDownloader"];
        [self migrateLegacyKeys];

        NSString *bundleIdentifier = [[NSBundle mainBundle] bundleIdentifier];
        NSString *sessionIdentifier = [bundleIdentifier stringByAppendingString:@".backgrounddownloadtask"];
        sessionConfig = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:sessionIdentifier];
        // Saved by setMaxParallelDownloads, so the session is created with it on launch
        NSInteger savedMaxConnections = (NSInteger)[mmkv getInt64ForKey:MAX_PARALLEL_DOWNLOADS_KEY];
        sessionConfig.HTTPMaximumConnectionsPerHost = savedMaxConnections >= 1 ? savedMaxConnections : kMaxConnectionsPerHost;
        sessionConfig.timeoutIntervalForRequest = kRequestTimeoutSeconds;
        sessionConfig.timeoutIntervalForResource = kResourceTimeoutSeconds;
        sessionConfig.discretionary = NO;
        sessionConfig.sessionSendsLaunchEvents = YES;
        // These APIs are available since our minimum iOS version (15.1)
        sessionConfig.shouldUseExtendedBackgroundIdleMode = YES;
        sessionConfig.allowsExpensiveNetworkAccess = YES;
        // Cellular is restricted per request (isAllowedOverMetered, which defaults to the
        // global setConfig value in JS). The session must stay open: a request can only
        // reliably narrow its session's access, not widen it.
        sessionConfig.allowsCellularAccess = YES;

        sharedLock = [NSNumber numberWithInt:1];

        NSData *taskToConfigMapData = [mmkv getDataForKey:ID_TO_CONFIG_MAP_KEY];
        NSMutableDictionary *taskToConfigMapDataDefault = [[NSMutableDictionary alloc] init];
        NSMutableDictionary *taskToConfigMapDataDecoded = taskToConfigMapData != nil ? [self deserialize:taskToConfigMapData] : nil;
        taskToConfigMap = taskToConfigMapDataDecoded != nil ? taskToConfigMapDataDecoded : taskToConfigMapDataDefault;
        idToTaskMap = [[NSMutableDictionary alloc] init];
        idToResumeDataMap = [[NSMutableDictionary alloc] init];
        idToPercentMap = [[NSMutableDictionary alloc] init];
        idsToPauseSet = [[NSMutableSet alloc] init];

        progressReports = [[NSMutableDictionary alloc] init];
        idToLastBytesMap = [[NSMutableDictionary alloc] init];
        float progressIntervalScope = [mmkv getFloatForKey:PROGRESS_INTERVAL_KEY];
        progressInterval = isnan(progressIntervalScope) ? 1.0 : progressIntervalScope;
        int64_t progressMinBytesScope = [mmkv getInt64ForKey:PROGRESS_MIN_BYTES_KEY];
        progressMinBytes = progressMinBytesScope > 0 ? progressMinBytesScope : 0;
        lastProgressReportedAt = [[NSDate alloc] init];
        decodeErrorRetriedIds = [[NSMutableSet alloc] init];
        idToUpdatedHeadersMap = [[NSMutableDictionary alloc] init];
        isSessionActivated = NO;
        pendingDownloads = [[NSMutableArray alloc] init];
        idToLastDataAt = [[NSMutableDictionary alloc] init];
        idsBeingRestarted = [[NSMutableSet alloc] init];
        idToNetworkResumeCount = [[NSMutableDictionary alloc] init];
        stallTimeout = kStallTimeout;
        isAppActive = YES;
        [self startStallTimer];

        // Restore any downloads whose file move was deferred because the device was locked
        NSData *pendingMovesData = [mmkv getDataForKey:PENDING_MOVES_MAP_KEY];
        NSMutableDictionary *pendingMovesDecoded = pendingMovesData != nil ? [self deserializeDownloadRecords:pendingMovesData] : nil;
        pendingMoves = pendingMovesDecoded != nil ? pendingMovesDecoded : [[NSMutableDictionary alloc] init];

        NSData *finishedDownloadsData = [mmkv getDataForKey:FINISHED_DOWNLOADS_KEY];
        NSMutableDictionary *finishedDownloadsDecoded = finishedDownloadsData != nil ? [self deserializeDownloadRecords:finishedDownloadsData] : nil;
        finishedDownloads = finishedDownloadsDecoded != nil ? finishedDownloadsDecoded : [[NSMutableDictionary alloc] init];

#ifdef RCT_NEW_ARCH_ENABLED
        pendingEmitEvents = [[NSMutableArray alloc] init];
#else
        pendingBridgeEvents = [[NSMutableArray alloc] init];
#endif

        // Initialize upload-specific data structures
        NSData *uploadTaskToConfigMapData = [mmkv getDataForKey:ID_TO_UPLOAD_CONFIG_MAP_KEY];
        NSMutableDictionary *uploadTaskToConfigMapDataDefault = [[NSMutableDictionary alloc] init];
        NSMutableDictionary *uploadTaskToConfigMapDataDecoded = uploadTaskToConfigMapData != nil ? [self deserializeUploadConfig:uploadTaskToConfigMapData] : nil;
        uploadTaskToConfigMap = uploadTaskToConfigMapDataDecoded != nil ? uploadTaskToConfigMapDataDecoded : uploadTaskToConfigMapDataDefault;
        idToUploadTaskMap = [[NSMutableDictionary alloc] init];
        idToUploadPercentMap = [[NSMutableDictionary alloc] init];
        uploadProgressReports = [[NSMutableDictionary alloc] init];
        idToUploadLastBytesMap = [[NSMutableDictionary alloc] init];
        idsToUploadPauseSet = [[NSMutableSet alloc] init];
        lastUploadProgressReportedAt = [[NSDate alloc] init];
        uploadResponseDataByTask = [[NSMutableDictionary alloc] init];
        uploadPartBytesSent = [[NSMutableDictionary alloc] init];
        idToUploadPartTasks = [[NSMutableDictionary alloc] init];
        NSData *finishedUploadsData = [mmkv getDataForKey:FINISHED_UPLOADS_KEY];
        NSMutableDictionary *finishedUploadsDecoded = finishedUploadsData != nil ? [self deserializeUploadConfig:finishedUploadsData] : nil;
        finishedUploads = finishedUploadsDecoded != nil ? finishedUploadsDecoded : [[NSMutableDictionary alloc] init];

        [self registerBridgeListener];

        // Initialize session early to receive background events on app relaunch
        [self lazyRegisterSession];

        // Retry any moves that were deferred while the device was locked (e.g. a download
        // that finished in the background before the first unlock). See #101.
        [self processPendingMoves];
    }

    return self;
}

// The session isn't invalidated here or on reload: that would cancel every transfer. The
// next module instance takes it over (see -lazyRegisterSession).
// Move stored state from the com.eko.* keys to the com.kesha_antonov.* ones. A key that
// already has a value under its new name keeps it; the old key is removed either way.
- (void)migrateLegacyKeys {
    NSArray<NSString *> *keys = @[ID_TO_CONFIG_MAP_KEY, ID_TO_UPLOAD_CONFIG_MAP_KEY, FINISHED_UPLOADS_KEY, PENDING_MOVES_MAP_KEY];
    for (NSString *key in keys) {
        NSString *legacyKey = [LEGACY_KEY_PREFIX stringByAppendingString:[key substringFromIndex:[KEY_PREFIX length]]];
        if (![mmkv containsKey:legacyKey]) continue;
        if (![mmkv containsKey:key]) {
            NSData *data = [mmkv getDataForKey:legacyKey];
            if (data != nil) [mmkv setData:data forKey:key];
        }
        [mmkv removeValueForKey:legacyKey];
    }
}

- (void)dealloc {
    DLog(nil, @"[RNBackgroundDownloader] - [dealloc]");
    [self unregisterBridgeListener];
}

- (void)handleBridgeHotReload:(NSNotification *) note {
    DLog(nil, @"[RNBackgroundDownloader] - [handleBridgeHotReload]");
    [self unregisterBridgeListener];
}

// The shared session, created if there's none yet. The session's events go to this
// instance from now on. Must hold sharedLock.
- (NSURLSession *)attachSession {
    @synchronized ([RNBGDSessionDelegate class]) {
        // Set first: events can arrive as soon as the session exists, and this instance's
        // state is loaded by now
        [RNBGDSessionDelegate shared].target = self;
        if (sharedSession == nil) {
            sharedSession = [NSURLSession sessionWithConfiguration:sessionConfig
                                                          delegate:(id<NSURLSessionDelegate>)[RNBGDSessionDelegate shared]
                                                     delegateQueue:nil];
        }
        return sharedSession;
    }
}

- (void)lazyRegisterSession {
    DLog(nil, @"[RNBackgroundDownloader] - [lazyRegisterSession]");
    [self sendDebugLog:@"lazyRegisterSession called" taskId:nil];
    @synchronized (sharedLock) {
        if (urlSession == nil) {
            if (replacedSession != nil) {
                // A background session created while one with its identifier is still being
                // invalidated is unusable, so wait for -URLSession:didBecomeInvalidWithError:.
                // The replaced session is idle, so nothing on its queue needs this lock.
                [self sendDebugLog:@"lazyRegisterSession: waiting for the replaced session to be invalidated" taskId:nil];
                dispatch_semaphore_wait(replacedSessionInvalidated, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSessionInvalidationTimeout * NSEC_PER_SEC)));
                replacedSession = nil;
                replacedSessionInvalidated = nil;
            }
            [self sendDebugLog:@"lazyRegisterSession: creating new session" taskId:nil];
            // +sessionWithConfiguration: can raise NSInvalidArgumentException (the same
            // failure mode as issues #161/#170). This is the one choke point every entry
            // point funnels through, so we contain the throw here and leave urlSession nil
            // rather than let it escape a void/promise method and crash Hermes off the JS
            // thread. Callers already degrade on a nil session (download queues, the
            // getExisting* methods reject with ERR_SESSION_NIL).
            @try {
                urlSession = [self attachSession];
                // Activate the session by calling getTasksWithCompletionHandler
                // This forces iOS to fully initialize the background session
                // On fresh installs, the session may not be ready to process tasks immediately
                [self activateSession];
            } @catch (NSException *exception) {
                urlSession = nil;
                DLog(nil, @"[RNBackgroundDownloader] - [lazyRegisterSession] error: %@", exception.reason);
                [self sendDebugLog:[NSString stringWithFormat:@"lazyRegisterSession: ERROR - %@", exception.reason] taskId:nil];
            }
        } else {
            [self sendDebugLog:@"lazyRegisterSession: session already exists" taskId:nil];
        }
    }
}

// Activates the background session by warming it up with getTasksWithCompletionHandler
// This is crucial for fresh app installs where the session needs to be fully initialized
// before downloads can start reliably
- (void)activateSession {
    DLog(nil, @"[RNBackgroundDownloader] - [activateSession]");
    [self sendDebugLog:@"activateSession: calling getTasksWithCompletionHandler" taskId:nil];
    [urlSession getTasksWithCompletionHandler:^(NSArray<NSURLSessionDataTask *> * _Nonnull dataTasks, NSArray<NSURLSessionUploadTask *> * _Nonnull uploadTasks, NSArray<NSURLSessionDownloadTask *> * _Nonnull downloadTasks) {
        @synchronized (self->sharedLock) {
            NSString *logMsg = [NSString stringWithFormat:@"activateSession: session activated, pendingDownloads=%lu, existingTasks=%lu",
                (unsigned long)self->pendingDownloads.count, (unsigned long)downloadTasks.count];
            DLog(nil, @"[RNBackgroundDownloader] - %@", logMsg);
            [self sendDebugLog:logMsg taskId:nil];
            self->isSessionActivated = YES;

            // Process any pending downloads that were queued while waiting for activation
            for (dispatch_block_t downloadBlock in self->pendingDownloads) {
                downloadBlock();
            }
            [self->pendingDownloads removeAllObjects];
        }
    }];
}

// Forgets the shared session, so the next -attachSession creates a new one
- (void)dropSharedSession:(NSURLSession *)session {
    @synchronized ([RNBGDSessionDelegate class]) {
        if (sharedSession == session) {
            sharedSession = nil;
        }
    }
}

// Invalidates the session, cancelling everything in it. Only for replacing an idle one.
- (void)unregisterSession {
    DLog(nil, @"[RNBackgroundDownloader] - [unregisterSession]");
    @synchronized (sharedLock) {
        if (urlSession) {
            [self dropSharedSession:urlSession];
            [urlSession invalidateAndCancel];
            urlSession = nil;
        }
        isSessionActivated = NO;
        [pendingDownloads removeAllObjects];
    }
}

- (void)registerBridgeListener {
    DLog(nil, @"[RNBackgroundDownloader] - [registerBridgeListener]");
    @synchronized (sharedLock) {
        if (isBridgeListenerInited != YES) {
            isBridgeListenerInited = YES;
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                  selector:@selector(handleBridgeAppEnterForeground:)
                                                  name:UIApplicationWillEnterForegroundNotification
                                                  object:nil];

            [[NSNotificationCenter defaultCenter] addObserver:self
                                                  selector:@selector(handleBridgeHotReload:)
                                                  name:RCTJavaScriptWillStartLoadingNotification
                                                  object:nil];

            // The stall check runs only while the app is in the foreground
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                  selector:@selector(handleAppActiveChange:)
                                                  name:UIApplicationDidBecomeActiveNotification
                                                  object:nil];
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                  selector:@selector(handleAppActiveChange:)
                                                  name:UIApplicationWillResignActiveNotification
                                                  object:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                UIApplication *application = RCTSharedApplication();
                if (application != nil) {
                    @synchronized (self->sharedLock) {
                        self->isAppActive = application.applicationState == UIApplicationStateActive;
                    }
                }
            });

            // Finish any moves deferred while the device was locked, as soon as
            // protected data becomes available again (device unlocked). See #101.
            // Note: the ObjC constant has no "Notification" suffix (unlike most UIApplication ones).
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                  selector:@selector(handleProtectedDataAvailable:)
                                                  name:UIApplicationProtectedDataDidBecomeAvailable
                                                  object:nil];
        }
    }
}

- (void)handleAppActiveChange:(NSNotification *)note {
    @synchronized (sharedLock) {
        isAppActive = [note.name isEqualToString:UIApplicationDidBecomeActiveNotification];
        // Time in the background doesn't count as a stall
        NSDate *now = [NSDate date];
        for (NSString *identifier in [idToLastDataAt allKeys]) {
            idToLastDataAt[identifier] = now;
        }
    }
}

- (void)startStallTimer {
    __weak RNBackgroundDownloader *weakSelf = self;
    stallTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(stallTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStallCheckInterval * NSEC_PER_SEC)), (uint64_t)(kStallCheckInterval * NSEC_PER_SEC), NSEC_PER_SEC);
    dispatch_source_set_event_handler(stallTimer, ^{
        [weakSelf restartStalledDownloads];
    });
    dispatch_resume(stallTimer);
}

// The system retries a stalled background download on its own, but that can take many
// minutes. While the app is in the foreground, a download that has gone quiet is cancelled
// with resume data and continued in a new task, which opens a new connection.
- (void)restartStalledDownloads {
    @synchronized (sharedLock) {
        if (!isAppActive) {
            return;
        }
        NSDate *now = [NSDate date];
        for (NSString *identifier in [idToTaskMap allKeys]) {
            NSURLSessionDownloadTask *task = idToTaskMap[identifier];
            NSDate *lastDataAt = idToLastDataAt[identifier];
            if (task.state != NSURLSessionTaskStateRunning || lastDataAt == nil
                || [now timeIntervalSinceDate:lastDataAt] < stallTimeout
                || [idsBeingRestarted containsObject:identifier] || [idsToPauseSet containsObject:identifier]
                || ![self canResumeTask:task]) {
                continue;
            }
            DLog(identifier, @"[RNBackgroundDownloader] - [restartStalledDownloads] no data for %.0f s, restarting", [now timeIntervalSinceDate:lastDataAt]);
            [idsBeingRestarted addObject:identifier];
            [task cancelByProducingResumeData:^(NSData *resumeData) {
                @synchronized (self->sharedLock) {
                    [self->idsBeingRestarted removeObject:identifier];
                    RNBGDTaskConfig *taskConfig = self->taskToConfigMap[@(task.taskIdentifier)];
                    // Stopped meanwhile
                    if (self->idToTaskMap[identifier] != task || taskConfig == nil) {
                        return;
                    }
                    if ([self->idsToPauseSet containsObject:identifier]) {
                        // Paused meanwhile: keep the resume data as -pauseTaskInternal: does
                        if (resumeData != nil) {
                            self->idToResumeDataMap[identifier] = resumeData;
                            [self saveResumeData:resumeData forTaskId:identifier];
                            taskConfig.hasResumeData = YES;
                        }
                        taskConfig.state = NSURLSessionTaskStateCanceling;
                        taskConfig.errorCode = NSURLErrorCancelled;
                        [self->mmkv setData:[self serialize:self->taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                        return;
                    }
                    if (![self continueTask:task config:taskConfig resumeData:resumeData]) {
                        [self removeTaskFromMap:task];
                        [self emitDownloadFailed:identifier error:@"the download stalled and couldn't be continued" errorCode:NSURLErrorTimedOut];
                    }
                }
            }];
        }
    }
}

// Resume data needs the server to take ranges and a validator to check the file didn't change
- (BOOL)canResumeTask:(NSURLSessionTask *)task {
    if (task.countOfBytesReceived <= 0 || ![task.response isKindOfClass:[NSHTTPURLResponse class]]) {
        return NO;
    }
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)task.response;
    NSString *acceptRanges = [response valueForHTTPHeaderField:@"Accept-Ranges"];
    BOOL takesRanges = response.statusCode == 206 || [acceptRanges.lowercaseString containsString:@"bytes"];
    BOOL hasValidator = [response valueForHTTPHeaderField:@"ETag"] != nil || [response valueForHTTPHeaderField:@"Last-Modified"] != nil;
    return takesRanges && hasValidator;
}

// Continues a download from resume data in a new task with the same config. Must hold
// sharedLock. NO if there's nothing to continue from.
- (BOOL)continueTask:(NSURLSessionTask *)oldTask config:(RNBGDTaskConfig *)taskConfig resumeData:(NSData *)resumeData {
    if (resumeData == nil) {
        return NO;
    }
    NSURLSessionDownloadTask *newTask = nil;
    @try {
        newTask = [urlSession downloadTaskWithResumeData:resumeData];
    } @catch (NSException *exception) {
        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [continueTask] error: %@", exception.reason);
    }
    if (newTask == nil) {
        return NO;
    }
    [taskToConfigMap removeObjectForKey:@(oldTask.taskIdentifier)];
    taskConfig.state = NSURLSessionTaskStateRunning;
    taskConfig.errorCode = 0;
    [self setConfig:taskConfig forTask:newTask];
    [mmkv setData:[self serialize:taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
    idToTaskMap[taskConfig.id] = newTask;
    idToLastDataAt[taskConfig.id] = [NSDate date];
    [newTask resume];
    return YES;
}

- (BOOL)isNetworkFailure:(NSError *)error {
    if (![error.domain isEqualToString:NSURLErrorDomain]) {
        return NO;
    }
    switch (error.code) {
        case NSURLErrorTimedOut:
        case NSURLErrorNetworkConnectionLost:
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorCannotFindHost:
        case NSURLErrorDNSLookupFailed:
        case NSURLErrorInternationalRoamingOff:
        case NSURLErrorCallIsActive:
        case NSURLErrorDataNotAllowed:
        case NSURLErrorBackgroundSessionWasDisconnected:
            return YES;
        default:
            return NO;
    }
}

- (void)handleProtectedDataAvailable:(NSNotification *) note {
    DLog(nil, @"[RNBackgroundDownloader] - [handleProtectedDataAvailable]");
    [self processPendingMoves];
}

- (void)unregisterBridgeListener {
    DLog(nil, @"[RNBackgroundDownloader] - [unregisterBridgeListener]");
    if (isBridgeListenerInited == YES) {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        isBridgeListenerInited = NO;
    }
}

- (void)handleBridgeAppEnterForeground:(NSNotification *) note {
    DLog(nil, @"[RNBackgroundDownloader] - [handleBridgeAppEnterForeground]");
    [self resumeTasks];
    // Device is unlocked when foregrounded, so finish any locked-deferred file moves.
    [self processPendingMoves];
}

- (void)resumeTasks {
    @synchronized (sharedLock) {
        DLog(nil, @"[RNBackgroundDownloader] - [resumeTasks]");
        [urlSession getTasksWithCompletionHandler:^(NSArray<NSURLSessionDataTask *> * _Nonnull dataTasks, NSArray<NSURLSessionUploadTask *> * _Nonnull uploadTasks, NSArray<NSURLSessionDownloadTask *> * _Nonnull downloadTasks) {
            for (NSURLSessionDownloadTask *task in downloadTasks) {
                // running - 0
                // suspended - 1
                // canceling - 2
                // completed - 3
                if (task.state == NSURLSessionTaskStateRunning) {
                    [task suspend];
                    [task resume];
                }
            }
        }];
    }
}

- (void)removeTaskFromMap: (NSURLSessionTask *)task {
    @synchronized (sharedLock) {
        NSNumber *taskId = @(task.taskIdentifier);
        RNBGDTaskConfig *taskConfig = taskToConfigMap[taskId];
        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [removeTaskFromMap]");

        [taskToConfigMap removeObjectForKey:taskId];
        [mmkv setData:[self serialize: taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];

        if (taskConfig) {
            [self -> idToTaskMap removeObjectForKey:taskConfig.id];
            [idToPercentMap removeObjectForKey:taskConfig.id];
            [idToLastBytesMap removeObjectForKey:taskConfig.id];
            // Progress buffered for a task that's over must not reach JS in a later batch
            [progressReports removeObjectForKey:taskConfig.id];
            [idToLastDataAt removeObjectForKey:taskConfig.id];
            [idToNetworkResumeCount removeObjectForKey:taskConfig.id];
            // Clean up decode error retry tracking to prevent memory leak
            [decodeErrorRetriedIds removeObject:taskConfig.id];
            // The task is over: its resume data (which embeds the request headers,
            // tokens included) must not stay on disk
            [self deleteResumeDataForTaskId:taskConfig.id];
        }
    }
}

// Keeps a failed download as a paused one, until it's resumed, stopped or started again.
// Must hold sharedLock
- (void)keepFailedTask:(NSURLSessionTask *)task config:(RNBGDTaskConfig *)taskConfig resumeData:(NSData *)resumeData {
    idToResumeDataMap[taskConfig.id] = resumeData;
    [self saveResumeData:resumeData forTaskId:taskConfig.id];
    taskConfig.hasResumeData = YES;
    taskConfig.state = NSURLSessionTaskStateCanceling;
    // Not the error's own code: JS drops a cancelled task with any other one
    taskConfig.errorCode = NSURLErrorCancelled;
    taskToConfigMap[@(task.taskIdentifier)] = taskConfig;
    [mmkv setData:[self serialize:taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
}

#pragma mark - JS exported methods

// Method to enable/disable native debug logging
- (void)_setLogsEnabledInternal:(BOOL)enabled {
    isLogsEnabled = enabled;
}

#ifdef RCT_NEW_ARCH_ENABLED
- (void)setLogsEnabled:(BOOL)enabled {
    [self _setLogsEnabledInternal:enabled];
}
#else
RCT_EXPORT_METHOD(setLogsEnabled:(BOOL)enabled) {
    [self _setLogsEnabledInternal:enabled];
}
#endif

- (void)_setMaxParallelDownloadsInternal:(NSInteger)max {
    DLog(nil, @"[RNBackgroundDownloader] - [setMaxParallelDownloads:%ld]", (long)max);
    // Never let an NSException escape this void method. methodQueue is a custom
    // background queue, and on the new architecture the TurboModule bridge would
    // convert an escaping exception into a JS error via Hermes JSI on this thread
    // (not the JS thread). Hermes is not thread-safe, so that crashes with SIGSEGV.
    // See https://github.com/kesha-antonov/react-native-background-downloader/issues/161
    @try {
        @synchronized (sharedLock) {
            if (max < 1 || max == sessionConfig.HTTPMaximumConnectionsPerHost) {
                return;
            }
            sessionConfig.HTTPMaximumConnectionsPerHost = max;
            [mmkv setInt64:max forKey:MAX_PARALLEL_DOWNLOADS_KEY];
            if (urlSession == nil) {
                return;
            }
            // A live session can't change its config, and recreating it cancels every
            // transfer in it. So recreate it only when it has nothing running; otherwise
            // the saved value applies from the next launch.
            NSURLSession *session = urlSession;
            [session getTasksWithCompletionHandler:^(NSArray *dataTasks, NSArray *uploadTasks, NSArray *downloadTasks) {
                @synchronized (self->sharedLock) {
                    BOOL idle = dataTasks.count == 0 && uploadTasks.count == 0 && downloadTasks.count == 0
                        && self->pendingDownloads.count == 0
                        && self->idToTaskMap.count == 0 && self->idToUploadTaskMap.count == 0;
                    if (self->urlSession == session && idle) {
                        // The new session is created once this one is gone
                        self->replacedSession = session;
                        self->replacedSessionInvalidated = dispatch_semaphore_create(0);
                        [self unregisterSession];
                    }
                }
            }];
        }
    } @catch (NSException *exception) {
        DLog(nil, @"[RNBackgroundDownloader] - [setMaxParallelDownloads] error: %@", exception.reason);
    }
}

#ifdef RCT_NEW_ARCH_ENABLED
- (void)setMaxParallelDownloads:(double)max {
    [self _setMaxParallelDownloadsInternal:(NSInteger)max];
}
#else
RCT_EXPORT_METHOD(setMaxParallelDownloads:(NSInteger)max) {
    [self _setMaxParallelDownloadsInternal:max];
}
#endif

#ifdef RCT_NEW_ARCH_ENABLED
// Notification grouping is Android-only (JS only calls this on Android), but codegen
// makes the optional spec method required here
- (void)setNotificationGroupingConfig:(JS::NativeRNBackgroundDownloader::SpecSetNotificationGroupingConfigConfig &)config {
}
#endif

- (void)_setAllowsCellularAccessInternal:(BOOL)allows {
    // The global setting is applied in JS as the default for each task's
    // isAllowedOverMetered, which sets the request's allowsCellularAccess. The session
    // keeps allowing cellular, so there's nothing to change here and no session to
    // recreate. Kept so the native API stays the same.
    DLog(nil, @"[RNBackgroundDownloader] - [setAllowsCellularAccess:%@] applied per task", allows ? @"YES" : @"NO");
}

#ifdef RCT_NEW_ARCH_ENABLED
- (void)setAllowsCellularAccess:(BOOL)allows {
    [self _setAllowsCellularAccessInternal:allows];
}
#else
RCT_EXPORT_METHOD(setAllowsCellularAccess:(BOOL)allows) {
    [self _setAllowsCellularAccessInternal:allows];
}
#endif

#ifdef RCT_NEW_ARCH_ENABLED
- (void)download:(JS::NativeRNBackgroundDownloader::SpecDownloadOptions &)options {
    NSString *identifier = options.id_();
    DLog(identifier, @"[RNBackgroundDownloader] - [download]");
    NSString *url = options.url();
    NSString *destination = options.destination();
    NSString *metadata = options.metadata() ? options.metadata() : @"";
    NSDictionary *headers = options.headers() ? (NSDictionary *)options.headers() : nil;
    NSString *dataProtection = options.iosDataProtection() ? options.iosDataProtection() : nil;
    BOOL allowsCellularAccess = options.isAllowedOverMetered();

    if (options.progressInterval().has_value()) {
        progressInterval = options.progressInterval().value() / 1000.0;
        [mmkv setFloat:progressInterval forKey:PROGRESS_INTERVAL_KEY];
    }

    if (options.progressMinBytes().has_value()) {
        progressMinBytes = (int64_t)options.progressMinBytes().value();
        [mmkv setInt64:progressMinBytes forKey:PROGRESS_MIN_BYTES_KEY];
    }

    NSString *destinationRelative = [self getRelativeFilePathFromPath:destination];
#else
RCT_EXPORT_METHOD(download: (NSDictionary *) options) {
    NSString *identifier = options[@"id"];
    DLog(identifier, @"[RNBackgroundDownloader] - [download]");
    NSString *url = options[@"url"];
    NSString *destination = options[@"destination"];
    NSString *metadata = options[@"metadata"] ?: @"";
    NSDictionary *headers = options[@"headers"];
    NSString *dataProtection = options[@"iosDataProtection"];
    NSNumber *isAllowedOverMetered = options[@"isAllowedOverMetered"];
    BOOL allowsCellularAccess = isAllowedOverMetered == nil || [isAllowedOverMetered boolValue];

    NSNumber *progressIntervalScope = options[@"progressInterval"];
    if (progressIntervalScope) {
        progressInterval = [progressIntervalScope intValue] / 1000.0;
        [mmkv setFloat:progressInterval forKey:PROGRESS_INTERVAL_KEY];
    }

    NSNumber *progressMinBytesScope = options[@"progressMinBytes"];
    if (progressMinBytesScope) {
        progressMinBytes = [progressMinBytesScope longLongValue];
        [mmkv setInt64:progressMinBytes forKey:PROGRESS_MIN_BYTES_KEY];
    }

    NSString *destinationRelative = [self getRelativeFilePathFromPath:destination];
#endif

    DLog(identifier, @"[RNBackgroundDownloader] - [download] url %@ destination %@ progressInterval %f", url, destination, progressInterval);
    if (identifier == nil || url == nil || destination == nil) {
        DLog(identifier, @"[RNBackgroundDownloader] - [Error] id, url and destination must be set");
        [self emitDownloadFailed:identifier error:@"id, url and destination must be set" errorCode:-1];
        return;
    }

    if (destinationRelative == nil) {
        DLog(identifier, @"[RNBackgroundDownloader] - [Error] destination is not valid");
        [self emitDownloadFailed:identifier error:@"destination is not valid" errorCode:-1];
        return;
    }

    NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:url]];
    // NOTE: iOS may not allow a request to restrict cellular access further
    // than its session allows.
    // https://developer.apple.com/documentation/foundation/nsmutableurlrequest/allowscellularaccess
    request.allowsCellularAccess = allowsCellularAccess;
    // Query in the getExistingDownloadTasks function.
    [request setValue:identifier forHTTPHeaderField:@"configId"];
    if (headers != nil) {
        for (NSString *headerKey in headers) {
            [request setValue:[headers valueForKey:headerKey] forHTTPHeaderField:headerKey];
        }
    }

    // download is a void method dispatched on the custom background methodQueue.
    // Any NSException that escapes would be converted to a JS error via Hermes JSI
    // on this thread (not the JS thread) and crash with SIGSEGV (issue #161), so we
    // never let one propagate out of this method.
    @try {
        @synchronized (sharedLock) {
            [self sendDebugLog:@"download: calling lazyRegisterSession" taskId:identifier];
            [self lazyRegisterSession];

            // If session is not yet activated, queue the download to be executed after activation
            // This fixes the issue where downloads don't start on fresh app installs
            if (!isSessionActivated) {
                DLog(identifier, @"[RNBackgroundDownloader] - [download] session not activated, queueing download");
                [self sendDebugLog:@"download: session not activated, queueing download" taskId:identifier];
                __weak RNBackgroundDownloader *weakSelf = self;
                dispatch_block_t downloadBlock = ^{
                    RNBackgroundDownloader *strongSelf = weakSelf;
                    if (strongSelf) {
                        [strongSelf executeDownloadWithRequest:request identifier:identifier url:url destination:destination metadata:metadata dataProtection:dataProtection];
                    }
                };
                [pendingDownloads addObject:downloadBlock];
                return;
            }

            [self sendDebugLog:@"download: session activated, executing download" taskId:identifier];
            [self executeDownloadWithRequest:request identifier:identifier url:url destination:destination metadata:metadata dataProtection:dataProtection];
        }
    } @catch (NSException *exception) {
        DLog(identifier, @"[RNBackgroundDownloader] - [download] error: %@", exception.reason);
        [self sendDebugLog:[NSString stringWithFormat:@"download: ERROR - %@", exception.reason] taskId:identifier];
        [self emitDownloadFailed:identifier error:exception.reason errorCode:-1];
    }
}

// Internal method to execute the download after session is activated
- (void)executeDownloadWithRequest:(NSMutableURLRequest *)request identifier:(NSString *)identifier url:(NSString *)url destination:(NSString *)destination metadata:(NSString *)metadata dataProtection:(NSString *)dataProtection {
    @synchronized (sharedLock) {
        DLog(identifier, @"[RNBackgroundDownloader] - [executeDownloadWithRequest]");
        [self sendDebugLog:@"executeDownloadWithRequest: creating download task" taskId:identifier];

        NSURLSessionDownloadTask __strong *task = [self createDownloadTaskWithRequest:request identifier:identifier];
        if (task == nil) {
            DLog(identifier, @"[RNBackgroundDownloader] - [Error] failed to create download task");
            [self sendDebugLog:@"executeDownloadWithRequest: ERROR - failed to create download task" taskId:identifier];
            [self emitDownloadFailed:identifier error:@"failed to create download task" errorCode:-1];
            return;
        }

        [self sendDebugLog:[NSString stringWithFormat:@"executeDownloadWithRequest: task created with taskIdentifier=%lu", (unsigned long)task.taskIdentifier] taskId:identifier];

        // Left by a paused or failed download with this id, which this one replaces
        [idToResumeDataMap removeObjectForKey:identifier];
        [self deleteResumeDataForTaskId:identifier];
        [idToUpdatedHeadersMap removeObjectForKey:identifier];

        RNBGDTaskConfig *taskConfig = [[RNBGDTaskConfig alloc] initWithDictionary: @{
            @"id": identifier,
            @"url": url,
            @"destination": destination,
            @"metadata": metadata
        }];
        // nil means "use the library default" when saving the file (see -nsFileProtectionFromKey:)
        taskConfig.dataProtection = dataProtection;
        taskConfig.allowsCellularAccess = request.allowsCellularAccess;

        [self setConfig:taskConfig forTask:task];
        [mmkv setData:[self serialize: taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
        // An earlier download with this id is no longer of interest
        [self dropFinishedDownload:identifier];

        self->idToTaskMap[identifier] = task;
        idToPercentMap[identifier] = @0.0;
        idToLastBytesMap[identifier] = @0;

        [task resume];
        [self sendDebugLog:@"executeDownloadWithRequest: task.resume() called" taskId:identifier];
    }
}

// Creates a download task on the current session. If the session has been
// invalidated (e.g. after a hot reload or a prior invalidateAndCancel),
// -downloadTaskWithRequest: raises:
//   "attempted to create a NSURLSessionDownloadTask in a session that has
//    been invalidated"
// In that case we recreate the background session and retry once.
// Must be called while holding sharedLock.
// See https://github.com/kesha-antonov/react-native-background-downloader/issues/157
- (NSURLSessionDownloadTask *)createDownloadTaskWithRequest:(NSMutableURLRequest *)request identifier:(NSString *)identifier {
    @try {
        return [urlSession downloadTaskWithRequest:request];
    } @catch (NSException *exception) {
        DLog(identifier, @"[RNBackgroundDownloader] - [createDownloadTask] session invalidated, recreating: %@", exception.reason);
        [self sendDebugLog:[NSString stringWithFormat:@"createDownloadTask: session invalidated, recreating (%@)", exception.reason] taskId:identifier];

        // Recreate the background session directly (do not call unregisterSession,
        // which would invalidateAndCancel and drop queued downloads).
        [self dropSharedSession:urlSession];
        urlSession = [self attachSession];
        isSessionActivated = YES;

        @try {
            return [urlSession downloadTaskWithRequest:request];
        } @catch (NSException *retryException) {
            DLog(identifier, @"[RNBackgroundDownloader] - [createDownloadTask] retry failed: %@", retryException.reason);
            [self sendDebugLog:[NSString stringWithFormat:@"createDownloadTask: retry failed (%@)", retryException.reason] taskId:identifier];
            return nil;
        }
    }
}

// Same recovery as -createDownloadTaskWithRequest:identifier:, for uploads:
// -uploadTaskWithRequest:fromFile: raises NSInvalidArgumentException when the
// session has been invalidated, so recreate the background session and retry once.
// Must be called while holding sharedLock.
// See https://github.com/kesha-antonov/react-native-background-downloader/issues/170
- (NSURLSessionUploadTask *)createUploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL identifier:(NSString *)identifier {
    @try {
        return [urlSession uploadTaskWithRequest:request fromFile:fileURL];
    } @catch (NSException *exception) {
        DLog(identifier, @"[RNBackgroundDownloader] - [createUploadTask] session invalidated, recreating: %@", exception.reason);
        [self sendDebugLog:[NSString stringWithFormat:@"createUploadTask: session invalidated, recreating (%@)", exception.reason] taskId:identifier];

        // Recreate the background session directly (do not call unregisterSession,
        // which would invalidateAndCancel and drop queued downloads).
        [self dropSharedSession:urlSession];
        urlSession = [self attachSession];
        isSessionActivated = YES;

        @try {
            return [urlSession uploadTaskWithRequest:request fromFile:fileURL];
        } @catch (NSException *retryException) {
            DLog(identifier, @"[RNBackgroundDownloader] - [createUploadTask] retry failed: %@", retryException.reason);
            [self sendDebugLog:[NSString stringWithFormat:@"createUploadTask: retry failed (%@)", retryException.reason] taskId:identifier];
            return nil;
        }
    }
}

// Emits downloadFailed so the JS task errors out instead of hanging when download
// setup fails before a task exists (bad params, bad destination, task creation failure).
- (void)emitDownloadFailed:(NSString *)identifier error:(NSString *)error errorCode:(NSInteger)errorCode {
    if (identifier == nil) {
        return;
    }
    NSDictionary *body = @{
        @"id": identifier,
        @"error": error ?: @"unknown error",
        @"errorCode": @(errorCode)
    };
#ifdef RCT_NEW_ARCH_ENABLED
    [self safeEmitEvent:@"onDownloadFailed" value:body];
#else
    [self sendEventWithName:@"downloadFailed" body:body];
#endif
}

// Emits uploadFailed so the JS task errors out instead of hanging when upload
// setup fails before a task exists (bad params, unreadable file, task creation failure).
- (void)emitUploadFailed:(NSString *)identifier error:(NSString *)error errorCode:(NSInteger)errorCode {
    if (identifier == nil) {
        return;
    }
    NSDictionary *body = @{
        @"id": identifier,
        @"error": error ?: @"unknown error",
        @"errorCode": @(errorCode)
    };
#ifdef RCT_NEW_ARCH_ENABLED
    [self safeEmitEvent:@"onUploadFailed" value:body];
#else
    [self sendEventWithName:@"uploadFailed" body:body];
#endif
}

- (void)pauseTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [pauseTask]");
    @try {
        @synchronized (sharedLock) {
            NSURLSessionDownloadTask *task = self->idToTaskMap[identifier];
            if (task != nil) {
                // Mark task as pausing IMMEDIATELY before cancellation to prevent race condition
                [idsToPauseSet addObject:identifier];
                [progressReports removeObjectForKey:identifier];
                DLog(identifier, @"[RNBackgroundDownloader] - [pauseTask] marking task as pausing: %@", identifier);

                [task cancelByProducingResumeData:^(NSData * _Nullable resumeData) {
                    @synchronized (self->sharedLock) {
                        if (resumeData != nil) {
                            self->idToResumeDataMap[identifier] = resumeData;
                            DLog(identifier, @"[RNBackgroundDownloader] - [pauseTask] stored resume data for %@", identifier);

                            // Save resume data to file and update task config with hasResumeData flag
                            RNBGDTaskConfig *taskConfig = self->taskToConfigMap[@(task.taskIdentifier)];
                            if (taskConfig) {
                                // Save resume data to file instead of storing in MMKV
                                [self saveResumeData:resumeData forTaskId:identifier];
                                taskConfig.hasResumeData = YES;
                                taskConfig.state = NSURLSessionTaskStateCanceling;
                                taskConfig.errorCode = -999;
                                [self->mmkv setData:[self serialize:self->taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                                DLog(identifier, @"[RNBackgroundDownloader] - [pauseTask] persisted resume data to file for %@", identifier);
                            }
                        } else {
                            DLog(identifier, @"[RNBackgroundDownloader] - [pauseTask] no resume data available for %@", identifier);
                        }
                        // Keep the identifier in idsToPauseSet until resume or stop is called
                    }
                    resolve(nil);
                }];
            } else {
                resolve(nil);
            }
        }
    } @catch (NSException *exception) {
        reject(@"ERR_PAUSE_TASK", exception.reason, nil);
    }
}

- (void)pauseTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self pauseTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(pauseTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self pauseTaskInternal:id resolve:resolve reject:reject];
}
#endif

// A request that downloads the whole file again: the task's own cellular setting and
// the given headers, minus any Range
- (NSMutableURLRequest *)freshRequestForConfig:(RNBGDTaskConfig *)taskConfig headers:(NSDictionary *)headers {
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:taskConfig.url]];
    request.allowsCellularAccess = taskConfig.allowsCellularAccess;
    for (NSString *headerKey in headers) {
        if ([headerKey caseInsensitiveCompare:@"Range"] == NSOrderedSame) {
            continue;
        }
        [request setValue:[headers valueForKey:headerKey] forHTTPHeaderField:headerKey];
    }
    [request setValue:taskConfig.id forHTTPHeaderField:@"configId"];
    return request;
}

- (void)resumeTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask]");
    @try {
        @synchronized (sharedLock) {
            [self lazyRegisterSession];

            // Remove from pause set when resuming
            [idsToPauseSet removeObject:identifier];

            NSData *resumeData = self->idToResumeDataMap[identifier];
            NSURLSessionDownloadTask *task = self->idToTaskMap[identifier];
            NSDictionary *updatedHeaders = idToUpdatedHeadersMap[identifier];

            // If no resume data in memory, try to load from file
            if (resumeData == nil) {
                RNBGDTaskConfig *taskConfig = [self findConfigById:identifier];
                if (taskConfig != nil && taskConfig.hasResumeData) {
                    resumeData = [self loadResumeDataForTaskId:identifier];
                    DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] loaded resume data from file for %@", identifier);
                }
            }

            if (resumeData != nil) {
                // Task was paused with resume data
                DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] resuming with resume data for %@", identifier);

                NSURLSessionDownloadTask *newTask = nil;

                // If updated headers are set, create a fresh request with Range header
                // This is needed when auth tokens change while paused
                if (updatedHeaders != nil && [updatedHeaders count] > 0) {
                    RNBGDTaskConfig *taskConfig = [self findConfigById:identifier];
                    if (taskConfig != nil) {
                        // Resume data carries the old headers and can't be changed, and a fresh
                        // task with a Range header saves only the remaining bytes as the whole
                        // file. So download the file again with the new headers.
                        DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] restarting with updated headers for %@", identifier);
                        newTask = [self createDownloadTaskWithRequest:[self freshRequestForConfig:taskConfig headers:updatedHeaders] identifier:identifier];
                        taskConfig.bytesDownloaded = 0;
                        // Progress thresholds compare with the last report, which was for the old transfer
                        idToPercentMap[identifier] = @0.0;
                        idToLastBytesMap[identifier] = @0;
                    } else {
                        newTask = [urlSession downloadTaskWithResumeData:resumeData];
                    }
                    // Clear updated headers after use
                    [idToUpdatedHeadersMap removeObjectForKey:identifier];
                } else {
                    newTask = [urlSession downloadTaskWithResumeData:resumeData];
                }

                if (newTask != nil) {
                    // Get the task config from the old task or find by id
                    RNBGDTaskConfig *taskConfig = nil;
                    if (task != nil) {
                        taskConfig = taskToConfigMap[@(task.taskIdentifier)];
                        [taskToConfigMap removeObjectForKey:@(task.taskIdentifier)];
                    } else {
                        // Task not in idToTaskMap, find config by id and remove old mapping
                        taskConfig = [self findConfigById:identifier];
                        if (taskConfig != nil) {
                            NSNumber *oldKey = [self findTaskKeyById:identifier];
                            if (oldKey != nil) {
                                [taskToConfigMap removeObjectForKey:oldKey];
                            }
                        }
                    }

                    // Update mappings with new task
                    if (taskConfig != nil) {
                        taskConfig.state = NSURLSessionTaskStateRunning;
                        taskConfig.errorCode = 0;
                        taskConfig.hasResumeData = NO; // Clear flag after resuming
                        [self setConfig:taskConfig forTask:newTask];
                        [mmkv setData:[self serialize: taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                    }

                    self->idToTaskMap[identifier] = newTask;
                    [self->idToResumeDataMap removeObjectForKey:identifier];
                    // Delete the resume data file after successful resume
                    [self deleteResumeDataForTaskId:identifier];
                    [newTask resume];
                } else {
                    [self emitDownloadFailed:identifier error:@"failed to create download task" errorCode:-1];
                }
            } else if (task != nil && task.state == NSURLSessionTaskStateSuspended) {
                // Task was suspended normally, just resume it
                DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] resuming suspended task for %@", identifier);
                RNBGDTaskConfig *taskConfig = taskToConfigMap[@(task.taskIdentifier)];
                if (taskConfig != nil) {
                    taskConfig.state = NSURLSessionTaskStateRunning;
                    taskConfig.errorCode = 0;
                }
                [task resume];
            } else {
                // Paused without resume data (the server doesn't support resuming), or the
                // paused task is gone: download the file again instead of staying paused forever
                RNBGDTaskConfig *taskConfig = [self findConfigById:identifier];
                if (taskConfig != nil) {
                    DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] no resume data, restarting %@", identifier);
                    NSDictionary *headers = updatedHeaders ?: task.originalRequest.allHTTPHeaderFields;
                    NSURLSessionDownloadTask *newTask = [self createDownloadTaskWithRequest:[self freshRequestForConfig:taskConfig headers:headers] identifier:identifier];
                    [idToUpdatedHeadersMap removeObjectForKey:identifier];
                    if (newTask != nil) {
                        NSNumber *oldKey = [self findTaskKeyById:identifier];
                        if (oldKey != nil) {
                            [taskToConfigMap removeObjectForKey:oldKey];
                        }
                        taskConfig.state = NSURLSessionTaskStateRunning;
                        taskConfig.errorCode = 0;
                        taskConfig.hasResumeData = NO;
                        taskConfig.bytesDownloaded = 0;
                        idToPercentMap[identifier] = @0.0;
                        idToLastBytesMap[identifier] = @0;
                        [self setConfig:taskConfig forTask:newTask];
                        [mmkv setData:[self serialize: taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                        self->idToTaskMap[identifier] = newTask;
                        [newTask resume];
                    } else {
                        [self emitDownloadFailed:identifier error:@"failed to create download task" errorCode:-1];
                    }
                } else {
                    DLog(identifier, @"[RNBackgroundDownloader] - [resumeTask] no task or resume data found for %@", identifier);
                }
            }
        }
        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_RESUME_TASK", exception.reason, nil);
    }
}

- (void)resumeTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self resumeTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(resumeTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self resumeTaskInternal:id resolve:resolve reject:reject];
}
#endif

- (void)stopTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [stopTask]");
    @try {
        @synchronized (sharedLock) {
            NSURLSessionDownloadTask *task = self->idToTaskMap[identifier];
            if (task != nil) {
                [task cancel];
                [self removeTaskFromMap:task];
            } else {
                // Task not in idToTaskMap, but may have persisted resume data
                // Find and remove from taskToConfigMap using helper method
                RNBGDTaskConfig *config = [self findConfigById:identifier];
                if (config != nil) {
                    config.hasResumeData = NO;
                    NSNumber *key = [self findTaskKeyById:identifier];
                    if (key != nil) {
                        [taskToConfigMap removeObjectForKey:key];
                        [mmkv setData:[self serialize:taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                    }
                }
            }
            [self->idToResumeDataMap removeObjectForKey:identifier];
            // Delete resume data file when stopping
            [self deleteResumeDataForTaskId:identifier];
            [idsToPauseSet removeObject:identifier];
            // Clean up any updated headers
            [idToUpdatedHeadersMap removeObjectForKey:identifier];
            // Drop any locked-deferred move staged for this task (#101)
            NSDictionary *pendingMove = pendingMoves[identifier];
            if (pendingMove != nil) {
                NSString *stagingPath = pendingMove[@"staging"];
                if (stagingPath != nil)
                    [[NSFileManager defaultManager] removeItemAtPath:stagingPath error:nil];
                [pendingMoves removeObjectForKey:identifier];
                [self persistPendingMoves];
            }
            [self dropFinishedDownload:identifier];
        }
        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_STOP_TASK", exception.reason, nil);
    }
}

- (void)stopTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self stopTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(stopTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self stopTaskInternal:id resolve:resolve reject:reject];
}
#endif

- (void)updateTaskHeadersInternal:(NSString *)identifier headers:(NSDictionary *)headers resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [updateTaskHeaders]");
    @try {
        @synchronized (sharedLock) {
            // Store updated headers for this task
            // These will be used when resuming instead of the headers from resume data
            if (headers != nil && [headers count] > 0) {
                idToUpdatedHeadersMap[identifier] = headers;
                DLog(identifier, @"[RNBackgroundDownloader] - [updateTaskHeaders] stored %lu headers for %@", (unsigned long)[headers count], identifier);
            } else {
                [idToUpdatedHeadersMap removeObjectForKey:identifier];
                DLog(identifier, @"[RNBackgroundDownloader] - [updateTaskHeaders] cleared headers for %@", identifier);
            }
        }
        resolve(@YES);
    } @catch (NSException *exception) {
        reject(@"ERR_UPDATE_HEADERS", exception.reason, nil);
    }
}

- (void)updateTaskHeaders:(NSString *)identifier headers:(NSDictionary *)headers resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self updateTaskHeadersInternal:identifier headers:headers resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(updateTaskHeaders:(NSString *)id headers:(NSDictionary *)headers resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self updateTaskHeadersInternal:id headers:headers resolve:resolve reject:reject];
}
#endif

- (void)completeHandler:(NSString *)jobId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(nil, @"[RNBackgroundDownloader] - [completeHandlerIOS]");
    @try {
        [[NSOperationQueue mainQueue] addOperationWithBlock:^{
            if (jobId != nil) {
                [idsAwaitingCompleteHandler removeObject:jobId];
            }
            callCompletionHandlerIfDone();
        }];

        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_COMPLETE_HANDLER", exception.reason, nil);
    }
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(completeHandler:(nonnull NSString *)jobId resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self completeHandler:jobId resolve:resolve reject:reject];
}
#endif

- (void)getExistingDownloadTasks:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(nil, @"[RNBackgroundDownloader] - [getExistingDownloadTasks]");
    [self sendDebugLog:@"getExistingDownloadTasks: starting" taskId:nil];
    [self lazyRegisterSession];

    // Defensive check: if session is nil, reject instead of hanging
    if (urlSession == nil) {
        [self sendDebugLog:@"getExistingDownloadTasks: ERROR - urlSession is nil" taskId:nil];
        reject(@"ERR_SESSION_NIL", @"URL session could not be initialized", nil);
        return;
    }

    [self sendDebugLog:@"getExistingDownloadTasks: calling getTasksWithCompletionHandler" taskId:nil];
    [urlSession getTasksWithCompletionHandler:^(NSArray<NSURLSessionDataTask *> * _Nonnull dataTasks, NSArray<NSURLSessionUploadTask *> * _Nonnull uploadTasks, NSArray<NSURLSessionDownloadTask *> * _Nonnull downloadTasks) {
        @synchronized (self->sharedLock) {
            @try {
                NSString *logMsg = [NSString stringWithFormat:@"getExistingDownloadTasks: found %lu download tasks", (unsigned long)downloadTasks.count];
                [self sendDebugLog:logMsg taskId:nil];

                // Wait for session tasks to stabilize after app restart. Only the first time:
                // this blocks the session's queue, and so every download's events, and apps
                // call this for every download they start, pause or stop
                if (!self->hasReconciledTasks) {
                    self->hasReconciledTasks = YES;
                    [NSThread sleepForTimeInterval:kTaskReconciliationDelay];
                }

                NSMutableArray *foundTasks = [[NSMutableArray alloc] init];
                NSMutableSet *processedIds = [[NSMutableSet alloc] init];

                // Phase 1: Process active download tasks from session
                for (NSURLSessionDownloadTask *task in downloadTasks) {
                    RNBGDTaskConfig *taskConfig = [self findAndReconcileTaskConfig:task];

                    if (taskConfig) {
                        NSURLSessionDownloadTask *mutableTask = task;
                        [self restoreTaskIfNeeded:&mutableTask];
                        if (mutableTask != task) {
                            // The replacement gets its own key below; drop the finished task's
                            [self->taskToConfigMap removeObjectForKey:@(task.taskIdentifier)];
                        }
                        [self updateTaskMappings:mutableTask config:taskConfig];
                        [foundTasks addObject:[self createTaskInfo:mutableTask config:taskConfig]];
                        [processedIds addObject:taskConfig.id];
                    } else {
                        [task cancel];
                    }
                }

                // Phase 2: Add paused tasks with resume data (not in active session)
                [self addPausedTasksToResults:foundTasks processedIds:processedIds];

                // Phase 3: Downloads that finished while JS wasn't listening. JS acknowledges
                // them (stopTask), which drops them
                for (NSDictionary *download in self->finishedDownloads.allValues) {
                    if ([processedIds containsObject:download[@"id"]]) {
                        continue;
                    }
                    [foundTasks addObject:@{
                        @"id": download[@"id"],
                        @"metadata": download[@"metadata"],
                        @"state": @(NSURLSessionTaskStateCompleted),
                        @"bytesDownloaded": download[@"bytes"],
                        @"bytesTotal": download[@"bytes"],
                        @"errorCode": [NSNull null]
                    }];
                    [processedIds addObject:download[@"id"]];
                }

                NSString *resultMsg = [NSString stringWithFormat:@"getExistingDownloadTasks: returning %lu tasks", (unsigned long)foundTasks.count];
                [self sendDebugLog:resultMsg taskId:nil];
                resolve(foundTasks);
            } @catch (NSException *exception) {
                [self sendDebugLog:[NSString stringWithFormat:@"getExistingDownloadTasks: ERROR - %@", exception.reason] taskId:nil];
                reject(@"ERR_GET_EXISTING_TASKS", exception.reason, nil);
            }
        }
    }];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(getExistingDownloadTasks: (RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self getExistingDownloadTasks:resolve reject:reject];
}
#endif

// RCTEventEmitter lifecycle methods - called when JS adds/removes listeners
- (void)startObserving {
    hasListeners = YES;
}

- (void)stopObserving {
    // Keep hasListeners = YES since downloads may still need to send events
    // and new listeners might be added later
}

// Event emitter methods required by TurboModule spec
- (void)addListener:(NSString *)eventName {
    // For TurboModules - also set hasListeners here
    hasListeners = YES;
}

- (void)removeListeners:(double)count {
    // Note: count represents how many listeners were removed
    // We keep hasListeners = YES since we don't track individual listener counts
    // and downloads may still need to send events
}

- (RNBGDTaskConfig *)findAndReconcileTaskConfig:(NSURLSessionDownloadTask *)task {
    // The task.taskIdentifier may change after app restart, so we use configId from headers
    NSString *configId = task.currentRequest.allHTTPHeaderFields[@"configId"];

    for (NSNumber *key in taskToConfigMap) {
        RNBGDTaskConfig *config = taskToConfigMap[key];
        if ([config.id isEqualToString:configId]) {
            return config;
        }
    }

    return nil;
}

- (void)restoreTaskIfNeeded:(NSURLSessionDownloadTask *__strong *)taskPtr {
    NSURLSessionDownloadTask *task = *taskPtr;

    // A suspended task can still be resumed as is (see -resumeTaskInternal:); only a
    // finished, incomplete one needs a replacement
    BOOL needsMoreData = task.countOfBytesReceived < task.countOfBytesExpectedToReceive;

    if (task.state == NSURLSessionTaskStateCompleted && needsMoreData) {
        NSData *resumeData = task.error.userInfo[NSURLSessionDownloadTaskResumeData];

        if (task.error.code == -999 && resumeData) {
            *taskPtr = [urlSession downloadTaskWithResumeData:resumeData];
        } else if (task.originalRequest != nil) {
            // The original request keeps the configId header, custom headers and cellular flag
            *taskPtr = [urlSession downloadTaskWithRequest:task.originalRequest];
        }
    }
}

- (void)updateTaskMappings:(NSURLSessionDownloadTask *)task config:(RNBGDTaskConfig *)taskConfig {
    NSNumber *percent = task.countOfBytesExpectedToReceive > 0
        ? @((float)task.countOfBytesReceived / (float)task.countOfBytesExpectedToReceive)
        : @0.0;

    taskConfig.reportedBegin = YES;
    taskConfig.bytesDownloaded = task.countOfBytesReceived;
    taskConfig.bytesTotal = task.countOfBytesExpectedToReceive;
    taskConfig.state = task.state;
    taskConfig.errorCode = task.error ? task.error.code : 0;

    [self setConfig:taskConfig forTask:task];
    idToTaskMap[taskConfig.id] = task;
    idToPercentMap[taskConfig.id] = percent;
    idToLastBytesMap[taskConfig.id] = @(task.countOfBytesReceived);
}

- (NSDictionary *)createTaskInfo:(NSURLSessionDownloadTask *)task config:(RNBGDTaskConfig *)taskConfig {
    return [self createTaskInfoFromConfig:taskConfig];
}

- (NSDictionary *)createTaskInfoFromConfig:(RNBGDTaskConfig *)taskConfig {
    return @{
        @"id": taskConfig.id,
        @"metadata": taskConfig.metadata,
        @"state": @(taskConfig.state),
        @"bytesDownloaded": @(taskConfig.bytesDownloaded),
        @"bytesTotal": @(taskConfig.bytesTotal),
        @"errorCode": taskConfig.errorCode ? @(taskConfig.errorCode) : [NSNull null]
    };
}

- (void)addPausedTasksToResults:(NSMutableArray *)foundTasks processedIds:(NSMutableSet *)processedIds {
    // First, add tasks with resume data in memory
    for (NSString *taskId in idToResumeDataMap) {
        if ([processedIds containsObject:taskId]) {
            continue;
        }

        RNBGDTaskConfig *taskConfig = [self findConfigById:taskId];
        if (taskConfig) {
            // Override state and errorCode for paused tasks
            taskConfig.state = NSURLSessionTaskStateCanceling;
            if (taskConfig.errorCode == 0) {
                taskConfig.errorCode = -999;
            }

            [foundTasks addObject:[self createTaskInfoFromConfig:taskConfig]];
            [processedIds addObject:taskId];
        }
    }

    // Also check for tasks with persisted resume data in taskToConfigMap (for app restarts)
    for (RNBGDTaskConfig *taskConfig in [taskToConfigMap allValues]) {
        if ([processedIds containsObject:taskConfig.id]) {
            continue;
        }

        // Check if this config has persisted resume data (paused before app restart)
        // hasResumeData flag indicates there's a file on disk
        if (taskConfig.hasResumeData) {
            // Load resume data from file to in-memory map for resumeTask to use
            NSData *resumeData = [self loadResumeDataForTaskId:taskConfig.id];
            if (resumeData != nil) {
                idToResumeDataMap[taskConfig.id] = resumeData;

                // Ensure state and errorCode are set correctly
                if (taskConfig.state != NSURLSessionTaskStateCanceling) {
                    taskConfig.state = NSURLSessionTaskStateCanceling;
                }
                if (taskConfig.errorCode == 0) {
                    taskConfig.errorCode = -999;
                }

                DLog(taskConfig.id, @"[RNBackgroundDownloader] - [addPausedTasksToResults] restored persisted paused task: %@", taskConfig.id);
                [foundTasks addObject:[self createTaskInfoFromConfig:taskConfig]];
                [processedIds addObject:taskConfig.id];
            } else {
                // Resume data file doesn't exist, clear the flag
                taskConfig.hasResumeData = NO;
                [mmkv setData:[self serialize:taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                DLog(taskConfig.id, @"[RNBackgroundDownloader] - [addPausedTasksToResults] resume data file not found for task: %@", taskConfig.id);
            }
        }
    }
}

- (RNBGDTaskConfig *)findConfigById:(NSString *)taskId {
    for (RNBGDTaskConfig *config in [taskToConfigMap allValues]) {
        if ([config.id isEqualToString:taskId]) {
            return config;
        }
    }
    return nil;
}

- (NSNumber *)findTaskKeyById:(NSString *)taskId {
    for (NSNumber *key in [taskToConfigMap allKeys]) {
        RNBGDTaskConfig *config = taskToConfigMap[key];
        if ([config.id isEqualToString:taskId]) {
            return key;
        }
    }
    return nil;
}

#pragma mark - Resume data file storage helpers

// Get the directory for storing resume data files
- (NSURL *)resumeDataDirectory {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *cachesDir = [[fileManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *resumeDataDir = [cachesDir URLByAppendingPathComponent:@"RNBGDResumeData" isDirectory:YES];

    // Create directory if it doesn't exist
    if (![fileManager fileExistsAtPath:resumeDataDir.path]) {
        [fileManager createDirectoryAtURL:resumeDataDir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    return resumeDataDir;
}

// Get the file URL for a task's resume data
- (NSURL *)resumeDataFileURLForTaskId:(NSString *)taskId {
    return [[self resumeDataDirectory] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.resumedata", taskId]];
}

// Save resume data to file
- (BOOL)saveResumeData:(NSData *)resumeData forTaskId:(NSString *)taskId {
    if (resumeData == nil || taskId == nil) {
        return NO;
    }

    NSURL *fileURL = [self resumeDataFileURLForTaskId:taskId];
    NSError *error = nil;
    // Resume data embeds the request with its headers: keep it encrypted at rest while still
    // writable when a network drop saves it on a locked device
    BOOL success = [resumeData writeToURL:fileURL
                                  options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                                    error:&error];

    if (!success) {
        DLog(taskId, @"[RNBackgroundDownloader] - [saveResumeData] failed to save resume data: %@", error.localizedDescription);
    } else {
        DLog(taskId, @"[RNBackgroundDownloader] - [saveResumeData] saved resume data to file (%lu bytes)", (unsigned long)resumeData.length);
    }

    return success;
}

// Load resume data from file
- (NSData *)loadResumeDataForTaskId:(NSString *)taskId {
    if (taskId == nil) {
        return nil;
    }

    NSURL *fileURL = [self resumeDataFileURLForTaskId:taskId];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    if (![fileManager fileExistsAtPath:fileURL.path]) {
        DLog(taskId, @"[RNBackgroundDownloader] - [loadResumeData] no resume data file found");
        return nil;
    }

    NSError *error = nil;
    NSData *resumeData = [NSData dataWithContentsOfURL:fileURL options:0 error:&error];

    if (error) {
        DLog(taskId, @"[RNBackgroundDownloader] - [loadResumeData] failed to load resume data: %@", error.localizedDescription);
        return nil;
    }

    DLog(taskId, @"[RNBackgroundDownloader] - [loadResumeData] loaded resume data from file (%lu bytes)", (unsigned long)resumeData.length);
    return resumeData;
}

// Delete resume data file
- (void)deleteResumeDataForTaskId:(NSString *)taskId {
    if (taskId == nil) {
        return;
    }

    NSURL *fileURL = [self resumeDataFileURLForTaskId:taskId];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    if ([fileManager fileExistsAtPath:fileURL.path]) {
        NSError *error = nil;
        [fileManager removeItemAtURL:fileURL error:&error];
        if (error) {
            DLog(taskId, @"[RNBackgroundDownloader] - [deleteResumeData] failed to delete resume data: %@", error.localizedDescription);
        } else {
            DLog(taskId, @"[RNBackgroundDownloader] - [deleteResumeData] deleted resume data file");
        }
    }
}

#ifdef RCT_NEW_ARCH_ENABLED
#pragma mark - Safe event emission (New Architecture)

// Safely emit an event, queuing it if the TurboModule event emitter callback
// has not been registered yet. This prevents std::bad_function_call crashes
// when NSURLSession delegate callbacks fire before JS has registered listeners
// (e.g., background session delivering completions from a prior app session).
- (void)safeEmitEvent:(NSString *)eventName value:(id)value {
    [self trackTerminalEvent:eventName body:value];
    @synchronized (pendingEmitEvents) {
        if (isInvalidated) {
            return;
        }
        if (_eventEmitterCallback) {
            _eventEmitterCallback(std::string([eventName UTF8String]), value);
        } else {
            [pendingEmitEvents addObject:@{@"name": eventName, @"value": value}];
        }
    }
}

- (void)setEventEmitterCallback:(EventEmitterCallbackWrapper *)eventEmitterCallbackWrapper {
    @synchronized (pendingEmitEvents) {
        [super setEventEmitterCallback:eventEmitterCallbackWrapper];

        // Flush any events that arrived before the callback was set
        for (NSDictionary *event in pendingEmitEvents) {
            _eventEmitterCallback(std::string([event[@"name"] UTF8String]), event[@"value"]);
        }
        [pendingEmitEvents removeAllObjects];
    }
}

// React Native calls this on a reload and waits for it, then destroys the C++ module. This
// instance lives on as the session's target until the next one is created, and up to React
// Native 0.87 the callback holds a raw reference to the C++ module, so it must not be called
// again. The lock also waits for an event being sent right now.
// The session is left alone: invalidating it would cancel every transfer.
- (void)invalidate {
    @synchronized (pendingEmitEvents) {
        isInvalidated = YES;
        _eventEmitterCallback = nullptr;
        [pendingEmitEvents removeAllObjects];
    }
}
#endif

#pragma mark - NSURLSessionDelegate methods

- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error {
    // Set before the session was invalidated, so they're safe to read here. Signal before
    // taking the lock: -lazyRegisterSession may be holding it while it waits for this.
    dispatch_semaphore_t invalidated = replacedSessionInvalidated;
    if (session != replacedSession || invalidated == nil) {
        return;
    }
    DLog(nil, @"[RNBackgroundDownloader] - [didBecomeInvalidWithError] replaced session invalidated");
    dispatch_semaphore_signal(invalidated);
    // Create its replacement now, unless something needed the session first
    [self lazyRegisterSession];
}

#pragma mark - NSURLSessionDownloadDelegate methods
- (void)URLSession:(nonnull NSURLSession *)session downloadTask:(nonnull NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(nonnull NSURL *)location {
    @synchronized (sharedLock) {
        RNBGDTaskConfig *taskConfig = [self configForTask:downloadTask];
        if (!taskConfig) {
            [self sendDebugLog:@"didFinishDownloadingToURL: no taskConfig found" taskId:nil];
            return;
        }

        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didFinishDownloadingToURL]");
        [self sendDebugLog:@"didFinishDownloadingToURL: download finished" taskId:taskConfig.id];

        NSError *error = [self getServerError:downloadTask];
        BOOL deferred = NO;
        if (!error) {
            [self saveFile:taskConfig downloadURL:location bytesDownloaded:downloadTask.countOfBytesReceived bytesTotal:downloadTask.countOfBytesExpectedToReceive error:&error deferred:&deferred];
        }

        // Drop any buffered progress for this task so it cannot arrive in JS after downloadComplete
        [progressReports removeObjectForKey:taskConfig.id];

        if (deferred) {
            // The device was locked and the file couldn't be moved to its destination yet.
            // The bytes are staged and the move (and the downloadComplete event) will happen
            // once protected data becomes available. Do not emit complete/failed now. See #101.
            [self sendDebugLog:@"didFinishDownloadingToURL: move deferred until device unlock" taskId:taskConfig.id];
            [self removeTaskFromMap:downloadTask];
            return;
        }

        if (error) {
            [self sendDebugLog:[NSString stringWithFormat:@"didFinishDownloadingToURL: error - %@", error.localizedDescription] taskId:taskConfig.id];
        } else {
            [self keepFinishedDownload:taskConfig.id metadata:taskConfig.metadata bytes:@(downloadTask.countOfBytesReceived)];
        }

        [self sendDownloadCompletionEvent:taskConfig task:downloadTask error:error];

        [self removeTaskFromMap:downloadTask];
    }
}

// Kept until JS has it: the download may have finished while the app wasn't running.
// Must hold sharedLock
- (void)keepFinishedDownload:(NSString *)identifier metadata:(NSString *)metadata bytes:(NSNumber *)bytes {
    finishedDownloads[identifier] = @{
        @"id": identifier,
        @"metadata": metadata ?: @"{}",
        @"bytes": bytes ?: @0
    };
    [self persistFinishedDownloads];
}

// Must hold sharedLock
- (void)dropFinishedDownload:(NSString *)identifier {
    if (identifier != nil && finishedDownloads[identifier] != nil) {
        [finishedDownloads removeObjectForKey:identifier];
        [self persistFinishedDownloads];
    }
}

- (void)persistFinishedDownloads {
    [self persistDownloadRecords:finishedDownloads forKey:FINISHED_DOWNLOADS_KEY];
}

- (void)sendDownloadCompletionEvent:(RNBGDTaskConfig *)taskConfig task:(NSURLSessionDownloadTask *)task error:(NSError *)error {
    if (error) {
#ifdef RCT_NEW_ARCH_ENABLED
        [self safeEmitEvent:@"onDownloadFailed" value:@{
            @"id": taskConfig.id,
            @"error": [error localizedDescription],
            @"errorCode": @(error.code)
        }];
#else
        [self sendEventWithName:@"downloadFailed" body:@{
            @"id": taskConfig.id,
            @"error": [error localizedDescription],
            @"errorCode": @(error.code)
        }];
#endif
    } else {
        // Where -saveFile: put it, which differs from the stored path after an app update
        NSString *location = [self currentPathForDestination:taskConfig.destination] ?: taskConfig.destination;
#ifdef RCT_NEW_ARCH_ENABLED
        [self safeEmitEvent:@"onDownloadComplete" value:@{
            @"id": taskConfig.id,
            @"location": location,
            @"bytesDownloaded": @(task.countOfBytesReceived),
            @"bytesTotal": @(task.countOfBytesExpectedToReceive)
        }];
#else
        [self sendEventWithName:@"downloadComplete" body:@{
            @"id": taskConfig.id,
            @"location": location,
            @"bytesDownloaded": @(task.countOfBytesReceived),
            @"bytesTotal": @(task.countOfBytesExpectedToReceive)
        }];
#endif
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didResumeAtOffset:(int64_t)fileOffset expectedbytesTotal:(int64_t)expectedbytesTotal {
    @synchronized (sharedLock) {
        RNBGDTaskConfig *taskConfig = [self configForTask:downloadTask];
        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didResumeAtOffset]");
    }
}

- (void)URLSession:(NSURLSession *)session
    downloadTask:(NSURLSessionDownloadTask *)downloadTask
    didWriteData:(int64_t)bytesDownloaded
    totalBytesWritten:(int64_t)bytesTotalWritten
    totalBytesExpectedToWrite:(int64_t)bytesTotalExpectedToWrite
{
    @synchronized (sharedLock) {
        RNBGDTaskConfig *taskConfig = [self configForTask:downloadTask];
        if (!taskConfig) {
            return;
        }

        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didWriteData]");

        idToLastDataAt[taskConfig.id] = [NSDate date];
        [idToNetworkResumeCount removeObjectForKey:taskConfig.id];

        [self reportBeginIfNeeded:taskConfig downloadTask:downloadTask expectedBytes:bytesTotalExpectedToWrite];
        [self updateProgressIfNeeded:taskConfig bytesWritten:bytesTotalWritten bytesTotal:bytesTotalExpectedToWrite];
        [self flushProgressReportsIfNeeded];
    }
}

- (void)reportBeginIfNeeded:(RNBGDTaskConfig *)taskConfig downloadTask:(NSURLSessionDownloadTask *)task expectedBytes:(int64_t)expectedBytes {
    if (taskConfig.reportedBegin) {
        return;
    }

    // Safely extract response headers - may be nil if response is not an HTTP response
    NSDictionary *responseHeaders = nil;
    if ([task.response isKindOfClass:[NSHTTPURLResponse class]]) {
        responseHeaders = ((NSHTTPURLResponse *)task.response).allHeaderFields;
    }
    // Use empty dictionary if headers are nil to prevent NSDictionary nil insertion crash
    if (responseHeaders == nil) {
        responseHeaders = @{};
    }
#ifdef RCT_NEW_ARCH_ENABLED
    [self safeEmitEvent:@"onDownloadBegin" value:@{
        @"id": taskConfig.id,
        @"expectedBytes": @(expectedBytes),
        @"headers": responseHeaders
    }];
#else
    [self sendEventWithName:@"downloadBegin" body:@{
        @"id": taskConfig.id,
        @"expectedBytes": @(expectedBytes),
        @"headers": responseHeaders
    }];
#endif
    taskConfig.reportedBegin = YES;
}

- (void)updateProgressIfNeeded:(RNBGDTaskConfig *)taskConfig bytesWritten:(int64_t)bytesWritten bytesTotal:(int64_t)bytesTotal {
    // Data already in flight when the app paused the task
    if ([idsToPauseSet containsObject:taskConfig.id]) {
        return;
    }
    NSNumber *prevPercent = idToPercentMap[taskConfig.id] ?: @0.0;
    NSNumber *prevBytes = idToLastBytesMap[taskConfig.id] ?: @0;
    float currentPercent = bytesTotal > 0 ? (float)bytesWritten / (float)bytesTotal : 0.0;

    // Check if we should report progress based on percentage OR bytes threshold
    BOOL percentThresholdMet = currentPercent - [prevPercent floatValue] > kProgressReportThreshold;
    // Only check bytes threshold if progressMinBytes > 0
    BOOL bytesThresholdMet = progressMinBytes > 0 && (bytesWritten - [prevBytes longLongValue] >= progressMinBytes);

    // Report progress if either threshold is met, or if total bytes unknown (for realtime streams)
    if (percentThresholdMet || bytesThresholdMet || bytesTotal <= 0) {
        progressReports[taskConfig.id] = @{
            @"id": taskConfig.id,
            @"bytesDownloaded": @(bytesWritten),
            @"bytesTotal": @(bytesTotal)
        };
        idToPercentMap[taskConfig.id] = @(currentPercent);
        idToLastBytesMap[taskConfig.id] = @(bytesWritten);
        taskConfig.bytesDownloaded = bytesWritten;
        taskConfig.bytesTotal = bytesTotal;
    }
}

- (void)flushProgressReportsIfNeeded {
    if (progressReports.count == 0) {
        return;
    }

    NSDate *now = [NSDate date];
    if ([now timeIntervalSinceDate:lastProgressReportedAt] > progressInterval) {
#ifdef RCT_NEW_ARCH_ENABLED
        [self safeEmitEvent:@"onDownloadProgress" value:[progressReports allValues]];
#else
        [self sendEventWithName:@"downloadProgress" body:[progressReports allValues]];
#endif
        lastProgressReportedAt = now;
        [progressReports removeAllObjects];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    @synchronized (sharedLock) {
        // Check if this is an upload task first
        RNBGDUploadTaskConfig *uploadTaskConfig = [self uploadConfigForTask:task];
        if (uploadTaskConfig) {
            [self handleUploadCompletion:task error:error];
            return;
        }

        RNBGDTaskConfig *taskConfig = [self configForTask:task];

        if (!error || !taskConfig) {
            if (taskConfig) {
                [self sendDebugLog:@"didCompleteWithError: completed without error" taskId:taskConfig.id];
            }
            return;
        }

        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] error: %@", error);
        [self sendDebugLog:[NSString stringWithFormat:@"didCompleteWithError: error code=%ld, %@", (long)error.code, error.localizedDescription] taskId:taskConfig.id];

        // Cancelled to be restarted after a stall (-restartStalledDownloads:)
        if ([idsBeingRestarted containsObject:taskConfig.id]) {
            return;
        }

        // NSURLErrorCancelled (-999) is used for paused or cancelled tasks
        // Extract resume data first before checking isPausedTask
        NSData *resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData];

        // Cut off by the network (timeout, lost connection): continue from the resume data
        // the system handed over, as it does itself for a stall, instead of failing the task.
        // Bounded, as a server that always cuts it off would loop
        if (resumeData != nil && [self isNetworkFailure:error]) {
            NSInteger resumes = [idToNetworkResumeCount[taskConfig.id] integerValue];
            if (resumes < kMaxNetworkResumes && [self continueTask:task config:taskConfig resumeData:resumeData]) {
                idToNetworkResumeCount[taskConfig.id] = @(resumes + 1);
                DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] network failure, continuing (%ld)", (long)resumes + 1);
                return;
            }
        }

        // Check if this task was intentionally paused (marked in idsToPauseSet)
        BOOL wasIntentionallyPaused = [idsToPauseSet containsObject:taskConfig.id];
        BOOL hasResumeData = resumeData != nil;
        BOOL isPausedTask = (error.code == NSURLErrorCancelled && (wasIntentionallyPaused || hasResumeData));

        if (isPausedTask) {
            taskConfig.errorCode = error.code;

            // Store resume data so we can resume the download later. Persist it too, as
            // -pauseTaskInternal: does: a cancel the app didn't ask for (e.g. the system
            // cancelling the task) would otherwise lose it on the next launch
            if (taskConfig.id && resumeData) {
                idToResumeDataMap[taskConfig.id] = resumeData;
                [self saveResumeData:resumeData forTaskId:taskConfig.id];
                taskConfig.hasResumeData = YES;
            }
            taskConfig.state = NSURLSessionTaskStateCanceling;
            [mmkv setData:[self serialize:taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
            DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] task was paused, ignoring error for %@", taskConfig.id);
            return;
        }

        // Not a pause - remove from pause set if it was there (cleanup on failure)
        [idsToPauseSet removeObject:taskConfig.id];

        // Fallback: certain servers return -1015 (NSURLErrorCannotDecodeRawData) on resumed tasks.
        // Instead of failing permanently, attempt ONE fresh retry without resume data.
        if (error.code == NSURLErrorCannotDecodeRawData && ![decodeErrorRetriedIds containsObject:taskConfig.id]) {
            [decodeErrorRetriedIds addObject:taskConfig.id];
            DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] attempting fresh retry after decode error");

            // Build a fresh request replicating original headers
            NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:taskConfig.url]];
            // Keep the original request's cellular access
            request.allowsCellularAccess = taskConfig.allowsCellularAccess;
            // Reapply original request headers if available (including our internal identifier header)
            NSDictionary *originalHeaders = task.originalRequest.allHTTPHeaderFields;
            if (originalHeaders != nil) {
                for (NSString *headerKey in originalHeaders) {
                    [request setValue:[originalHeaders valueForKey:headerKey] forHTTPHeaderField:headerKey];
                }
            }
            [request setValue:taskConfig.id forHTTPHeaderField:@"configId"]; // ensure config id header

            // Remove old mapping keyed by previous task identifier
            [taskToConfigMap removeObjectForKey:@(task.taskIdentifier)];

            NSURLSessionDownloadTask *newTask = [urlSession downloadTaskWithRequest:request];
            if (newTask != nil) {
                // Reset task state for fresh attempt
                taskConfig.state = NSURLSessionTaskStateRunning;
                taskConfig.errorCode = 0;
                taskConfig.bytesDownloaded = 0;
                taskConfig.bytesTotal = 0;
                [self setConfig:taskConfig forTask:newTask];
                [mmkv setData:[self serialize: taskToConfigMap] forKey:ID_TO_CONFIG_MAP_KEY];
                idToTaskMap[taskConfig.id] = newTask;
                idToPercentMap[taskConfig.id] = @0.0;
                idToLastBytesMap[taskConfig.id] = @0;
                [newTask resume];
                DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] fresh retry started");
                return; // Do not emit failure yet
            } else {
                DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didCompleteWithError] fresh retry creation failed");
            }
        }

        // Handle failure
#ifdef RCT_NEW_ARCH_ENABLED
        [self safeEmitEvent:@"onDownloadFailed" value:@{
            @"id": taskConfig.id,
            @"error": [error localizedDescription],
            @"errorCode": @(error.code)
        }];
#else
        [self sendEventWithName:@"downloadFailed" body:@{
            @"id": taskConfig.id,
            @"error": [error localizedDescription],
            @"errorCode": @(error.code)
        }];
#endif
        [self removeTaskFromMap:task];
        if (resumeData != nil) {
            [self keepFailedTask:task config:taskConfig resumeData:resumeData];
        }
    }
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    DLog(nil, @"[RNBackgroundDownloader] - [URLSessionDidFinishEventsForBackgroundURLSession]");
    // Queued after the ids of the events just sent (-trackTerminalEvent:body:), so they count
    dispatch_async(dispatch_get_main_queue(), ^{
        backgroundEventsFinished = YES;
        callCompletionHandlerIfDone();
    });
}

// Remembers a task whose done or failed event is sent during a background launch: the
// completion handler waits until JS passes it to completeHandler
- (void)trackTerminalEvent:(NSString *)eventName body:(id)body {
    static NSSet<NSString *> *terminalEvents;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        terminalEvents = [NSSet setWithArray:@[
            @"downloadComplete", @"downloadFailed", @"uploadComplete", @"uploadFailed",
            @"onDownloadComplete", @"onDownloadFailed", @"onUploadComplete", @"onUploadFailed",
        ]];
    });
    NSString *identifier = [body isKindOfClass:[NSDictionary class]] ? body[@"id"] : nil;
    if (identifier == nil || ![terminalEvents containsObject:eventName]) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (storedCompletionHandler != nil) {
            [idsAwaitingCompleteHandler addObject:identifier];
        }
    });
}

#pragma mark - Upload methods

- (void)removeUploadTaskFromMap:(NSURLSessionTask *)task {
    @synchronized (sharedLock) {
        NSNumber *taskId = @(task.taskIdentifier);
        RNBGDUploadTaskConfig *taskConfig = uploadTaskToConfigMap[taskId];
        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [removeUploadTaskFromMap]");

        [uploadTaskToConfigMap removeObjectForKey:taskId];
        [mmkv setData:[self serializeUploadConfig:uploadTaskToConfigMap] forKey:ID_TO_UPLOAD_CONFIG_MAP_KEY];

        if (taskConfig) {
            [idToUploadTaskMap removeObjectForKey:taskConfig.id];
            [idToUploadPercentMap removeObjectForKey:taskConfig.id];
            [idToUploadLastBytesMap removeObjectForKey:taskConfig.id];
            [uploadProgressReports removeObjectForKey:taskConfig.id];
        }
    }
}

#ifdef RCT_NEW_ARCH_ENABLED
- (void)upload:(JS::NativeRNBackgroundDownloader::SpecUploadOptions &)options {
    NSString *identifier = options.id_();
    DLog(identifier, @"[RNBackgroundDownloader] - [upload]");
    NSString *url = options.url();
    NSString *source = options.source();
    NSString *method = options.method() ? options.method() : @"POST";
    NSString *metadata = options.metadata() ? options.metadata() : @"";
    NSDictionary *headers = options.headers() ? (NSDictionary *)options.headers() : nil;
    NSString *fieldName = options.fieldName() ? options.fieldName() : nil;
    NSString *mimeType = options.mimeType() ? options.mimeType() : nil;
    NSDictionary *parameters = options.parameters() ? (NSDictionary *)options.parameters() : nil;
    BOOL allowsCellularAccess = options.isAllowedOverMetered();
    NSMutableArray<NSString *> *partUrls = nil;
    if (options.partUrls().has_value()) {
        auto urls = options.partUrls().value();
        partUrls = [NSMutableArray arrayWithCapacity:urls.size()];
        for (size_t i = 0; i < urls.size(); i++) {
            [partUrls addObject:urls[i]];
        }
    }
    long long partSize = options.partSize().has_value() ? (long long)options.partSize().value() : 0;

    if (options.progressInterval().has_value()) {
        progressInterval = options.progressInterval().value() / 1000.0;
        [mmkv setFloat:progressInterval forKey:PROGRESS_INTERVAL_KEY];
    }

    if (options.progressMinBytes().has_value()) {
        progressMinBytes = (int64_t)options.progressMinBytes().value();
        [mmkv setInt64:progressMinBytes forKey:PROGRESS_MIN_BYTES_KEY];
    }
#else
RCT_EXPORT_METHOD(upload:(NSDictionary *)options) {
    NSString *identifier = options[@"id"];
    DLog(identifier, @"[RNBackgroundDownloader] - [upload]");
    NSString *url = options[@"url"];
    NSString *source = options[@"source"];
    NSString *method = options[@"method"] ?: @"POST";
    NSString *metadata = options[@"metadata"] ?: @"";
    NSDictionary *headers = options[@"headers"];
    NSString *fieldName = options[@"fieldName"];
    NSString *mimeType = options[@"mimeType"];
    NSDictionary *parameters = options[@"parameters"];
    NSNumber *isAllowedOverMetered = options[@"isAllowedOverMetered"];
    BOOL allowsCellularAccess = isAllowedOverMetered == nil || [isAllowedOverMetered boolValue];
    NSArray<NSString *> *partUrls = [options[@"partUrls"] isKindOfClass:[NSArray class]] ? options[@"partUrls"] : nil;
    long long partSize = [options[@"partSize"] isKindOfClass:[NSNumber class]] ? [options[@"partSize"] longLongValue] : 0;

    NSNumber *progressIntervalScope = options[@"progressInterval"];
    if (progressIntervalScope) {
        progressInterval = [progressIntervalScope intValue] / 1000.0;
        [mmkv setFloat:progressInterval forKey:PROGRESS_INTERVAL_KEY];
    }

    NSNumber *progressMinBytesScope = options[@"progressMinBytes"];
    if (progressMinBytesScope) {
        progressMinBytes = [progressMinBytesScope longLongValue];
        [mmkv setInt64:progressMinBytes forKey:PROGRESS_MIN_BYTES_KEY];
    }
#endif

    DLog(identifier, @"[RNBackgroundDownloader] - [upload] url %@ source %@ method %@", url, source, method);
    if (identifier == nil || url == nil || source == nil) {
        DLog(identifier, @"[RNBackgroundDownloader] - [Error] id, url and source must be set");
        [self emitUploadFailed:identifier error:@"id, url and source must be set" errorCode:-1];
        return;
    }

    if (partUrls != nil) {
        [self startPartUpload:identifier
                       source:source
                     partUrls:partUrls
                     partSize:partSize
                       method:method
                     metadata:metadata
                      headers:headers
                     mimeType:mimeType
         allowsCellularAccess:allowsCellularAccess];
        return;
    }

    @try {
        @synchronized (sharedLock) {
            // A new upload with this id replaces a finished one's kept response
            [self dropFinishedUpload:identifier];
            [self sendDebugLog:@"upload: calling lazyRegisterSession" taskId:identifier];
            [self lazyRegisterSession];

            // Normalize file:// source paths so NSFileManager / fileURLWithPath get a plain path
            if ([source hasPrefix:@"file://"]) {
                NSString *sourcePath = [NSURL URLWithString:source].path;
                if (sourcePath == nil) {
                    // URLWithString rejects unencoded paths (e.g. containing spaces)
                    sourcePath = [[source substringFromIndex:@"file://".length] stringByRemovingPercentEncoding];
                }
                if (sourcePath != nil) {
                    source = sourcePath;
                }
            }

            NSURL *requestURL = [NSURL URLWithString:url];
            if (requestURL == nil) {
                DLog(identifier, @"[RNBackgroundDownloader] - [Error] invalid url: %@", url);
                [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"invalid url: %@", url] errorCode:NSURLErrorBadURL];
                return;
            }

            // Get file info
            NSURL *fileURL = [NSURL fileURLWithPath:source];
            NSError *fileError;
            NSDictionary *fileAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:source error:&fileError];
            if (fileError) {
                DLog(identifier, @"[RNBackgroundDownloader] - [Error] Could not read file: %@", fileError.localizedDescription);
                [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"Could not read file: %@", fileError.localizedDescription] errorCode:NSURLErrorFileDoesNotExist];
                return;
            }
            unsigned long long fileSize = [fileAttrs fileSize];

            // Create request
            NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:requestURL];
            request.HTTPMethod = method;
            request.allowsCellularAccess = allowsCellularAccess;
            [request setValue:identifier forHTTPHeaderField:@"uploadConfigId"];

            // Add custom headers
            if (headers != nil) {
                for (NSString *headerKey in headers) {
                    [request setValue:[headers valueForKey:headerKey] forHTTPHeaderField:headerKey];
                }
            }

            // Determine if we need multipart
            BOOL useMultipart = (parameters != nil && parameters.count > 0) || fieldName != nil;

            RNBGDUploadTaskConfig *taskConfig = [[RNBGDUploadTaskConfig alloc] initWithDictionary:@{
                @"id": identifier,
                @"url": url,
                @"source": source,
                @"method": method,
                @"metadata": metadata,
                @"fieldName": fieldName ?: [NSNull null],
                @"mimeType": mimeType ?: [NSNull null],
                @"parameters": parameters ?: [NSNull null]
            }];
            taskConfig.bytesTotal = fileSize;

            NSURLSessionUploadTask *uploadTask;

            if (useMultipart) {
                // Create multipart form data
                NSString *boundary = [[NSUUID UUID] UUIDString];
                [request setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] forHTTPHeaderField:@"Content-Type"];

                // Build multipart body
                NSMutableData *body = [NSMutableData data];

                // Add parameters
                if (parameters != nil) {
                    for (NSString *key in parameters) {
                        [body appendData:[[NSString stringWithFormat:@"--%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
                        [body appendData:[[NSString stringWithFormat:@"Content-Disposition: form-data; name=\"%@\"\r\n\r\n", key] dataUsingEncoding:NSUTF8StringEncoding]];
                        [body appendData:[[NSString stringWithFormat:@"%@\r\n", parameters[key]] dataUsingEncoding:NSUTF8StringEncoding]];
                    }
                }

                // Add file
                NSString *filename = [source lastPathComponent];
                NSString *contentType = mimeType ?: @"application/octet-stream";

                NSString *multipartFieldName = fieldName ?: @"file";
                [body appendData:[[NSString stringWithFormat:@"--%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:[[NSString stringWithFormat:@"Content-Disposition: form-data; name=\"%@\"; filename=\"%@\"\r\n", multipartFieldName, filename] dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:[[NSString stringWithFormat:@"Content-Type: %@\r\n\r\n", contentType] dataUsingEncoding:NSUTF8StringEncoding]];

                // The file can disappear between the attributes check above and this
                // read (TOCTOU); appendData:nil would raise NSInvalidArgumentException
                NSData *fileData = [NSData dataWithContentsOfFile:source];
                if (fileData == nil) {
                    DLog(identifier, @"[RNBackgroundDownloader] - [Error] Could not read file: %@", source);
                    [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"Could not read file: %@", source] errorCode:NSURLErrorCannotOpenFile];
                    return;
                }
                [body appendData:fileData];
                [body appendData:[@"\r\n" dataUsingEncoding:NSUTF8StringEncoding]];

                // End boundary
                [body appendData:[[NSString stringWithFormat:@"--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

                // Write body to temp file for background upload
                NSString *tempPath = [self multipartTempPathForUploadId:identifier];
                // A full copy of the user's file plus form fields: encrypted at rest, still
                // readable by the background session while the device is locked
                if (![body writeToFile:tempPath
                               options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                                 error:nil]) {
                    DLog(identifier, @"[RNBackgroundDownloader] - [Error] Could not write multipart body to temp file");
                    [self emitUploadFailed:identifier error:@"Could not write multipart body to temp file" errorCode:NSURLErrorCannotWriteToFile];
                    return;
                }
                NSURL *tempFileURL = [NSURL fileURLWithPath:tempPath];

                taskConfig.bytesTotal = body.length;
                uploadTask = [self createUploadTaskWithRequest:request fromFile:tempFileURL identifier:identifier];
            } else {
                // Simple file upload
                if (mimeType) {
                    [request setValue:mimeType forHTTPHeaderField:@"Content-Type"];
                }
                uploadTask = [self createUploadTaskWithRequest:request fromFile:fileURL identifier:identifier];
            }

            if (uploadTask == nil) {
                DLog(identifier, @"[RNBackgroundDownloader] - [Error] failed to create upload task");
                [self removeMultipartTempFileForUploadId:identifier];
                [self emitUploadFailed:identifier error:@"failed to create upload task" errorCode:-1];
                return;
            }

            uploadTaskToConfigMap[@(uploadTask.taskIdentifier)] = taskConfig;
            [mmkv setData:[self serializeUploadConfig:uploadTaskToConfigMap] forKey:ID_TO_UPLOAD_CONFIG_MAP_KEY];

            idToUploadTaskMap[identifier] = uploadTask;
            idToUploadPercentMap[identifier] = @0.0;
            idToUploadLastBytesMap[identifier] = @0;

            [uploadTask resume];
        }
    } @catch (NSException *exception) {
        DLog(identifier, @"[RNBackgroundDownloader] - [upload] error: %@", exception.reason);
        [self sendDebugLog:[NSString stringWithFormat:@"upload: ERROR - %@", exception.reason] taskId:identifier];
        [self emitUploadFailed:identifier error:exception.reason errorCode:-1];
    }
}

#pragma mark - Uploads in parts (partUrls)

- (void)persistUploadConfigs {
    [mmkv setData:[self serializeUploadConfig:uploadTaskToConfigMap] forKey:ID_TO_UPLOAD_CONFIG_MAP_KEY];
}

- (void)persistFinishedUploads {
    [mmkv setData:[self serializeUploadConfig:(NSMutableDictionary *)finishedUploads] forKey:FINISHED_UPLOADS_KEY];
}

// Must hold sharedLock
- (void)dropFinishedUpload:(NSString *)identifier {
    if (identifier != nil && finishedUploads[identifier] != nil) {
        [finishedUploads removeObjectForKey:identifier];
        [self persistFinishedUploads];
    }
}

// Response headers with lowercased names, so JS reads responseHeaders.etag on both platforms
- (NSDictionary<NSString *, NSString *> *)lowercasedHeadersOfResponse:(NSURLResponse *)response {
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
        return headers;
    }
    [((NSHTTPURLResponse *)response).allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if ([key isKindOfClass:[NSString class]]) {
            headers[[(NSString *)key lowercaseString]] = [value isKindOfClass:[NSString class]] ? value : [value description];
        }
    }];
    return headers;
}

- (NSString *)normalizedSourcePath:(NSString *)source {
    if (![source hasPrefix:@"file://"]) {
        return source;
    }
    NSString *path = [NSURL URLWithString:source].path;
    if (path == nil) {
        // URLWithString rejects unencoded paths (e.g. containing spaces)
        path = [[source substringFromIndex:@"file://".length] stringByRemovingPercentEncoding];
    }
    return path ?: source;
}

// A background session uploads only from a file, so each part is copied out of the source
- (NSString *)partTempPathForUploadId:(NSString *)identifier index:(NSUInteger)index {
    NSString *safeId = [identifier stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"RNBGD-upload-%@.part-%lu", safeId, (unsigned long)index]];
}

- (void)removePartTempFilesForUploadId:(NSString *)identifier count:(NSUInteger)count {
    for (NSUInteger index = 0; index < count; index++) {
        [[NSFileManager defaultManager] removeItemAtPath:[self partTempPathForUploadId:identifier index:index] error:nil];
    }
}

// Copies [offset, offset + length) of the source in chunks, so a big file isn't read into memory
- (BOOL)copyRangeOfFile:(NSString *)source offset:(long long)offset length:(long long)length toPath:(NSString *)path {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    [fileManager removeItemAtPath:path error:nil];
    // Holds a slice of the user's file: encrypted at rest, still readable by the
    // background session while the device is locked
    if (![fileManager createFileAtPath:path contents:nil attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}]) {
        return NO;
    }
    NSFileHandle *input = [NSFileHandle fileHandleForReadingAtPath:source];
    NSFileHandle *output = [NSFileHandle fileHandleForWritingAtPath:path];
    BOOL copied = input != nil && output != nil && [input seekToOffset:(unsigned long long)offset error:nil];
    long long remaining = length;
    while (copied && remaining > 0) {
        @autoreleasepool {
            NSData *chunk = [input readDataUpToLength:(NSUInteger)MIN(remaining, (long long)kPartCopyChunkBytes) error:nil];
            if (chunk.length == 0 || ![output writeData:chunk error:nil]) {
                copied = NO;
            } else {
                remaining -= chunk.length;
            }
        }
    }
    [input closeAndReturnError:nil];
    [output closeAndReturnError:nil];
    if (!copied) {
        [fileManager removeItemAtPath:path error:nil];
    }
    return copied;
}

- (void)startPartUpload:(NSString *)identifier
                 source:(NSString *)source
               partUrls:(NSArray<NSString *> *)partUrls
               partSize:(long long)partSize
                 method:(NSString *)method
               metadata:(NSString *)metadata
                headers:(NSDictionary *)headers
               mimeType:(NSString *)mimeType
   allowsCellularAccess:(BOOL)allowsCellularAccess {
    source = [self normalizedSourcePath:source];

    NSError *fileError = nil;
    NSDictionary *fileAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:source error:&fileError];
    if (fileError) {
        [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"Could not read file: %@", fileError.localizedDescription] errorCode:NSURLErrorFileDoesNotExist];
        return;
    }
    long long fileSize = (long long)[fileAttrs fileSize];

    NSArray<NSArray<NSNumber *> *> *ranges = [RNBGDUploadTaskConfig partRangesForFileSize:fileSize partCount:partUrls.count partSize:partSize];
    if (ranges == nil) {
        NSString *sizeNote = partSize > 0 ? [NSString stringWithFormat:@" of %lld bytes", partSize] : @"";
        [self emitUploadFailed:identifier
                         error:[NSString stringWithFormat:@"The file (%lld bytes) can't be split into %lu parts%@", fileSize, (unsigned long)partUrls.count, sizeNote]
                     errorCode:-1];
        return;
    }
    for (NSString *partUrl in partUrls) {
        if (![partUrl isKindOfClass:[NSString class]] || [NSURL URLWithString:partUrl] == nil) {
            [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"invalid url: %@", partUrl] errorCode:NSURLErrorBadURL];
            return;
        }
    }

    @synchronized (sharedLock) {
        // A new upload with this id replaces a finished one's kept response
        [self dropFinishedUpload:identifier];
    }

    // Outside the lock: copying a big file takes a while, and session callbacks need it
    for (NSUInteger index = 0; index < ranges.count; index++) {
        if (![self copyRangeOfFile:source
                            offset:[ranges[index][0] longLongValue]
                            length:[ranges[index][1] longLongValue]
                            toPath:[self partTempPathForUploadId:identifier index:index]]) {
            [self removePartTempFilesForUploadId:identifier count:index];
            [self emitUploadFailed:identifier error:[NSString stringWithFormat:@"Could not copy part %lu of the file", (unsigned long)index + 1] errorCode:NSURLErrorCannotWriteToFile];
            return;
        }
    }

    @try {
        @synchronized (sharedLock) {
            [self lazyRegisterSession];

            RNBGDUploadTaskConfig *taskConfig = [[RNBGDUploadTaskConfig alloc] initWithDictionary:@{
                @"id": identifier,
                @"url": partUrls.firstObject,
                @"source": source,
                @"method": method,
                @"metadata": metadata,
                @"mimeType": mimeType ?: [NSNull null],
                @"partUrls": partUrls,
                @"partSize": @(partSize)
            }];
            taskConfig.bytesTotal = fileSize;

            NSMutableArray<NSURLSessionUploadTask *> *tasks = [NSMutableArray arrayWithCapacity:partUrls.count];
            NSMutableDictionary<NSNumber *, NSNumber *> *partIndexByTask = [NSMutableDictionary dictionary];
            for (NSUInteger index = 0; index < partUrls.count; index++) {
                NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:partUrls[index]]];
                request.HTTPMethod = method;
                request.allowsCellularAccess = allowsCellularAccess;
                for (NSString *headerKey in headers) {
                    [request setValue:[headers valueForKey:headerKey] forHTTPHeaderField:headerKey];
                }
                // Raw body, no multipart wrapping
                [request setValue:mimeType ?: @"application/octet-stream" forHTTPHeaderField:@"Content-Type"];

                NSURL *partFile = [NSURL fileURLWithPath:[self partTempPathForUploadId:identifier index:index]];
                NSURLSessionUploadTask *task = [self createUploadTaskWithRequest:request fromFile:partFile identifier:identifier];
                if (task == nil) {
                    for (NSURLSessionUploadTask *created in tasks) {
                        [created cancel];
                    }
                    [self removePartTempFilesForUploadId:identifier count:partUrls.count];
                    [self emitUploadFailed:identifier error:@"failed to create upload task" errorCode:-1];
                    return;
                }
                partIndexByTask[@(task.taskIdentifier)] = @(index);
                [tasks addObject:task];
            }
            taskConfig.partIndexByTask = partIndexByTask;

            for (NSURLSessionUploadTask *task in tasks) {
                uploadTaskToConfigMap[@(task.taskIdentifier)] = taskConfig;
            }
            [self persistUploadConfigs];
            idToUploadPartTasks[identifier] = tasks;
            idToUploadPercentMap[identifier] = @0.0;
            idToUploadLastBytesMap[identifier] = @0;

            for (NSURLSessionUploadTask *task in tasks) {
                [task resume];
            }
        }
    } @catch (NSException *exception) {
        DLog(identifier, @"[RNBackgroundDownloader] - [startPartUpload] error: %@", exception.reason);
        [self removePartTempFilesForUploadId:identifier count:partUrls.count];
        [self emitUploadFailed:identifier error:exception.reason errorCode:-1];
    }
}

// Bytes sent so far across the parts: accepted parts in full, running ones as far as they got.
// Must hold sharedLock
- (long long)bytesSentForPartUpload:(RNBGDUploadTaskConfig *)taskConfig {
    long long sent = 0;
    for (NSDictionary *result in taskConfig.partResults.allValues) {
        sent += [result[@"bytes"] longLongValue];
    }
    for (NSNumber *taskKey in taskConfig.partIndexByTask) {
        sent += [uploadPartBytesSent[taskKey] longLongValue];
    }
    return sent;
}

// Must hold sharedLock
- (void)forgetPartUploadTasks:(RNBGDUploadTaskConfig *)taskConfig cancel:(BOOL)cancel {
    for (NSNumber *taskKey in taskConfig.partIndexByTask) {
        [uploadTaskToConfigMap removeObjectForKey:taskKey];
        [uploadPartBytesSent removeObjectForKey:taskKey];
        [uploadResponseDataByTask removeObjectForKey:taskKey];
    }
    if (cancel) {
        // Their completion finds no config any more and is ignored
        for (NSURLSessionUploadTask *task in idToUploadPartTasks[taskConfig.id]) {
            [task cancel];
        }
    }
    [idToUploadPartTasks removeObjectForKey:taskConfig.id];
    [idToUploadPercentMap removeObjectForKey:taskConfig.id];
    [idToUploadLastBytesMap removeObjectForKey:taskConfig.id];
    [uploadProgressReports removeObjectForKey:taskConfig.id];
    [idsToUploadPauseSet removeObject:taskConfig.id];
    [self removePartTempFilesForUploadId:taskConfig.id count:taskConfig.partUrls.count];
    [self persistUploadConfigs];
}

// Any part that isn't accepted fails the whole upload. Must hold sharedLock
- (void)failPartUpload:(RNBGDUploadTaskConfig *)taskConfig error:(NSString *)error errorCode:(NSInteger)errorCode {
    DLog(taskConfig.id, @"[RNBackgroundDownloader] - [failPartUpload] %@", error);
    [self forgetPartUploadTasks:taskConfig cancel:YES];
    [self emitUploadFailed:taskConfig.id error:error errorCode:errorCode];
}

// Must hold sharedLock
- (void)handlePartCompletion:(NSURLSessionTask *)task config:(RNBGDUploadTaskConfig *)taskConfig responseData:(NSData *)responseData error:(NSError *)error {
    NSNumber *taskKey = @(task.taskIdentifier);
    NSNumber *index = taskConfig.partIndexByTask[taskKey];
    if (index == nil) {
        return;
    }
    if (error) {
        [self failPartUpload:taskConfig error:error.localizedDescription errorCode:error.code];
        return;
    }

    NSInteger responseCode = [task.response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
    NSString *responseBody = responseData != nil ? ([[NSString alloc] initWithData:responseData encoding:NSUTF8StringEncoding] ?: @"") : @"";
    NSUInteger partNumber = index.unsignedIntegerValue + 1;
    if (responseCode < 200 || responseCode >= 300) {
        [self failPartUpload:taskConfig
                       error:[NSString stringWithFormat:@"Part %lu failed: HTTP %ld - %@", (unsigned long)partNumber, (long)responseCode, responseBody]
                   errorCode:responseCode];
        return;
    }

    NSArray<NSArray<NSNumber *> *> *ranges = [RNBGDUploadTaskConfig partRangesForFileSize:taskConfig.bytesTotal
                                                                                 partCount:taskConfig.partUrls.count
                                                                                  partSize:taskConfig.partSize];
    NSMutableDictionary<NSNumber *, NSDictionary *> *results = [taskConfig.partResults mutableCopy] ?: [NSMutableDictionary dictionary];
    results[index] = @{
        @"partNumber": @(partNumber),
        @"responseCode": @(responseCode),
        @"responseBody": responseBody,
        @"responseHeaders": [self lowercasedHeadersOfResponse:task.response],
        @"bytes": ranges[index.unsignedIntegerValue][1]
    };
    taskConfig.partResults = results;

    NSMutableDictionary<NSNumber *, NSNumber *> *partIndexByTask = [taskConfig.partIndexByTask mutableCopy];
    [partIndexByTask removeObjectForKey:taskKey];
    taskConfig.partIndexByTask = partIndexByTask;
    [uploadTaskToConfigMap removeObjectForKey:taskKey];
    [uploadPartBytesSent removeObjectForKey:taskKey];
    [idToUploadPartTasks[taskConfig.id] removeObject:(NSURLSessionUploadTask *)task];
    // Free the copy as soon as its part is in
    [[NSFileManager defaultManager] removeItemAtPath:[self partTempPathForUploadId:taskConfig.id index:index.unsignedIntegerValue] error:nil];

    if (results.count < taskConfig.partUrls.count) {
        [self persistUploadConfigs];
        return;
    }

    // Every part is in
    NSArray<NSDictionary *> *parts = [taskConfig orderedPartResults];
    NSDictionary *last = parts.lastObject;
    taskConfig.responseCode = [last[@"responseCode"] integerValue];
    taskConfig.responseBody = last[@"responseBody"];
    taskConfig.responseHeaders = last[@"responseHeaders"];
    taskConfig.bytesUploaded = taskConfig.bytesTotal;
    taskConfig.state = NSURLSessionTaskStateCompleted;
    [self forgetPartUploadTasks:taskConfig cancel:NO];
    finishedUploads[taskConfig.id] = taskConfig;
    [self persistFinishedUploads];

    [self emitUploadComplete:taskConfig.id
                responseCode:taskConfig.responseCode
                responseBody:taskConfig.responseBody
             responseHeaders:taskConfig.responseHeaders
                       parts:parts
               bytesUploaded:taskConfig.bytesTotal
                  bytesTotal:taskConfig.bytesTotal];
}

- (void)emitUploadComplete:(NSString *)identifier
              responseCode:(NSInteger)responseCode
              responseBody:(NSString *)responseBody
           responseHeaders:(NSDictionary *)responseHeaders
                     parts:(nullable NSArray<NSDictionary *> *)parts
             bytesUploaded:(long long)bytesUploaded
                bytesTotal:(long long)bytesTotal {
    NSMutableDictionary *body = [@{
        @"id": identifier,
        @"responseCode": @(responseCode),
        @"responseBody": responseBody ?: @"",
        @"responseHeaders": responseHeaders ?: @{},
        @"bytesUploaded": @(bytesUploaded),
        @"bytesTotal": @(bytesTotal)
    } mutableCopy];
    if (parts != nil) {
        body[@"parts"] = parts;
    }
#ifdef RCT_NEW_ARCH_ENABLED
    [self safeEmitEvent:@"onUploadComplete" value:body];
#else
    [self sendEventWithName:@"uploadComplete" body:body];
#endif
}

// The tasks of an upload: one, or one per part. Must hold sharedLock
- (NSArray<NSURLSessionUploadTask *> *)uploadTasksForId:(NSString *)identifier {
    NSArray<NSURLSessionUploadTask *> *parts = idToUploadPartTasks[identifier];
    if (parts != nil) {
        return [parts copy];
    }
    NSURLSessionUploadTask *task = idToUploadTaskMap[identifier];
    return task != nil ? @[task] : @[];
}

- (void)pauseUploadTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [pauseUploadTask]");
    @try {
        @synchronized (sharedLock) {
            NSArray<NSURLSessionUploadTask *> *tasks = [self uploadTasksForId:identifier];
            if (tasks.count > 0) {
                [idsToUploadPauseSet addObject:identifier];
                for (NSURLSessionUploadTask *task in tasks) {
                    [task suspend];
                }
                DLog(identifier, @"[RNBackgroundDownloader] - [pauseUploadTask] suspended upload task: %@", identifier);
            }
        }
        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_PAUSE_UPLOAD_TASK", exception.reason, nil);
    }
}

- (void)pauseUploadTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self pauseUploadTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(pauseUploadTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self pauseUploadTaskInternal:id resolve:resolve reject:reject];
}
#endif

- (void)resumeUploadTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [resumeUploadTask]");
    @try {
        @synchronized (sharedLock) {
            [self lazyRegisterSession];
            [idsToUploadPauseSet removeObject:identifier];

            BOOL resumed = NO;
            for (NSURLSessionUploadTask *task in [self uploadTasksForId:identifier]) {
                if (task.state == NSURLSessionTaskStateSuspended) {
                    [task resume];
                    resumed = YES;
                }
            }
            if (resumed) {
                DLog(identifier, @"[RNBackgroundDownloader] - [resumeUploadTask] resumed upload task: %@", identifier);
            } else {
                DLog(identifier, @"[RNBackgroundDownloader] - [resumeUploadTask] no suspended upload task found for %@", identifier);
            }
        }
        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_RESUME_UPLOAD_TASK", exception.reason, nil);
    }
}

- (void)resumeUploadTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self resumeUploadTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(resumeUploadTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self resumeUploadTaskInternal:id resolve:resolve reject:reject];
}
#endif

- (void)stopUploadTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(identifier, @"[RNBackgroundDownloader] - [stopUploadTask]");
    @try {
        @synchronized (sharedLock) {
            NSURLSessionUploadTask *task = idToUploadTaskMap[identifier];
            RNBGDUploadTaskConfig *partConfig = nil;
            for (RNBGDUploadTaskConfig *config in uploadTaskToConfigMap.allValues) {
                if (config.partUrls != nil && [config.id isEqualToString:identifier]) {
                    partConfig = config;
                    break;
                }
            }
            if (partConfig != nil) {
                [self forgetPartUploadTasks:partConfig cancel:YES];
            } else if (task != nil) {
                [task cancel];
                [self removeUploadTaskFromMap:task];
            } else {
                // A config restored after a relaunch with no live task: remove it, or it's
                // listed by getExistingUploadTasks on every launch
                for (NSNumber *key in [uploadTaskToConfigMap allKeys]) {
                    RNBGDUploadTaskConfig *config = uploadTaskToConfigMap[key];
                    if ([config.id isEqualToString:identifier]) {
                        [uploadTaskToConfigMap removeObjectForKey:key];
                    }
                }
                [mmkv setData:[self serializeUploadConfig:uploadTaskToConfigMap] forKey:ID_TO_UPLOAD_CONFIG_MAP_KEY];
            }
            [idsToUploadPauseSet removeObject:identifier];
            [self removeMultipartTempFileForUploadId:identifier];
            // Also how JS acknowledges a finished upload's response
            [self dropFinishedUpload:identifier];
        }
        resolve(nil);
    } @catch (NSException *exception) {
        reject(@"ERR_STOP_UPLOAD_TASK", exception.reason, nil);
    }
}

- (void)stopUploadTask:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [self stopUploadTaskInternal:identifier resolve:resolve reject:reject];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(stopUploadTask:(NSString *)id resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self stopUploadTaskInternal:id resolve:resolve reject:reject];
}
#endif

- (void)getExistingUploadTasks:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    DLog(nil, @"[RNBackgroundDownloader] - [getExistingUploadTasks]");
    [self lazyRegisterSession];

    if (urlSession == nil) {
        reject(@"ERR_SESSION_NIL", @"URL session could not be initialized", nil);
        return;
    }

    [urlSession getTasksWithCompletionHandler:^(NSArray<NSURLSessionDataTask *> * _Nonnull dataTasks, NSArray<NSURLSessionUploadTask *> * _Nonnull uploadTasks, NSArray<NSURLSessionDownloadTask *> * _Nonnull downloadTasks) {
        @synchronized (self->sharedLock) {
            @try {
                NSMutableArray *foundTasks = [[NSMutableArray alloc] init];
                NSMutableSet *processedIds = [[NSMutableSet alloc] init];

                // Phase 1: Process active upload tasks from session
                [self->idToUploadPartTasks removeAllObjects];
                for (NSURLSessionUploadTask *task in uploadTasks) {
                    RNBGDUploadTaskConfig *taskConfig = [self uploadConfigForTask:task];

                    if (taskConfig && taskConfig.partUrls != nil) {
                        // One upload, several part tasks: listed once, with the bytes of all parts
                        NSMutableArray *partTasks = self->idToUploadPartTasks[taskConfig.id];
                        if (partTasks == nil) {
                            partTasks = [NSMutableArray array];
                            self->idToUploadPartTasks[taskConfig.id] = partTasks;
                        }
                        [partTasks addObject:task];
                        self->uploadPartBytesSent[@(task.taskIdentifier)] = @(task.countOfBytesSent);
                        if ([processedIds containsObject:taskConfig.id]) {
                            continue;
                        }
                        [processedIds addObject:taskConfig.id];
                        taskConfig.state = task.state;
                        [foundTasks addObject:taskConfig.id];
                        continue;
                    }

                    if (taskConfig) {
                        taskConfig.state = task.state;
                        taskConfig.bytesUploaded = task.countOfBytesSent;
                        taskConfig.bytesTotal = task.countOfBytesExpectedToSend;

                        NSDictionary *taskInfo = @{
                            @"id": taskConfig.id,
                            @"metadata": taskConfig.metadata,
                            @"state": @(taskConfig.state),
                            @"bytesUploaded": @(taskConfig.bytesUploaded),
                            @"bytesTotal": @(taskConfig.bytesTotal),
                            @"errorCode": taskConfig.errorCode ? @(taskConfig.errorCode) : [NSNull null]
                        };
                        [foundTasks addObject:taskInfo];
                        [processedIds addObject:taskConfig.id];
                        self->idToUploadTaskMap[taskConfig.id] = task;
                    } else {
                        [task cancel];
                    }
                }

                // Part uploads were held back above until every part task was counted
                for (NSUInteger i = 0; i < foundTasks.count; i++) {
                    if (![foundTasks[i] isKindOfClass:[NSString class]]) {
                        continue;
                    }
                    RNBGDUploadTaskConfig *taskConfig = nil;
                    for (RNBGDUploadTaskConfig *config in self->uploadTaskToConfigMap.allValues) {
                        if ([config.id isEqualToString:foundTasks[i]]) {
                            taskConfig = config;
                            break;
                        }
                    }
                    taskConfig.bytesUploaded = [self bytesSentForPartUpload:taskConfig];
                    foundTasks[i] = @{
                        @"id": taskConfig.id,
                        @"metadata": taskConfig.metadata,
                        @"state": @(taskConfig.state),
                        @"bytesUploaded": @(taskConfig.bytesUploaded),
                        @"bytesTotal": @(taskConfig.bytesTotal),
                        @"errorCode": [NSNull null]
                    };
                }

                // Phase 2: Add persisted upload configs that are not active (for app restart recovery)
                // Uploads cannot truly resume like downloads, but we preserve their metadata
                // so the user can restart them
                for (RNBGDUploadTaskConfig *taskConfig in [self->uploadTaskToConfigMap allValues]) {
                    if ([processedIds containsObject:taskConfig.id]) {
                        continue;
                    }

                    // Mark as suspended since the upload task doesn't exist in session anymore
                    taskConfig.state = NSURLSessionTaskStateSuspended;

                    NSDictionary *taskInfo = @{
                        @"id": taskConfig.id,
                        @"metadata": taskConfig.metadata,
                        @"state": @(taskConfig.state),
                        @"bytesUploaded": @(taskConfig.bytesUploaded),
                        @"bytesTotal": @(taskConfig.bytesTotal),
                        @"errorCode": taskConfig.errorCode ? @(taskConfig.errorCode) : [NSNull null]
                    };
                    [foundTasks addObject:taskInfo];
                    [processedIds addObject:taskConfig.id];
                    DLog(taskConfig.id, @"[RNBackgroundDownloader] - [getExistingUploadTasks] restored persisted upload task: %@", taskConfig.id);
                }

                // Phase 3: Uploads that finished while JS wasn't listening, with their response.
                // JS acknowledges them (stopUploadTask), which drops them
                for (RNBGDUploadTaskConfig *taskConfig in self->finishedUploads.allValues) {
                    if ([processedIds containsObject:taskConfig.id]) {
                        continue;
                    }
                    NSMutableDictionary *taskInfo = [@{
                        @"id": taskConfig.id,
                        @"metadata": taskConfig.metadata,
                        @"state": @(NSURLSessionTaskStateCompleted),
                        @"bytesUploaded": @(taskConfig.bytesTotal),
                        @"bytesTotal": @(taskConfig.bytesTotal),
                        @"errorCode": [NSNull null],
                        @"responseCode": @(taskConfig.responseCode),
                        @"responseBody": taskConfig.responseBody ?: @"",
                        @"responseHeaders": taskConfig.responseHeaders ?: @{}
                    } mutableCopy];
                    if (taskConfig.partUrls != nil) {
                        taskInfo[@"parts"] = [taskConfig orderedPartResults];
                    }
                    [foundTasks addObject:taskInfo];
                    [processedIds addObject:taskConfig.id];
                }

                resolve(foundTasks);
            } @catch (NSException *exception) {
                reject(@"ERR_GET_EXISTING_UPLOAD_TASKS", exception.reason, nil);
            }
        }
    }];
}

#ifndef RCT_NEW_ARCH_ENABLED
RCT_EXPORT_METHOD(getExistingUploadTasks:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
    [self getExistingUploadTasks:resolve reject:reject];
}
#endif

#pragma mark - NSURLSessionTaskDelegate for uploads

// Progress tracking for uploads
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didSendBodyData:(int64_t)bytesSent totalBytesSent:(int64_t)totalBytesSent totalBytesExpectedToSend:(int64_t)totalBytesExpectedToSend {
    @synchronized (sharedLock) {
        RNBGDUploadTaskConfig *taskConfig = [self uploadConfigForTask:task];
        if (!taskConfig) {
            return;
        }

        // An upload in parts reports the sum of its parts against the file size
        if (taskConfig.partUrls != nil) {
            uploadPartBytesSent[@(task.taskIdentifier)] = @(totalBytesSent);
            totalBytesSent = [self bytesSentForPartUpload:taskConfig];
            totalBytesExpectedToSend = taskConfig.bytesTotal;
        }

        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [didSendBodyData] %lld/%lld", totalBytesSent, totalBytesExpectedToSend);

        // Report begin if needed
        if (!taskConfig.reportedBegin) {
            taskConfig.reportedBegin = YES;
#ifdef RCT_NEW_ARCH_ENABLED
            [self safeEmitEvent:@"onUploadBegin" value:@{
                @"id": taskConfig.id,
                @"expectedBytes": @(totalBytesExpectedToSend)
            }];
#else
            [self sendEventWithName:@"uploadBegin" body:@{
                @"id": taskConfig.id,
                @"expectedBytes": @(totalBytesExpectedToSend)
            }];
#endif
        }

        // Update progress, unless the app has paused the upload
        if ([idsToUploadPauseSet containsObject:taskConfig.id]) {
            return;
        }
        NSNumber *prevPercent = idToUploadPercentMap[taskConfig.id] ?: @0.0;
        NSNumber *prevBytes = idToUploadLastBytesMap[taskConfig.id] ?: @0;
        float currentPercent = totalBytesExpectedToSend > 0 ? (float)totalBytesSent / (float)totalBytesExpectedToSend : 0.0;

        BOOL percentThresholdMet = currentPercent - [prevPercent floatValue] > kProgressReportThreshold;
        BOOL bytesThresholdMet = progressMinBytes > 0 && (totalBytesSent - [prevBytes longLongValue] >= progressMinBytes);

        if (percentThresholdMet || bytesThresholdMet || totalBytesExpectedToSend <= 0) {
            uploadProgressReports[taskConfig.id] = @{
                @"id": taskConfig.id,
                @"bytesUploaded": @(totalBytesSent),
                @"bytesTotal": @(totalBytesExpectedToSend)
            };
            idToUploadPercentMap[taskConfig.id] = @(currentPercent);
            idToUploadLastBytesMap[taskConfig.id] = @(totalBytesSent);
            taskConfig.bytesUploaded = totalBytesSent;
            taskConfig.bytesTotal = totalBytesExpectedToSend;
        }

        // Flush progress reports if needed
        if (uploadProgressReports.count > 0) {
            NSDate *now = [NSDate date];
            if ([now timeIntervalSinceDate:lastUploadProgressReportedAt] > progressInterval) {
#ifdef RCT_NEW_ARCH_ENABLED
                [self safeEmitEvent:@"onUploadProgress" value:[uploadProgressReports allValues]];
#else
                [self sendEventWithName:@"uploadProgress" body:[uploadProgressReports allValues]];
#endif
                lastUploadProgressReportedAt = now;
                [uploadProgressReports removeAllObjects];
            }
        }
    }
}

#pragma mark - NSURLSessionDataDelegate for upload response

// Handle response data for uploads
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    @synchronized (sharedLock) {
        // Upload tasks are also data tasks when receiving response
        RNBGDUploadTaskConfig *taskConfig = [self uploadConfigForTask:dataTask];
        if (!taskConfig) {
            return;
        }

        // Per task: the parts of an upload receive their responses at the same time
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *responseData = uploadResponseDataByTask[taskKey];
        if (responseData == nil) {
            responseData = [[NSMutableData alloc] init];
            uploadResponseDataByTask[taskKey] = responseData;
        }
        // The body goes to JS as one string: cap it, so a hostile or broken server
        // can't run the app (or its background relaunch) out of memory
        NSUInteger room = kMaxUploadResponseBytes > responseData.length
            ? kMaxUploadResponseBytes - responseData.length : 0;
        if (room > 0) {
            [responseData appendData:data.length > room ? [data subdataWithRange:NSMakeRange(0, room)] : data];
        }
    }
}

// Handle upload completion (override the existing method to also handle uploads)
// Multipart bodies are written to a temp file named after the upload, so it can be
// removed once the upload is over without persisting its path
- (NSString *)multipartTempPathForUploadId:(NSString *)identifier {
    NSString *safeId = [identifier stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"RNBGD-upload-%@.multipart", safeId]];
}

- (void)removeMultipartTempFileForUploadId:(NSString *)identifier {
    if (identifier == nil) {
        return;
    }
    [[NSFileManager defaultManager] removeItemAtPath:[self multipartTempPathForUploadId:identifier] error:nil];
}

- (void)handleUploadCompletion:(NSURLSessionTask *)task error:(NSError *)error {
    @synchronized (sharedLock) {
        RNBGDUploadTaskConfig *taskConfig = [self uploadConfigForTask:task];
        if (!taskConfig) {
            return;
        }

        if (error) {
            // Check if intentionally paused
            if (error.code == NSURLErrorCancelled && [idsToUploadPauseSet containsObject:taskConfig.id]) {
                DLog(taskConfig.id, @"[RNBackgroundDownloader] - upload was paused, ignoring error");
                return;
            }
        }

        NSNumber *taskKey = @(task.taskIdentifier);
        NSData *responseData = uploadResponseDataByTask[taskKey];
        [uploadResponseDataByTask removeObjectForKey:taskKey];

        if (taskConfig.partUrls != nil) {
            [self handlePartCompletion:task config:taskConfig responseData:responseData error:error];
            return;
        }

        // The upload is over (failed or done); a paused one returned above and keeps its body
        [self removeMultipartTempFileForUploadId:taskConfig.id];

        if (error) {
            DLog(taskConfig.id, @"[RNBackgroundDownloader] - [handleUploadCompletion] error: %@", error);
#ifdef RCT_NEW_ARCH_ENABLED
            [self safeEmitEvent:@"onUploadFailed" value:@{
                @"id": taskConfig.id,
                @"error": [error localizedDescription],
                @"errorCode": @(error.code)
            }];
#else
            [self sendEventWithName:@"uploadFailed" body:@{
                @"id": taskConfig.id,
                @"error": [error localizedDescription],
                @"errorCode": @(error.code)
            }];
#endif
        } else {
            // Upload succeeded
            NSInteger responseCode = 0;
            if ([task.response isKindOfClass:[NSHTTPURLResponse class]]) {
                responseCode = ((NSHTTPURLResponse *)task.response).statusCode;
            }

            NSString *responseBody = @"";
            if (responseData) {
                responseBody = [[NSString alloc] initWithData:responseData encoding:NSUTF8StringEncoding] ?: @"";
            }
            NSDictionary *responseHeaders = [self lowercasedHeadersOfResponse:task.response];

            // Kept until JS has it: the upload may have finished while the app wasn't running
            taskConfig.responseCode = responseCode;
            taskConfig.responseBody = responseBody;
            taskConfig.responseHeaders = responseHeaders;
            taskConfig.bytesTotal = task.countOfBytesExpectedToSend;
            taskConfig.bytesUploaded = task.countOfBytesExpectedToSend;
            taskConfig.state = NSURLSessionTaskStateCompleted;
            finishedUploads[taskConfig.id] = taskConfig;
            [self persistFinishedUploads];

            DLog(taskConfig.id, @"[RNBackgroundDownloader] - [handleUploadCompletion] success, responseCode: %ld", (long)responseCode);
            [self emitUploadComplete:taskConfig.id
                        responseCode:responseCode
                        responseBody:responseBody
                     responseHeaders:responseHeaders
                               parts:nil
                       bytesUploaded:task.countOfBytesSent
                          bytesTotal:task.countOfBytesExpectedToSend];
        }

        [self removeUploadTaskFromMap:task];
    }
}

+ (void)setCompletionHandlerWithIdentifier:(NSString *)identifier completionHandler: (CompletionHandler)completionHandler {
  DLogStatic(nil, @"[RNBackgroundDownloader] - [setCompletionHandlerWithIdentifier]");
  NSString *bundleIdentifier = [[NSBundle mainBundle] bundleIdentifier];
  NSString *sessionIdentifier =
      [bundleIdentifier stringByAppendingString:@".backgrounddownloadtask"];
  if ([sessionIdentifier isEqualToString:identifier]) {
    // Called on the main queue by the AppDelegate. A handler left from an earlier launch
    // must still be called, not dropped
    if (storedCompletionHandler) {
      CompletionHandler previous = storedCompletionHandler;
      storedCompletionHandler = nil;
      previous();
    }
    storedCompletionHandler = completionHandler;
    backgroundEventsFinished = NO;
    if (idsAwaitingCompleteHandler == nil) {
      idsAwaitingCompleteHandler = [NSMutableSet new];
    }
    [idsAwaitingCompleteHandler removeAllObjects];

    // Call it anyway before the background time runs out, e.g. if JS never calls
    // completeHandler for a task. Copy the handler to avoid a retain cycle with the static
    __block CompletionHandler handlerToCall = completionHandler;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCompletionHandlerTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      // Check if this is still the same handler (not already called or replaced)
      if (storedCompletionHandler && storedCompletionHandler == handlerToCall) {
        DLogStatic(nil, @"[RNBackgroundDownloader] - [setCompletionHandlerWithIdentifier] timeout - calling completion handler automatically");
        storedCompletionHandler = nil;
        backgroundEventsFinished = NO;
        [idsAwaitingCompleteHandler removeAllObjects];
        handlerToCall();
      }
      handlerToCall = nil;  // Release the block reference
    });
  }
}

- (NSError *)getServerError:(NSURLSessionDownloadTask *)downloadTask {
    // Safely check if response is an HTTP response
    if (![downloadTask.response isKindOfClass:[NSHTTPURLResponse class]]) {
        return nil; // No HTTP response, can't determine server error
    }

    NSInteger statusCode = ((NSHTTPURLResponse *)downloadTask.response).statusCode;

    // 200: OK, 206: Partial Content (for resumed downloads)
    if (statusCode == 200 || statusCode == 206) {
        return nil;
    }

    return [NSError errorWithDomain:NSURLErrorDomain
                               code:statusCode
                           userInfo:@{NSLocalizedDescriptionKey: [NSHTTPURLResponse localizedStringForStatusCode:statusCode]}];
}

// Maps the JS data-protection key to an NSFileProtection* constant.
// nil / unknown -> NSFileProtectionCompleteUntilFirstUserAuthentication, which lets a
// background download save its file even while the device is locked (after first unlock).
// See https://github.com/kesha-antonov/react-native-background-downloader/issues/101
- (NSString *)nsFileProtectionFromKey:(NSString *)key {
    if ([key isEqualToString:@"complete"]) return NSFileProtectionComplete;
    if ([key isEqualToString:@"completeUnlessOpen"]) return NSFileProtectionCompleteUnlessOpen;
    if ([key isEqualToString:@"none"]) return NSFileProtectionNone;
    return NSFileProtectionCompleteUntilFirstUserAuthentication;
}

// The destination in the app's current container: its absolute path changes when the app
// is updated, its path relative to the container doesn't. nil if it isn't in the container.
- (NSString *)currentPathForDestination:(NSString *)destination {
    NSString *rootPath = [self getRootPathFromPath:destination];
    NSString *fileRelativePath = [self getRelativeFilePathFromPath:destination];
    if (rootPath == nil || fileRelativePath == nil) {
        return nil;
    }
    return [rootPath stringByAppendingPathComponent:fileRelativePath];
}

- (BOOL)saveFile: (nonnull RNBGDTaskConfig *) taskConfig downloadURL:(nonnull NSURL *)location bytesDownloaded:(int64_t)bytesDownloaded bytesTotal:(int64_t)bytesTotal error:(NSError **)saveError deferred:(BOOL *)deferred {
    DLog(taskConfig.id, @"[RNBackgroundDownloader] - [saveFile]");
    if (deferred) *deferred = NO;
    // taskConfig.destination is absolute path.
    // The absolute path may change when the application is restarted.
    // But the relative path remains the same.
    // Relative paths are used to recreate the Absolute path.
    NSString *fileAbsolutePath = [self currentPathForDestination:taskConfig.destination];

    // Check for nil paths to prevent crash
    if (fileAbsolutePath == nil) {
        if (saveError) {
            *saveError = [NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorFileDoesNotExist
                                         userInfo:@{NSLocalizedDescriptionKey: @"Invalid destination path"}];
        }
        return NO;
    }

    NSURL *destinationURL = [NSURL fileURLWithPath:fileAbsolutePath];

    NSFileManager *fileManager = [NSFileManager defaultManager];
    // Create the destination directory with a protection class that allows writing while the
    // device is locked, so a background download can save when it finishes on a locked device.
    [fileManager createDirectoryAtURL:[destinationURL URLByDeletingLastPathComponent]
          withIntermediateDirectories:YES
                           attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
                                error:nil];
    [fileManager removeItemAtURL:destinationURL error:nil];

    NSError *moveError = nil;
    BOOL moved = [fileManager moveItemAtURL:location toURL:destinationURL error:&moveError];
    if (moved) {
        // Apply the requested protection level to the final file (best-effort).
        NSString *protection = [self nsFileProtectionFromKey:taskConfig.dataProtection];
        [fileManager setAttributes:@{NSFileProtectionKey: protection} ofItemAtPath:destinationURL.path error:nil];
        return YES;
    }

    // The move failed - most commonly because the device is locked and the destination is
    // protected (Data Protection). Stage the downloaded bytes to an unprotected location and
    // finish the move once the device is unlocked, instead of losing the download. See #101.
    if ([self stageAndDeferMoveForConfig:taskConfig location:location destination:destinationURL bytesDownloaded:bytesDownloaded bytesTotal:bytesTotal]) {
        if (deferred) *deferred = YES;
        return NO;
    }

    // Couldn't even stage the file - report the original move error.
    if (saveError) *saveError = moveError;
    return NO;
}

#pragma mark - Locked-device deferred move (issue #101)

// Directory used to hold finished downloads whose move to the final destination is deferred
// because the device is locked. CompleteUntilFirstUserAuthentication can be written while
// locked (background sessions only run after the first unlock), unlike Complete, without
// leaving the file unprotected the way None would.
- (NSURL *)pendingMovesDirectory {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *cachesDir = [[fileManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *dir = [cachesDir URLByAppendingPathComponent:@"RNBGDPendingMoves" isDirectory:YES];
    NSDictionary *attributes = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
    if (![fileManager fileExistsAtPath:dir.path]) {
        [fileManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:attributes error:nil];
    } else {
        // Older versions created it with NSFileProtectionNone
        [fileManager setAttributes:attributes ofItemAtPath:dir.path error:nil];
    }
    return dir;
}

// Moves the just-finished download out of the system temp into an unprotected staging file and
// records the pending move. Returns YES if the bytes were safely staged. Must hold sharedLock.
- (BOOL)stageAndDeferMoveForConfig:(RNBGDTaskConfig *)taskConfig location:(NSURL *)location destination:(NSURL *)destinationURL bytesDownloaded:(int64_t)bytesDownloaded bytesTotal:(int64_t)bytesTotal {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *stagingURL = [[self pendingMovesDirectory] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.staged", taskConfig.id]];

    [fileManager removeItemAtURL:stagingURL error:nil];
    NSError *stageError = nil;
    if (![fileManager moveItemAtURL:location toURL:stagingURL error:&stageError]) {
        DLog(taskConfig.id, @"[RNBackgroundDownloader] - [stageAndDeferMove] staging failed: %@", stageError.localizedDescription);
        return NO;
    }
    // Movable while locked, but still encrypted at rest (see pendingMovesDirectory)
    [fileManager setAttributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:stagingURL.path error:nil];

    pendingMoves[taskConfig.id] = @{
        @"id": taskConfig.id,
        @"staging": stagingURL.path,
        @"destination": destinationURL.path,
        @"metadata": taskConfig.metadata ?: @"{}",
        @"dataProtection": taskConfig.dataProtection ?: @"",
        @"bytesDownloaded": @(bytesDownloaded),
        @"bytesTotal": @(bytesTotal)
    };
    [self persistPendingMoves];
    DLog(taskConfig.id, @"[RNBackgroundDownloader] - [stageAndDeferMove] staged %lld bytes, move deferred until unlock", (long long)bytesDownloaded);
    return YES;
}

// Attempts to complete any deferred moves. Safe to call repeatedly; only succeeds for items
// whose destination is currently writable (i.e. the device is unlocked enough). Emits
// downloadComplete for each move that finishes.
- (void)processPendingMoves {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @synchronized (self->sharedLock) {
            if (self->pendingMoves.count == 0) return;

            NSFileManager *fileManager = [NSFileManager defaultManager];
            NSArray<NSString *> *ids = [self->pendingMoves allKeys];
            BOOL changed = NO;

            for (NSString *taskId in ids) {
                NSDictionary *info = self->pendingMoves[taskId];
                NSString *stagingPath = info[@"staging"];
                NSString *destinationPath = info[@"destination"];
                if (stagingPath == nil || destinationPath == nil) {
                    [self->pendingMoves removeObjectForKey:taskId];
                    changed = YES;
                    continue;
                }

                if (![fileManager fileExistsAtPath:stagingPath]) {
                    // Staged file is gone - nothing we can do, drop the record.
                    [self->pendingMoves removeObjectForKey:taskId];
                    changed = YES;
                    continue;
                }

                NSURL *destinationURL = [NSURL fileURLWithPath:destinationPath];
                [fileManager createDirectoryAtURL:[destinationURL URLByDeletingLastPathComponent]
                      withIntermediateDirectories:YES
                                       attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
                                            error:nil];
                [fileManager removeItemAtURL:destinationURL error:nil];

                NSError *moveError = nil;
                BOOL moved = [fileManager moveItemAtURL:[NSURL fileURLWithPath:stagingPath] toURL:destinationURL error:&moveError];
                if (!moved) {
                    // Still can't write (device likely still locked) - keep it for the next attempt.
                    DLog(taskId, @"[RNBackgroundDownloader] - [processPendingMoves] still deferred: %@", moveError.localizedDescription);
                    continue;
                }

                NSString *protection = [self nsFileProtectionFromKey:(info[@"dataProtection"] != nil && [info[@"dataProtection"] length] > 0 ? info[@"dataProtection"] : nil)];
                [fileManager setAttributes:@{NSFileProtectionKey: protection} ofItemAtPath:destinationURL.path error:nil];

                [self->pendingMoves removeObjectForKey:taskId];
                changed = YES;

                DLog(taskId, @"[RNBackgroundDownloader] - [processPendingMoves] completed deferred move");
                [self keepFinishedDownload:taskId metadata:info[@"metadata"] bytes:info[@"bytesDownloaded"]];
                NSDictionary *body = @{
                    @"id": taskId,
                    @"location": destinationPath,
                    @"bytesDownloaded": info[@"bytesDownloaded"] ?: @0,
                    @"bytesTotal": info[@"bytesTotal"] ?: @0
                };
#ifdef RCT_NEW_ARCH_ENABLED
                [self safeEmitEvent:@"onDownloadComplete" value:body];
#else
                [self sendEventWithName:@"downloadComplete" body:body];
#endif
            }

            if (changed) [self persistPendingMoves];
        }
    });
}

- (void)persistPendingMoves {
    [self persistDownloadRecords:pendingMoves forKey:PENDING_MOVES_MAP_KEY];
}

// Pending moves and finished downloads: plain dictionaries by download id
- (void)persistDownloadRecords:(NSDictionary<NSString *, NSDictionary *> *)records forKey:(NSString *)key {
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:records requiringSecureCoding:YES error:&error];
    if (error) {
        DLog(nil, @"[RNBackgroundDownloader] - [persistDownloadRecords] serialization error: %@", error);
        return;
    }
    [mmkv setData:data forKey:key];
}

- (NSMutableDictionary *)deserializeDownloadRecords:(NSData *)data {
    NSError *error = nil;
    NSSet *classes = [NSSet setWithObjects:[NSMutableDictionary class], [NSDictionary class], [NSString class], [NSNumber class], nil];
    NSDictionary *decoded = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:data error:&error];
    if (error || decoded == nil) {
        DLog(nil, @"[RNBackgroundDownloader] - [deserializeDownloadRecords] error: %@", error);
        return nil;
    }
    return [decoded mutableCopy];
}

#pragma mark - serialization
- (NSData *)serialize:(NSMutableDictionary<NSNumber *, RNBGDTaskConfig *> *)taskMap {
    NSError *error = nil;
    NSData *taskMapRaw = [NSKeyedArchiver archivedDataWithRootObject:taskMap requiringSecureCoding:YES error:&error];

    if (error) {
        DLog(nil, @"[RNBackgroundDownloader] Serialization error: %@", error);
        return nil;
    }

    return taskMapRaw;
}

- (NSMutableDictionary<NSNumber *, RNBGDTaskConfig *> *)deserialize:(NSData *)taskMapRaw {
    NSError *error = nil;
    // Creates a list of classes that can be stored.
    NSSet *classes = [NSSet setWithObjects:[RNBGDTaskConfig class], [NSMutableDictionary class], [NSNumber class], [NSString class], [NSData class], nil];
    NSMutableDictionary<NSNumber *, RNBGDTaskConfig *> *taskMap = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:taskMapRaw error:&error];

    if (error) {
        DLog(nil, @"[RNBackgroundDownloader] Deserialization error: %@", error);
        return nil;
    }

    return taskMap;
}

#pragma mark - Upload serialization

- (NSData *)serializeUploadConfig:(NSMutableDictionary<NSNumber *, RNBGDUploadTaskConfig *> *)taskMap {
    NSError *error = nil;
    NSData *taskMapRaw = [NSKeyedArchiver archivedDataWithRootObject:taskMap requiringSecureCoding:YES error:&error];

    if (error) {
        DLog(nil, @"[RNBackgroundDownloader] Upload serialization error: %@", error);
        return nil;
    }

    return taskMapRaw;
}

- (NSMutableDictionary<NSNumber *, RNBGDUploadTaskConfig *> *)deserializeUploadConfig:(NSData *)taskMapRaw {
    NSError *error = nil;
    // Creates a list of classes that can be stored.
    NSSet *classes = [NSSet setWithObjects:[RNBGDUploadTaskConfig class], [NSMutableDictionary class], [NSNumber class], [NSString class], [NSDictionary class], [NSArray class], nil];
    NSMutableDictionary<NSNumber *, RNBGDUploadTaskConfig *> *taskMap = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:taskMapRaw error:&error];

    if (error) {
        DLog(nil, @"[RNBackgroundDownloader] Upload deserialization error: %@", error);
        return nil;
    }

    return taskMap;
}

- (NSString *)getRootPathFromPath:(NSString *)path {
    // [...]/data/Containers/Bundle/Application/[UUID]
    NSString *bundlePath = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    NSString *bundlePathWithoutUuid = [self getPathWithoutSuffixUuid:bundlePath];
    // [...]/data/Containers/Data/Application/[UUID]
    NSString *dataPath = [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject] stringByDeletingLastPathComponent];
    NSString *dataPathWithoutUuid = [self getPathWithoutSuffixUuid:dataPath];

    if ([path hasPrefix:bundlePathWithoutUuid]) {
        return bundlePath;
    }

    if ([path hasPrefix:dataPathWithoutUuid]) {
        return dataPath;
    }

    return nil;
}

- (NSString *)getRelativeFilePathFromPath:(NSString *)path {
    // [...]/data/Containers/Bundle/Application/[UUID]
    NSString *bundlePath = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    NSString *bundlePathWithoutUuid = [self getPathWithoutSuffixUuid:bundlePath];

    // [...]/data/Containers/Data/Application/[UUID]
    NSString *dataPath = [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject] stringByDeletingLastPathComponent];
    NSString *dataPathWithoutUuid = [self getPathWithoutSuffixUuid:dataPath];

    // A path shorter than the container (e.g. ".../Data/Application" itself) would make
    // substringFromIndex: throw outside any @try, crashing the app
    if ([path hasPrefix:bundlePathWithoutUuid] && path.length >= bundlePath.length) {
        return [path substringFromIndex:[bundlePath length]];
    }

    if ([path hasPrefix:dataPathWithoutUuid] && path.length >= dataPath.length) {
        return [path substringFromIndex:[dataPath length]];
    }

    return nil;
}

- (NSString *)getPathWithoutSuffixUuid:(NSString *)path {
    NSString *pattern = @"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$";
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:nil];

    NSString *pathSuffix = [path lastPathComponent];
    NSTextCheckingResult *pathSuffixIsUuid = [regex firstMatchInString:pathSuffix options:0 range:NSMakeRange(0, [pathSuffix length])];
    if (pathSuffixIsUuid) {
        return [path stringByDeletingLastPathComponent];
    }

    return path;
}

#ifdef RCT_NEW_ARCH_ENABLED
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
    return std::make_shared<facebook::react::NativeRNBackgroundDownloaderSpecJSI>(params);
}
#endif

@end
