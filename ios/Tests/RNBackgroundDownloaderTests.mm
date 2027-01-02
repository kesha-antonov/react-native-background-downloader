#include <atomic>
#include <memory>
#import <XCTest/XCTest.h>
#import <MMKV/MMKV.h>
#import "RNBackgroundDownloader.h"
#import "RNBGDTaskConfig.h"
#import "RNBGDUploadTaskConfig.h"

// The module's internals the tests drive directly
@interface RNBackgroundDownloader (Testing)
- (void)emitDownloadFailed:(NSString *)identifier error:(NSString *)error errorCode:(NSInteger)errorCode;
- (void)_setMaxParallelDownloadsInternal:(NSInteger)max;
- (void)_setAllowsCellularAccessInternal:(BOOL)allows;
- (void)resumeTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)stopTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)updateTaskHeadersInternal:(NSString *)identifier headers:(NSDictionary *)headers resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)stopUploadTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)restoreTaskIfNeeded:(NSURLSessionDownloadTask *__strong *)taskPtr;
- (NSString *)multipartTempPathForUploadId:(NSString *)identifier;
- (NSData *)loadResumeDataForTaskId:(NSString *)taskId;
- (void)getExistingDownloadTasks:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)pauseTaskInternal:(NSString *)identifier resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)updateProgressIfNeeded:(RNBGDTaskConfig *)taskConfig bytesWritten:(int64_t)bytesWritten bytesTotal:(int64_t)bytesTotal;
- (void)trackTerminalEvent:(NSString *)eventName body:(id)body;
- (void)completeHandler:(NSString *)jobId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)handleBridgeHotReload:(NSNotification *)note;
- (void)restartStalledDownloads;
- (void)getExistingUploadTasks:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (NSString *)partTempPathForUploadId:(NSString *)identifier index:(NSUInteger)index;
- (BOOL)copyRangeOfFile:(NSString *)source offset:(long long)offset length:(long long)length toPath:(NSString *)path;
- (void)migrateLegacyKeys;
#ifdef RCT_NEW_ARCH_ENABLED
- (void)safeEmitEvent:(NSString *)eventName value:(id)value;
#endif
- (void)processPendingMoves;
- (BOOL)saveResumeData:(NSData *)resumeData forTaskId:(NSString *)taskId;
- (BOOL)stageAndDeferMoveForConfig:(RNBGDTaskConfig *)taskConfig location:(NSURL *)location destination:(NSURL *)destinationURL bytesDownloaded:(int64_t)bytesDownloaded bytesTotal:(int64_t)bytesTotal;
#ifndef RCT_NEW_ARCH_ENABLED
- (void)download:(NSDictionary *)options;
#endif
@end

// Records download failures and upload results instead of sending them to JS
@interface RNBGDRecordingDownloader : RNBackgroundDownloader
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *failures;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *uploadFailures;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *uploadCompletions;
@end

@implementation RNBGDRecordingDownloader

- (void)emitDownloadFailed:(NSString *)identifier error:(NSString *)error errorCode:(NSInteger)errorCode
{
    @synchronized (self.failures) {
        [self.failures addObject:@{@"id": identifier ?: [NSNull null], @"error": error ?: @""}];
    }
}

- (void)emitUploadFailed:(NSString *)identifier error:(NSString *)error errorCode:(NSInteger)errorCode
{
    @synchronized (self.failures) {
        [self.uploadFailures addObject:@{@"id": identifier ?: [NSNull null], @"error": error ?: @"", @"errorCode": @(errorCode)}];
    }
}

- (void)emitUploadComplete:(NSString *)identifier
              responseCode:(NSInteger)responseCode
              responseBody:(NSString *)responseBody
           responseHeaders:(NSDictionary *)responseHeaders
                     parts:(NSArray<NSDictionary *> *)parts
             bytesUploaded:(long long)bytesUploaded
                bytesTotal:(long long)bytesTotal
{
    @synchronized (self.failures) {
        [self.uploadCompletions addObject:@{
            @"id": identifier,
            @"responseCode": @(responseCode),
            @"responseHeaders": responseHeaders ?: @{},
            @"parts": parts ?: [NSNull null],
            @"bytesUploaded": @(bytesUploaded),
            @"bytesTotal": @(bytesTotal)
        }];
    }
}

@end

// A task in whatever state a test needs; real tasks only reach most states over the network
@interface RNBGDFakeTask : NSURLSessionDownloadTask
@property (nonatomic, assign) NSUInteger fakeIdentifier;
@property (nonatomic, assign) NSURLSessionTaskState fakeState;
@property (nonatomic, assign) int64_t fakeReceived;
@property (nonatomic, assign) int64_t fakeExpected;
@property (nonatomic, strong) NSURLRequest *fakeRequest;
@property (nonatomic, strong) NSError *fakeError;
@property (nonatomic, strong) NSURLResponse *fakeResponse;
// What cancelByProducingResumeData: hands back
@property (nonatomic, strong) NSData *fakeResumeData;
@property (nonatomic, assign) BOOL wasCancelled;
@end

@implementation RNBGDFakeTask

- (NSUInteger)taskIdentifier { return self.fakeIdentifier; }
- (NSURLSessionTaskState)state { return self.fakeState; }
- (int64_t)countOfBytesReceived { return self.fakeReceived; }
- (int64_t)countOfBytesExpectedToReceive { return self.fakeExpected; }
- (NSURLRequest *)originalRequest { return self.fakeRequest; }
- (NSURLRequest *)currentRequest { return self.fakeRequest; }
- (NSError *)error { return self.fakeError; }
- (NSURLResponse *)response { return self.fakeResponse; }
- (void)cancelByProducingResumeData:(void (^)(NSData *))completionHandler
{
    self.wasCancelled = YES;
    completionHandler(self.fakeResumeData);
}

@end

static NSString *const kUnreachableURL = @"http://127.0.0.1:9/file.zip";

@interface RNBackgroundDownloaderTests : XCTestCase
@end

@interface RNBackgroundDownloaderTests ()
- (NSDictionary *)existingDownloadWithId:(NSString *)identifier in:(RNBackgroundDownloader *)module;
- (NSURLSessionDownloadTask *)startUnreachableDownload:(NSString *)identifier;
@end

@implementation RNBackgroundDownloaderTests {
    NSMutableArray<NSString *> *downloadIds;
    NSMutableArray<NSString *> *uploadIds;
}

// One module for the whole run: a second background session with the same identifier
// in the same process doesn't get events
+ (RNBGDRecordingDownloader *)module
{
    static RNBGDRecordingDownloader *module;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        module = [RNBGDRecordingDownloader new];
        module.failures = [NSMutableArray new];
        module.uploadFailures = [NSMutableArray new];
        module.uploadCompletions = [NSMutableArray new];
    });
    return module;
}

- (RNBGDRecordingDownloader *)module
{
    return [[self class] module];
}

- (void)setUp
{
    downloadIds = [NSMutableArray new];
    uploadIds = [NSMutableArray new];
    @synchronized (self.module.failures) {
        [self.module.failures removeAllObjects];
        [self.module.uploadFailures removeAllObjects];
        [self.module.uploadCompletions removeAllObjects];
    }
}

- (void)tearDown
{
    for (NSString *identifier in downloadIds) {
        [self.module stopTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];
    }
    for (NSString *identifier in uploadIds) {
        [self.module stopUploadTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];
    }
}

#pragma mark - Helpers

- (NSString *)uniqueId:(NSString *)prefix
{
    NSString *identifier = [NSString stringWithFormat:@"%@-%@", prefix, [NSUUID UUID].UUIDString];
    [downloadIds addObject:identifier];
    return identifier;
}

- (id)ivar:(NSString *)name
{
    return [self.module valueForKey:name];
}

- (NSURLSession *)session
{
    return [self ivar:@"urlSession"];
}

// Tests that need nsurlsessiond to create, cancel or pause real tasks. On the GitHub-hosted
// Mac runners the daemon invalidates this app-less test process's connection, so those
// calls never get an answer there and the tests would time out. CI sets this variable
// (TEST_RUNNER_ prefixed in the workflow) to skip them; everywhere else they run in full.
- (BOOL)backgroundSessionTestsSkipped
{
    const char *skip = getenv("RNBD_SKIP_BACKGROUND_SESSION_TESTS");
    return skip != NULL && strcmp(skip, "1") == 0;
}

- (id)lock
{
    return [self ivar:@"sharedLock"];
}

- (NSMutableDictionary<NSNumber *, RNBGDTaskConfig *> *)taskToConfigMap
{
    return [self ivar:@"taskToConfigMap"];
}

- (NSURLSessionDownloadTask *)taskForId:(NSString *)identifier
{
    @synchronized ([self lock]) {
        return ((NSDictionary *)[self ivar:@"idToTaskMap"])[identifier];
    }
}

- (void)waitFor:(BOOL (^)(void))condition description:(NSString *)description
{
    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        return condition();
    }];
    XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:predicate object:nil];
    expectation.expectationDescription = description;
    [self waitForExpectations:@[expectation] timeout:10];
}

// Waits for the session's queue to get past whatever the module just asked it for
- (void)drainSession:(NSURLSession *)session
{
    for (int i = 0; i < 2; i++) {
        XCTestExpectation *expectation = [self expectationWithDescription:@"getTasks"];
        [session getTasksWithCompletionHandler:^(NSArray *dataTasks, NSArray *uploadTasks, NSArray *downloadTasks) {
            [expectation fulfill];
        }];
        [self waitForExpectations:@[expectation] timeout:10];
    }
}

// A paused or restored download the module knows only by its saved config
- (RNBGDTaskConfig *)addConfigWithId:(NSString *)identifier key:(NSUInteger)key
{
    RNBGDTaskConfig *config = [[RNBGDTaskConfig alloc] initWithDictionary:@{
        @"id": identifier,
        @"url": kUnreachableURL,
        @"destination": [NSTemporaryDirectory() stringByAppendingPathComponent:identifier],
        @"metadata": @"{}",
    }];
    @synchronized ([self lock]) {
        self.taskToConfigMap[@(key)] = config;
    }
    return config;
}

- (void)download:(NSDictionary *)options
{
#ifdef RCT_NEW_ARCH_ENABLED
    JS::NativeRNBackgroundDownloader::SpecDownloadOptions specOptions(options);
    [self.module download:specOptions];
#else
    [self.module download:options];
#endif
}

- (NSString *)documentsPath:(NSString *)name
{
    return [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject] stringByAppendingPathComponent:name];
}

- (NSArray<NSDictionary *> *)failures
{
    @synchronized (self.module.failures) {
        return [self.module.failures copy];
    }
}

#pragma mark - Cellular access

- (void)testDownloadKeepsItsCellularSettingOnTheRequestAndConfig
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"cellular"];

    [self download:@{
        @"id": identifier,
        @"url": kUnreachableURL,
        @"destination": [self documentsPath:identifier],
        @"metadata": @"{}",
        @"isAllowedOverRoaming": @NO,
        @"isAllowedOverMetered": @NO,
    }];
    [self waitFor:^BOOL { return [self taskForId:identifier] != nil; } description:@"download task created"];

    NSURLSessionDownloadTask *task = [self taskForId:identifier];
    XCTAssertFalse(task.originalRequest.allowsCellularAccess);
    @synchronized ([self lock]) {
        XCTAssertFalse(self.taskToConfigMap[@(task.taskIdentifier)].allowsCellularAccess);
    }
    // The session stays open to cellular, so a task can allow it too
    XCTAssertTrue(self.session.configuration.allowsCellularAccess);
}

- (void)testDisallowingCellularGloballyKeepsTheSession
{
    NSURLSession *session = self.session;

    [self.module _setAllowsCellularAccessInternal:NO];
    [self drainSession:session];

    XCTAssertEqual(self.session, session);
    XCTAssertTrue(self.session.configuration.allowsCellularAccess);
}

#pragma mark - Stored keys from before the package rename

- (void)testLegacyKeysMoveToTheNewNames
{
    MMKV *mmkv = [MMKV mmkvWithID:@"RNBackgroundDownloader"];
    NSString *key = @"com.kesha_antonov.bguploadfinished";
    NSString *legacyKey = @"com.eko.bguploadfinished";
    NSData *saved = [mmkv getDataForKey:key];
    NSData *legacy = [@"legacy" dataUsingEncoding:NSUTF8StringEncoding];

    [mmkv removeValueForKey:key];
    [mmkv setData:legacy forKey:legacyKey];
    [self.module migrateLegacyKeys];
    XCTAssertEqualObjects([mmkv getDataForKey:key], legacy);
    XCTAssertFalse([mmkv containsKey:legacyKey]);

    // A value already under the new name wins over the old one
    NSData *current = [@"current" dataUsingEncoding:NSUTF8StringEncoding];
    [mmkv setData:current forKey:key];
    [mmkv setData:legacy forKey:legacyKey];
    [self.module migrateLegacyKeys];
    XCTAssertEqualObjects([mmkv getDataForKey:key], current);
    XCTAssertFalse([mmkv containsKey:legacyKey]);

    if (saved != nil) {
        [mmkv setData:saved forKey:key];
    } else {
        [mmkv removeValueForKey:key];
    }
}

#pragma mark - setMaxParallelDownloads

- (void)testMaxParallelDownloadsKeepsASessionWithTransfersInIt
{
    NSURLSession *session = self.session;
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:[NSURL URLWithString:kUnreachableURL]];
    NSInteger max = session.configuration.HTTPMaximumConnectionsPerHost + 1;

    [self.module _setMaxParallelDownloadsInternal:max];
    [self drainSession:session];

    XCTAssertEqual(self.session, session);
    XCTAssertEqual(task.state, NSURLSessionTaskStateSuspended);
    // Saved, so the session is created with it on the next launch
    XCTAssertEqual([[MMKV mmkvWithID:@"RNBackgroundDownloader"] getInt64ForKey:@"maxParallelDownloads"], max);
    [task cancel];
}

- (NSArray<NSURLSessionTask *> *)tasksInSession:(NSURLSession *)session
{
    __block NSArray<NSURLSessionTask *> *tasks = @[];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [session getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *allTasks) {
        tasks = allTasks;
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    return tasks;
}

- (void)testMaxParallelDownloadsAppliesToAnIdleSession
{
    NSURLSession *session = self.session;
    // Tasks other tests left behind, or earlier runs: the session persists across launches
    for (NSURLSessionTask *task in [self tasksInSession:session]) {
        [task cancel];
    }
    [self waitFor:^BOOL {
        @synchronized ([self lock]) {
            if (((NSDictionary *)[self ivar:@"idToTaskMap"]).count > 0) {
                return NO;
            }
        }
        return [self tasksInSession:session].count == 0;
    } description:@"session idle"];
    NSInteger max = session.configuration.HTTPMaximumConnectionsPerHost + 2;

    [self.module _setMaxParallelDownloadsInternal:max];

    [self waitFor:^BOOL {
        NSURLSession *current = self.session;
        return current != nil && current != session && current.configuration.HTTPMaximumConnectionsPerHost == max;
    } description:@"session recreated with the new limit"];
    // A session created before the old one is gone throws on every task
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:[NSURL URLWithString:kUnreachableURL]];
    XCTAssertNotNil(task);
    [task cancel];
}

- (void)testExistingDownloadsCanBeListedRightAfterTheSessionIsReplaced
{
    NSURLSession *session = self.session;
    for (NSURLSessionTask *task in [self tasksInSession:session]) {
        [task cancel];
    }
    [self waitFor:^BOOL { return [self tasksInSession:session].count == 0; } description:@"session idle"];
    [self.module _setMaxParallelDownloadsInternal:session.configuration.HTTPMaximumConnectionsPerHost + 1];
    [self waitFor:^BOOL { return self.session != session; } description:@"old session released"];

    // As an app does on launch: setConfig, then getExistingDownloadTasks
    XCTestExpectation *listed = [self expectationWithDescription:@"getExistingDownloadTasks resolved"];
    [self.module getExistingDownloadTasks:^(id result) {
        [listed fulfill];
    } reject:^(NSString *code, NSString *message, NSError *error) {
        XCTFail(@"rejected: %@ %@", code, message);
        [listed fulfill];
    }];
    [self waitForExpectations:@[listed] timeout:10];
}

#pragma mark - Download setup failures

- (void)testDownloadWithAnInvalidDestinationFails
{
    NSString *identifier = [self uniqueId:@"bad-destination"];

    [self download:@{
        @"id": identifier,
        @"url": kUnreachableURL,
        @"destination": @"/nonexistent/file.zip",
        @"metadata": @"{}",
        @"isAllowedOverRoaming": @NO,
        @"isAllowedOverMetered": @YES,
    }];

    XCTAssertEqualObjects(self.failures.firstObject[@"id"], identifier);
}

- (void)testDownloadWithoutAUrlFails
{
    NSString *identifier = [self uniqueId:@"no-url"];

    [self download:@{
        @"id": identifier,
        @"destination": [self documentsPath:identifier],
        @"metadata": @"{}",
        @"isAllowedOverRoaming": @NO,
        @"isAllowedOverMetered": @YES,
    }];

    XCTAssertEqualObjects(self.failures.firstObject[@"id"], identifier);
}

#pragma mark - Resume

- (void)testResumeWithUpdatedHeadersDownloadsTheWholeFileAgain
{
    NSString *identifier = [self uniqueId:@"updated-headers"];
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:900001];
    config.bytesDownloaded = 100;
    config.allowsCellularAccess = NO;
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToResumeDataMap"])[identifier] = [@"resume" dataUsingEncoding:NSUTF8StringEncoding];
        ((NSMutableDictionary *)[self ivar:@"idToPercentMap"])[identifier] = @0.8;
    }

    [self.module updateTaskHeadersInternal:identifier
                                   headers:@{@"Authorization": @"Bearer new", @"Range": @"bytes=100-"}
                                   resolve:^(id result) {}
                                    reject:^(NSString *code, NSString *message, NSError *error) {}];
    [self.module resumeTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    NSURLRequest *request = [self taskForId:identifier].originalRequest;
    XCTAssertNotNil(request);
    // A Range on a fresh task would save only the rest of the file, as if it were all of it
    XCTAssertNil([request valueForHTTPHeaderField:@"Range"]);
    XCTAssertEqualObjects([request valueForHTTPHeaderField:@"Authorization"], @"Bearer new");
    XCTAssertEqualObjects([request valueForHTTPHeaderField:@"configId"], identifier);
    XCTAssertFalse(request.allowsCellularAccess);
    XCTAssertEqual(config.bytesDownloaded, 0);
    XCTAssertEqual(self.failures.count, 0u);
    // Progress thresholds start over with the transfer, or nothing is reported up to 80%
    @synchronized ([self lock]) {
        XCTAssertEqualObjects(((NSDictionary *)[self ivar:@"idToPercentMap"])[identifier], @0.0);
    }
}

- (void)testResumeWithoutResumeDataDownloadsTheFileAgain
{
    NSString *identifier = [self uniqueId:@"no-resume-data"];
    [self addConfigWithId:identifier key:900002];
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToPercentMap"])[identifier] = @0.8;
    }

    [self.module resumeTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    NSURLSessionDownloadTask *task = [self taskForId:identifier];
    XCTAssertNotNil(task);
    XCTAssertEqualObjects(task.originalRequest.URL.absoluteString, kUnreachableURL);
    XCTAssertEqualObjects([task.originalRequest valueForHTTPHeaderField:@"configId"], identifier);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900002]);
        XCTAssertEqualObjects(self.taskToConfigMap[@(task.taskIdentifier)].id, identifier);
        XCTAssertEqualObjects(((NSDictionary *)[self ivar:@"idToPercentMap"])[identifier], @0.0);
    }
}

#pragma mark - Progress

- (NSMutableDictionary *)progressReports
{
    return [self ivar:@"progressReports"];
}

// A download the module is running, with a real task that isn't resumed
- (NSString *)addLiveDownload:(NSString *)prefix config:(RNBGDTaskConfig **)configOut
{
    NSString *identifier = [self uniqueId:prefix];
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:[NSURL URLWithString:kUnreachableURL]];
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:task.taskIdentifier];
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToTaskMap"])[identifier] = task;
    }
    if (configOut) *configOut = config;
    return identifier;
}

- (void)testStoppingADownloadDropsItsBufferedProgress
{
    NSString *identifier = [self addLiveDownload:@"stop-progress" config:nil];
    @synchronized ([self lock]) {
        self.progressReports[identifier] = @{@"id": identifier, @"bytesDownloaded": @10, @"bytesTotal": @100};
    }

    [self.module stopTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    @synchronized ([self lock]) {
        XCTAssertNil(self.progressReports[identifier]);
    }
}

- (void)testPausingADownloadDropsItsBufferedProgressAndIgnoresDataInFlight
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    RNBGDTaskConfig *config = nil;
    NSString *identifier = [self addLiveDownload:@"pause-progress" config:&config];
    @synchronized ([self lock]) {
        self.progressReports[identifier] = @{@"id": identifier, @"bytesDownloaded": @10, @"bytesTotal": @100};
    }

    XCTestExpectation *paused = [self expectationWithDescription:@"paused"];
    [self.module pauseTaskInternal:identifier resolve:^(id result) { [paused fulfill]; } reject:^(NSString *code, NSString *message, NSError *error) { [paused fulfill]; }];
    [self waitForExpectations:@[paused] timeout:10];
    @synchronized ([self lock]) {
        XCTAssertNil(self.progressReports[identifier]);
        // Data the session delivers after the pause
        [self.module updateProgressIfNeeded:config bytesWritten:50 bytesTotal:100];
        XCTAssertNil(self.progressReports[identifier]);
    }
}

#pragma mark - JS reload

- (void)testAReloadHandsTheSessionToTheNewModuleWithoutCancellingTransfers
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    // A request that stays in flight: nothing answers at this address
    NSString *identifier = [self uniqueId:@"reload"];
    [self download:@{
        @"id": identifier,
        @"url": @"http://10.255.255.1/file.zip",
        @"destination": [self documentsPath:identifier],
        @"metadata": @"{}",
        @"isAllowedOverRoaming": @NO,
        @"isAllowedOverMetered": @YES,
    }];
    [self waitFor:^BOOL { return [self taskForId:identifier] != nil; } description:@"download task created"];
    NSURLSessionDownloadTask *task = [self taskForId:identifier];
    NSURLSession *session = self.session;
    id sessionDelegate = [NSClassFromString(@"RNBGDSessionDelegate") valueForKey:@"shared"];

    // What a JS reload does: the old module hears about it, then a new one is created
    [self.module handleBridgeHotReload:nil];
    RNBGDRecordingDownloader *reloaded = [RNBGDRecordingDownloader new];
    reloaded.failures = [NSMutableArray new];
    [self drainSession:session];

    XCTAssertEqual([reloaded valueForKey:@"urlSession"], session);
    XCTAssertEqual(task.state, NSURLSessionTaskStateRunning);
    XCTAssertEqual([sessionDelegate valueForKey:@"target"], reloaded);
    // The new module knows the download from the saved state
    NSDictionary *configs = [reloaded valueForKey:@"taskToConfigMap"];
    @synchronized ([reloaded valueForKey:@"sharedLock"]) {
        XCTAssertEqualObjects(((RNBGDTaskConfig *)configs[@(task.taskIdentifier)]).id, identifier);
    }

    // Back to the module the other tests use
    [sessionDelegate setValue:self.module forKey:@"target"];
}

#ifdef RCT_NEW_ARCH_ENABLED
// React Native calls -invalidate, then destroys the C++ module the callback points into.
// Up to 0.87 the callback holds a raw reference to it, so a later call is a use after free.
- (void)testNoEventReachesReactNativeAfterTheModuleIsInvalidated
{
    id sessionDelegate = [NSClassFromString(@"RNBGDSessionDelegate") valueForKey:@"shared"];
    RNBGDRecordingDownloader *module = [RNBGDRecordingDownloader new];
    [sessionDelegate setValue:self.module forKey:@"target"];

    auto destroyed = std::make_shared<std::atomic<bool>>(false);
    auto calls = std::make_shared<std::atomic<int>>(0);
    auto callsAfterDestroy = std::make_shared<std::atomic<int>>(0);
    EventEmitterCallbackWrapper *wrapper = [EventEmitterCallbackWrapper new];
    wrapper->_eventEmitterCallback = [=](const std::string &name, id value) {
        (*calls)++;
        if (*destroyed) {
            (*callsAfterDestroy)++;
        }
    };
    [module setEventEmitterCallback:wrapper];

    // Progress keeps coming from the session's queue during the reload
    auto stop = std::make_shared<std::atomic<bool>>(false);
    dispatch_group_t emitting = dispatch_group_create();
    dispatch_group_async(emitting, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        while (!*stop) {
            [module safeEmitEvent:@"onDownloadProgress" value:@[]];
        }
    });
    [self waitFor:^BOOL { return *calls > 0; } description:@"events arrive before the reload"];

    [module invalidate];
    *destroyed = true;
    [NSThread sleepForTimeInterval:0.1];
    *stop = true;
    dispatch_group_wait(emitting, DISPATCH_TIME_FOREVER);

    XCTAssertEqual(callsAfterDestroy->load(), 0);
    // Nobody will ever ask this instance for them
    XCTAssertEqual([(NSArray *)[module valueForKey:@"pendingEmitEvents"] count], 0);
}
#endif

#pragma mark - Background completion handler

- (void)runMainQueue
{
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
}

- (void)completeJob:(NSString *)jobId
{
    [self.module completeHandler:jobId resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];
    [self runMainQueue];
}

- (void)testCompletionHandlerWaitsForEveryFinishedTaskAndTheEndOfEvents
{
    // Events earlier tests sent are tracked on the main queue; let them through first
    [self runMainQueue];
    __block NSInteger calls = 0;
    NSString *sessionId = [[[NSBundle mainBundle] bundleIdentifier] stringByAppendingString:@".backgrounddownloadtask"];
    [RNBackgroundDownloader setCompletionHandlerWithIdentifier:sessionId completionHandler:^{ calls++; }];

    // A background launch delivers two finished downloads
    [self.module trackTerminalEvent:@"onDownloadComplete" body:@{@"id": @"wake-a"}];
    [self.module trackTerminalEvent:@"onDownloadFailed" body:@{@"id": @"wake-b"}];
    [self runMainQueue];

    // JS handles the first before the session says it's done
    [self completeJob:@"wake-a"];
    XCTAssertEqual(calls, 0);

    [self.module URLSessionDidFinishEventsForBackgroundURLSession:self.session];
    [self runMainQueue];
    XCTAssertEqual(calls, 0, @"called before JS handled wake-b");

    [self completeJob:@"wake-b"];
    XCTAssertEqual(calls, 1);

    [self completeJob:@"wake-b"];
    XCTAssertEqual(calls, 1);
}

- (void)testCompletionHandlerIsCalledWhenTheLaunchEndedNoTask
{
    // Events earlier tests sent are tracked on the main queue; let them through first
    [self runMainQueue];
    __block NSInteger calls = 0;
    NSString *sessionId = [[[NSBundle mainBundle] bundleIdentifier] stringByAppendingString:@".backgrounddownloadtask"];
    [RNBackgroundDownloader setCompletionHandlerWithIdentifier:sessionId completionHandler:^{ calls++; }];

    [self.module URLSessionDidFinishEventsForBackgroundURLSession:self.session];
    [self runMainQueue];

    XCTAssertEqual(calls, 1);
}

#pragma mark - Network failures and stalls

// Resume data the session accepts; the task it makes can't actually continue anything
- (NSData *)resumeData
{
    NSDictionary *plist = @{
        @"NSURLSessionDownloadURL": kUnreachableURL,
        @"NSURLSessionResumeBytesReceived": @1000,
        @"NSURLSessionResumeEntityTag": @"\"v1\"",
        @"NSURLSessionResumeInfoTempFileName": @"CFNetworkDownload_test.tmp",
        @"NSURLSessionResumeInfoVersion": @2,
    };
    return [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
}

- (RNBGDFakeTask *)fakeTaskWithKey:(NSUInteger)key
{
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeIdentifier = key;
    task.fakeState = NSURLSessionTaskStateRunning;
    task.fakeReceived = 1000;
    task.fakeExpected = 5000;
    return task;
}

- (void)testADownloadCutOffByTheNetworkContinuesFromItsResumeData
{
    NSString *identifier = [self uniqueId:@"connection-lost"];
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:900010];
    RNBGDFakeTask *task = [self fakeTaskWithKey:900010];
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost
                                     userInfo:@{NSURLSessionDownloadTaskResumeData: self.resumeData}];

    [self.module URLSession:self.session task:task didCompleteWithError:error];

    NSURLSessionDownloadTask *continued = [self taskForId:identifier];
    XCTAssertNotNil(continued);
    XCTAssertNotEqual(continued, (NSURLSessionDownloadTask *)task);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900010]);
        XCTAssertEqual(self.taskToConfigMap[@(continued.taskIdentifier)], config);
    }
    XCTAssertEqual(config.state, NSURLSessionTaskStateRunning);
}

- (void)testADownloadThatKeepsGettingCutOffFails
{
    NSString *identifier = [self uniqueId:@"keeps-failing"];
    [self addConfigWithId:identifier key:900011];
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut
                                     userInfo:@{NSURLSessionDownloadTaskResumeData: self.resumeData}];
    NSUInteger key = 900011;

    // Each continuation fails again without getting any data through
    for (int attempt = 0; attempt <= 5; attempt++) {
        RNBGDFakeTask *task = [self fakeTaskWithKey:key];
        [self.module URLSession:self.session task:task didCompleteWithError:error];
        NSURLSessionDownloadTask *continued = [self taskForId:identifier];
        if (continued == nil) {
            break;
        }
        key = continued.taskIdentifier;
        [continued cancel];
    }

    XCTAssertNil([self taskForId:identifier], @"still running after 6 cut-offs");
    XCTAssertEqualObjects([self.module loadResumeDataForTaskId:identifier], self.resumeData);
}

#pragma mark - Resuming after an error

// A download that failed for good: a full disk isn't retried
- (RNBGDTaskConfig *)failDownloadWithId:(NSString *)identifier key:(NSUInteger)key resumeData:(NSData *)resumeData
{
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:key];
    RNBGDFakeTask *task = [self fakeTaskWithKey:key];
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToTaskMap"])[identifier] = task;
    }
    NSDictionary *userInfo = resumeData ? @{NSURLSessionDownloadTaskResumeData: resumeData} : @{};
    [self.module URLSession:self.session task:task didCompleteWithError:
        [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotWriteToFile userInfo:userInfo]];
    return config;
}

- (void)testAFailedDownloadContinuesFromItsResumeData
{
    NSString *identifier = [self uniqueId:@"failed"];
    RNBGDTaskConfig *config = [self failDownloadWithId:identifier key:900020 resumeData:self.resumeData];

    XCTAssertNil([self taskForId:identifier]);
    XCTAssertTrue(config.hasResumeData);
    XCTAssertEqualObjects([self.module loadResumeDataForTaskId:identifier], self.resumeData);

    [self.module resumeTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    NSURLSessionDownloadTask *continued = [self taskForId:identifier];
    XCTAssertNotNil(continued);
    @synchronized ([self lock]) {
        XCTAssertEqual(self.taskToConfigMap[@(continued.taskIdentifier)], config);
    }
    XCTAssertFalse(config.hasResumeData);
    XCTAssertEqual(config.state, NSURLSessionTaskStateRunning);
}

- (void)testAFailedDownloadWithoutResumeDataIsForgotten
{
    NSString *identifier = [self uniqueId:@"failed-nothing-kept"];
    [self failDownloadWithId:identifier key:900021 resumeData:nil];

    XCTAssertNil([self taskForId:identifier]);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900021]);
    }
}

- (void)testStoppingAFailedDownloadDeletesItsResumeData
{
    NSString *identifier = [self uniqueId:@"failed-stopped"];
    [self failDownloadWithId:identifier key:900022 resumeData:self.resumeData];
    XCTAssertNotNil([self.module loadResumeDataForTaskId:identifier]);

    [self.module stopTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    XCTAssertNil([self.module loadResumeDataForTaskId:identifier]);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900022]);
    }
}

// JS takes a listed task for paused only with the error code of a pause
- (void)testAFailedDownloadIsListedAsPausedAlsoAfterTheAppIsKilled
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"failed-relaunch"];
    [self failDownloadWithId:identifier key:900023 resumeData:self.resumeData];

    NSDictionary *listed = [self existingDownloadWithId:identifier in:self.module];
    XCTAssertEqualObjects(listed[@"state"], @(NSURLSessionTaskStateCanceling));
    XCTAssertEqualObjects(listed[@"errorCode"], @(NSURLErrorCancelled));

    id sessionDelegate = [NSClassFromString(@"RNBGDSessionDelegate") valueForKey:@"shared"];
    RNBGDRecordingDownloader *relaunched = [RNBGDRecordingDownloader new];
    relaunched.failures = [NSMutableArray new];
    listed = [self existingDownloadWithId:identifier in:relaunched];
    XCTAssertEqualObjects(listed[@"state"], @(NSURLSessionTaskStateCanceling));
    XCTAssertEqualObjects(listed[@"errorCode"], @(NSURLErrorCancelled));
    [sessionDelegate setValue:self.module forKey:@"target"];
}

- (void)testAFailedDownloadStartedAgainStartsOver
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"failed-again"];
    [self failDownloadWithId:identifier key:900024 resumeData:self.resumeData];
    [self.module updateTaskHeadersInternal:identifier headers:@{@"Authorization": @"old"} resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    [self startUnreachableDownload:identifier];

    XCTAssertNil([self.module loadResumeDataForTaskId:identifier]);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900024]);
        XCTAssertNil(((NSDictionary *)[self ivar:@"idToResumeDataMap"])[identifier]);
        XCTAssertNil(((NSDictionary *)[self ivar:@"idToUpdatedHeadersMap"])[identifier]);
    }
}

- (RNBGDFakeTask *)addStalledDownload:(NSString *)identifier key:(NSUInteger)key headers:(NSDictionary *)headers
{
    [self addConfigWithId:identifier key:key];
    RNBGDFakeTask *task = [self fakeTaskWithKey:key];
    task.fakeResponse = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:kUnreachableURL] statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:headers];
    task.fakeResumeData = self.resumeData;
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToTaskMap"])[identifier] = task;
        ((NSMutableDictionary *)[self ivar:@"idToLastDataAt"])[identifier] = [NSDate dateWithTimeIntervalSinceNow:-60];
    }
    return task;
}

- (void)testAStalledDownloadIsContinuedInANewConnection
{
    NSString *identifier = [self uniqueId:@"stalled"];
    RNBGDFakeTask *task = [self addStalledDownload:identifier key:900012 headers:@{@"Accept-Ranges": @"bytes", @"ETag": @"\"v1\""}];

    [self.module restartStalledDownloads];

    XCTAssertTrue(task.wasCancelled);
    NSURLSessionDownloadTask *continued = [self taskForId:identifier];
    XCTAssertNotNil(continued);
    XCTAssertNotEqual(continued, (NSURLSessionDownloadTask *)task);
    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900012]);
        XCTAssertEqualObjects(self.taskToConfigMap[@(continued.taskIdentifier)].id, identifier);
    }
    // The cancel of the stalled task isn't a pause or a failure
    [self.module URLSession:self.session task:task didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
    XCTAssertEqual(self.failures.count, 0u);
}

- (void)testAStalledDownloadIsLeftAloneWhenTheServerCantContinueIt
{
    NSString *identifier = [self uniqueId:@"stalled-no-ranges"];
    RNBGDFakeTask *task = [self addStalledDownload:identifier key:900013 headers:@{@"ETag": @"\"v1\""}];

    [self.module restartStalledDownloads];

    XCTAssertFalse(task.wasCancelled);
    XCTAssertEqual([self taskForId:identifier], (NSURLSessionDownloadTask *)task);
    @synchronized ([self lock]) {
        [(NSMutableDictionary *)[self ivar:@"idToTaskMap"] removeObjectForKey:identifier];
    }
}

- (void)testADownloadThatGotDataRecentlyIsntRestarted
{
    NSString *identifier = [self uniqueId:@"not-stalled"];
    RNBGDFakeTask *task = [self addStalledDownload:identifier key:900014 headers:@{@"Accept-Ranges": @"bytes", @"ETag": @"\"v1\""}];
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"idToLastDataAt"])[identifier] = [NSDate date];
    }

    [self.module restartStalledDownloads];

    XCTAssertFalse(task.wasCancelled);
    @synchronized ([self lock]) {
        [(NSMutableDictionary *)[self ivar:@"idToTaskMap"] removeObjectForKey:identifier];
    }
}

#pragma mark - Cancel by the system

- (void)testResumeDataFromACancelTheAppDidNotRequestIsPersisted
{
    NSString *identifier = [self uniqueId:@"system-cancel"];
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:900003];
    NSData *resumeData = [@"resume" dataUsingEncoding:NSUTF8StringEncoding];
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeIdentifier = 900003;
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled
                                     userInfo:@{NSURLSessionDownloadTaskResumeData: resumeData}];

    [self.module URLSession:self.session task:task didCompleteWithError:error];

    XCTAssertTrue(config.hasResumeData);
    XCTAssertEqual(config.state, NSURLSessionTaskStateCanceling);
    XCTAssertEqualObjects([self.module loadResumeDataForTaskId:identifier], resumeData);
}

#pragma mark - Restore

- (void)testRestoreKeepsASuspendedTask
{
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeState = NSURLSessionTaskStateSuspended;
    task.fakeReceived = 50;
    task.fakeExpected = 100;
    NSURLSessionDownloadTask *restored = task;

    [self.module restoreTaskIfNeeded:&restored];

    XCTAssertEqual(restored, task);
}

- (void)testRestoreReplacesAnUnfinishedTaskFromItsOriginalRequest
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kUnreachableURL]];
    [request setValue:@"Bearer token" forHTTPHeaderField:@"Authorization"];
    [request setValue:@"restored" forHTTPHeaderField:@"configId"];
    request.allowsCellularAccess = NO;
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeState = NSURLSessionTaskStateCompleted;
    task.fakeReceived = 50;
    task.fakeExpected = 100;
    task.fakeRequest = request;
    task.fakeError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    NSURLSessionDownloadTask *restored = task;

    [self.module restoreTaskIfNeeded:&restored];

    XCTAssertNotEqual(restored, task);
    XCTAssertEqualObjects([restored.originalRequest valueForHTTPHeaderField:@"Authorization"], @"Bearer token");
    XCTAssertEqualObjects([restored.originalRequest valueForHTTPHeaderField:@"configId"], @"restored");
    XCTAssertFalse(restored.originalRequest.allowsCellularAccess);
    [restored cancel];
}

#pragma mark - Uploads

- (RNBGDUploadTaskConfig *)addUploadConfigWithId:(NSString *)identifier key:(NSUInteger)key
{
    [uploadIds addObject:identifier];
    RNBGDUploadTaskConfig *config = [[RNBGDUploadTaskConfig alloc] initWithDictionary:@{
        @"id": identifier,
        @"url": kUnreachableURL,
        @"source": [NSTemporaryDirectory() stringByAppendingPathComponent:identifier],
    }];
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@(key)] = config;
    }
    return config;
}

- (void)testAFinishedUploadDeletesItsMultipartBody
{
    NSString *identifier = [NSString stringWithFormat:@"multipart-%@", [NSUUID UUID].UUIDString];
    [self addUploadConfigWithId:identifier key:900004];
    NSString *bodyPath = [self.module multipartTempPathForUploadId:identifier];
    [[NSFileManager defaultManager] createFileAtPath:bodyPath contents:[NSData dataWithBytes:"body" length:4] attributes:nil];
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeIdentifier = 900004;

    [self.module URLSession:self.session task:task didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];

    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:bodyPath]);
}

- (void)testStoppingAnUploadWithoutALiveTaskRemovesItsConfig
{
    NSString *identifier = [NSString stringWithFormat:@"restored-upload-%@", [NSUUID UUID].UUIDString];
    [self addUploadConfigWithId:identifier key:900005];

    [self.module stopUploadTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    @synchronized ([self lock]) {
        XCTAssertNil(((NSDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@900005]);
    }
}

#pragma mark - Uploads in parts

// An upload of a 10-byte file in two parts, its part tasks at `firstKey` and `firstKey + 1`
- (RNBGDUploadTaskConfig *)addPartUploadWithId:(NSString *)identifier firstKey:(NSUInteger)firstKey
{
    [uploadIds addObject:identifier];
    RNBGDUploadTaskConfig *config = [[RNBGDUploadTaskConfig alloc] initWithDictionary:@{
        @"id": identifier,
        @"url": kUnreachableURL,
        @"source": [NSTemporaryDirectory() stringByAppendingPathComponent:identifier],
        @"method": @"PUT",
        @"partUrls": @[kUnreachableURL, kUnreachableURL],
    }];
    config.bytesTotal = 10;
    config.partIndexByTask = @{@(firstKey): @0, @(firstKey + 1): @1};
    @synchronized ([self lock]) {
        ((NSMutableDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@(firstKey)] = config;
        ((NSMutableDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@(firstKey + 1)] = config;
    }
    for (NSUInteger index = 0; index < 2; index++) {
        [[NSFileManager defaultManager] createFileAtPath:[self.module partTempPathForUploadId:identifier index:index]
                                                contents:[NSData dataWithBytes:"12345" length:5]
                                              attributes:nil];
    }
    return config;
}

- (RNBGDFakeTask *)partTaskWithKey:(NSUInteger)key status:(NSInteger)status etag:(NSString *)etag
{
    RNBGDFakeTask *task = [RNBGDFakeTask new];
    task.fakeIdentifier = key;
    task.fakeResponse = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:kUnreachableURL]
                                                    statusCode:status
                                                   HTTPVersion:@"HTTP/1.1"
                                                  headerFields:etag ? @{@"ETag": etag} : @{}];
    return task;
}

- (void)testAnUploadInPartsCompletesOnceWithEveryPartsETag
{
    NSString *identifier = [NSString stringWithFormat:@"parts-%@", [NSUUID UUID].UUIDString];
    [self addPartUploadWithId:identifier firstKey:900101];

    // Parts can finish in any order
    [self.module URLSession:self.session task:[self partTaskWithKey:900102 status:200 etag:@"\"b\""] didCompleteWithError:nil];
    XCTAssertEqual(self.module.uploadCompletions.count, 0u);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[self.module partTempPathForUploadId:identifier index:1]]);

    [self.module URLSession:self.session task:[self partTaskWithKey:900101 status:200 etag:@"\"a\""] didCompleteWithError:nil];

    XCTAssertEqual(self.module.uploadCompletions.count, 1u);
    NSDictionary *done = self.module.uploadCompletions.firstObject;
    NSArray<NSDictionary *> *parts = done[@"parts"];
    XCTAssertEqualObjects([parts valueForKey:@"partNumber"], (@[@1, @2]));
    // Lowercased names, as on Android
    XCTAssertEqualObjects([parts valueForKeyPath:@"responseHeaders.etag"], (@[@"\"a\"", @"\"b\""]));
    XCTAssertEqualObjects([parts valueForKey:@"bytes"], (@[@5, @5]));
    // The upload's own response is the last part's
    XCTAssertEqualObjects(done[@"responseHeaders"][@"etag"], @"\"b\"");
    XCTAssertEqualObjects(done[@"bytesUploaded"], @10);
    @synchronized ([self lock]) {
        XCTAssertNil(((NSDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@900101]);
        XCTAssertNil(((NSDictionary *)[self ivar:@"uploadTaskToConfigMap"])[@900102]);
    }
}

- (void)testARejectedPartFailsTheWholeUpload
{
    NSString *identifier = [NSString stringWithFormat:@"parts-%@", [NSUUID UUID].UUIDString];
    [self addPartUploadWithId:identifier firstKey:900111];
    RNBGDFakeTask *rejected = [self partTaskWithKey:900111 status:403 etag:nil];
    [self.module URLSession:self.session dataTask:(NSURLSessionDataTask *)rejected didReceiveData:[@"denied" dataUsingEncoding:NSUTF8StringEncoding]];

    [self.module URLSession:self.session task:rejected didCompleteWithError:nil];

    XCTAssertEqual(self.module.uploadFailures.count, 1u);
    XCTAssertEqualObjects(self.module.uploadFailures.firstObject[@"errorCode"], @403);
    XCTAssertEqualObjects(self.module.uploadFailures.firstObject[@"error"], @"Part 1 failed: HTTP 403 - denied");
    // The other part is dropped with it: its completion finds nothing and reports nothing
    [self.module URLSession:self.session task:[self partTaskWithKey:900112 status:200 etag:@"\"b\""] didCompleteWithError:nil];
    XCTAssertEqual(self.module.uploadCompletions.count, 0u);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[self.module partTempPathForUploadId:identifier index:1]]);
}

- (void)testProgressOfAnUploadInPartsIsTheSumOfItsParts
{
    NSString *identifier = [NSString stringWithFormat:@"parts-%@", [NSUUID UUID].UUIDString];
    RNBGDUploadTaskConfig *config = [self addPartUploadWithId:identifier firstKey:900121];

    [self.module URLSession:self.session task:[self partTaskWithKey:900121 status:200 etag:nil] didSendBodyData:3 totalBytesSent:3 totalBytesExpectedToSend:5];
    [self.module URLSession:self.session task:[self partTaskWithKey:900122 status:200 etag:nil] didSendBodyData:4 totalBytesSent:4 totalBytesExpectedToSend:5];

    XCTAssertEqual(config.bytesUploaded, 7);
    XCTAssertEqual(config.bytesTotal, 10);
}

- (NSArray<NSDictionary *> *)existingUploads
{
    __block NSArray<NSDictionary *> *found = nil;
    XCTestExpectation *listed = [self expectationWithDescription:@"listed"];
    [self.module getExistingUploadTasks:^(id result) {
        found = result;
        [listed fulfill];
    } reject:^(NSString *code, NSString *message, NSError *error) {
        [listed fulfill];
    }];
    [self waitForExpectations:@[listed] timeout:10];
    return found;
}

- (void)testAFinishedUploadIsListedWithItsResponseUntilJSHasIt
{
    NSString *identifier = [NSString stringWithFormat:@"finished-%@", [NSUUID UUID].UUIDString];
    [self addUploadConfigWithId:identifier key:900131];
    [self.module URLSession:self.session task:[self partTaskWithKey:900131 status:200 etag:@"\"whole\""] didCompleteWithError:nil];

    NSDictionary *listed = nil;
    for (NSDictionary *upload in [self existingUploads]) {
        if ([upload[@"id"] isEqualToString:identifier]) listed = upload;
    }
    XCTAssertEqualObjects(listed[@"state"], @(NSURLSessionTaskStateCompleted));
    XCTAssertEqualObjects(listed[@"responseHeaders"][@"etag"], @"\"whole\"");
    XCTAssertEqualObjects(listed[@"responseCode"], @200);

    // JS acknowledges it with stopUploadTask
    [self.module stopUploadTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    for (NSDictionary *upload in [self existingUploads]) {
        XCTAssertNotEqualObjects(upload[@"id"], identifier);
    }
}

- (void)testAPartIsCopiedFromItsByteRange
{
    NSString *source = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    NSMutableData *data = [NSMutableData dataWithLength:10000];
    for (NSUInteger i = 0; i < data.length; i++) ((uint8_t *)data.mutableBytes)[i] = (uint8_t)(i % 251);
    [data writeToFile:source atomically:YES];
    NSString *part = [source stringByAppendingString:@".part"];

    XCTAssertTrue([self.module copyRangeOfFile:source offset:4000 length:3000 toPath:part]);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:part], [data subdataWithRange:NSMakeRange(4000, 3000)]);
    // Past the end of the file: fails and leaves nothing behind
    XCTAssertFalse([self.module copyRangeOfFile:source offset:9000 length:3000 toPath:part]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:part]);

    [[NSFileManager defaultManager] removeItemAtPath:source error:nil];
}

#pragma mark - Downloads that finish while JS isn't listening

- (NSDictionary *)existingDownloadWithId:(NSString *)identifier in:(RNBackgroundDownloader *)module
{
    __block NSDictionary *found = nil;
    XCTestExpectation *listed = [self expectationWithDescription:@"listed"];
    [module getExistingDownloadTasks:^(id result) {
        for (NSDictionary *download in result) {
            if ([download[@"id"] isEqualToString:identifier]) found = download;
        }
        [listed fulfill];
    } reject:^(NSString *code, NSString *message, NSError *error) {
        [listed fulfill];
    }];
    [self waitForExpectations:@[listed] timeout:10];
    return found;
}

// A download that has just got its last byte, as the session reports it
- (void)finishDownloadWithId:(NSString *)identifier key:(NSUInteger)key expected:(int64_t)expected
{
    [self addConfigWithId:identifier key:key].destination = [self documentsPath:identifier];
    NSURL *location = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[identifier stringByAppendingString:@".tmp"]]];
    [[NSData dataWithBytes:"12345" length:5] writeToURL:location atomically:YES];
    RNBGDFakeTask *task = [self fakeTaskWithKey:key];
    task.fakeReceived = 5;
    task.fakeExpected = expected;
    [self.module URLSession:self.session downloadTask:task didFinishDownloadingToURL:location];
    NSString *saved = [self documentsPath:identifier];
    [self addTeardownBlock:^{ [[NSFileManager defaultManager] removeItemAtPath:saved error:nil]; }];
}

- (void)testAFinishedDownloadIsListedUntilJSHasIt
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"finished"];
    // The server sent no length
    [self finishDownloadWithId:identifier key:900201 expected:NSURLSessionTransferSizeUnknown];

    NSDictionary *listed = [self existingDownloadWithId:identifier in:self.module];
    XCTAssertEqualObjects(listed[@"state"], @(NSURLSessionTaskStateCompleted));
    XCTAssertEqualObjects(listed[@"bytesDownloaded"], @5);
    // JS takes a completed task for done only when these are equal
    XCTAssertEqualObjects(listed[@"bytesTotal"], @5);
    XCTAssertEqualObjects(listed[@"metadata"], @"{}");

    // JS acknowledges it with stopTask, which leaves the file alone
    [self.module stopTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];

    XCTAssertNil([self existingDownloadWithId:identifier in:self.module]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self documentsPath:identifier]]);
}

- (void)testAFinishedDownloadIsStillListedAfterTheAppIsKilledAgain
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"finished-relaunch"];
    [self finishDownloadWithId:identifier key:900202 expected:5];
    id sessionDelegate = [NSClassFromString(@"RNBGDSessionDelegate") valueForKey:@"shared"];

    // A new module has only what was saved
    RNBGDRecordingDownloader *relaunched = [RNBGDRecordingDownloader new];
    relaunched.failures = [NSMutableArray new];

    XCTAssertEqualObjects([self existingDownloadWithId:identifier in:relaunched][@"state"], @(NSURLSessionTaskStateCompleted));

    [sessionDelegate setValue:self.module forKey:@"target"];
}

- (void)testADownloadSavedAfterUnlockIsListedWithItsMetadata
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"finished-locked"];
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:900203];
    config.destination = [self documentsPath:identifier];
    config.metadata = @"{\"title\":\"Episode 1\"}";
    NSURL *location = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:identifier]];
    [[NSData dataWithBytes:"12345" length:5] writeToURL:location atomically:YES];
    @synchronized ([self lock]) {
        XCTAssertTrue([self.module stageAndDeferMoveForConfig:config location:location destination:[NSURL fileURLWithPath:config.destination] bytesDownloaded:5 bytesTotal:5]);
        [self.taskToConfigMap removeObjectForKey:@900203];
    }
    NSString *saved = config.destination;
    [self addTeardownBlock:^{ [[NSFileManager defaultManager] removeItemAtPath:saved error:nil]; }];

    [self.module processPendingMoves];
    [self waitFor:^BOOL { return [[NSFileManager defaultManager] fileExistsAtPath:saved]; } description:@"file moved"];

    NSDictionary *listed = [self existingDownloadWithId:identifier in:self.module];
    XCTAssertEqualObjects(listed[@"state"], @(NSURLSessionTaskStateCompleted));
    XCTAssertEqualObjects(listed[@"metadata"], @"{\"title\":\"Episode 1\"}");
}

#pragma mark - Paused downloads and reused task identifiers

- (NSURLSessionDownloadTask *)startUnreachableDownload:(NSString *)identifier
{
    [self download:@{@"id": identifier, @"url": kUnreachableURL, @"destination": [self documentsPath:identifier], @"metadata": @"{}", @"isAllowedOverRoaming": @NO, @"isAllowedOverMetered": @YES}];
    [self waitFor:^BOOL { return [self taskForId:identifier] != nil; } description:@"download task created"];
    return [self taskForId:identifier];
}

// A download paused before a relaunch: only its config and its resume data file are left
- (void)addPausedDownloadWithId:(NSString *)identifier key:(NSUInteger)key
{
    RNBGDTaskConfig *config = [self addConfigWithId:identifier key:key];
    config.destination = [self documentsPath:identifier];
    config.hasResumeData = YES;
    @synchronized ([self lock]) {
        [self.module saveResumeData:self.resumeData forTaskId:identifier];
    }
    RNBackgroundDownloader *module = self.module;
    [self addTeardownBlock:^{
        [module stopTaskInternal:identifier resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];
    }];
}

// iOS numbers a session's tasks again after a relaunch, so a new download can get the
// number that a paused one is saved under
- (void)testANewDownloadKeepsAPausedOneSavedUnderItsTaskIdentifier
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSUInteger next = [self startUnreachableDownload:[self uniqueId:@"first"]].taskIdentifier + 1;
    NSString *paused = [self uniqueId:@"paused"];
    [self addPausedDownloadWithId:paused key:next];

    NSString *started = [self uniqueId:@"second"];
    XCTAssertEqual([self startUnreachableDownload:started].taskIdentifier, next);

    XCTAssertEqualObjects([self existingDownloadWithId:paused in:self.module][@"state"], @(NSURLSessionTaskStateCanceling));
    XCTAssertNotNil([self existingDownloadWithId:started in:self.module]);

    // Also after the app is killed again
    id sessionDelegate = [NSClassFromString(@"RNBGDSessionDelegate") valueForKey:@"shared"];
    RNBGDRecordingDownloader *relaunched = [RNBGDRecordingDownloader new];
    relaunched.failures = [NSMutableArray new];
    XCTAssertEqualObjects([self existingDownloadWithId:paused in:relaunched][@"state"], @(NSURLSessionTaskStateCanceling));
    [sessionDelegate setValue:self.module forKey:@"target"];
}

- (void)testAResumedDownloadKeepsAPausedOneSavedUnderItsTaskIdentifier
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSUInteger next = [self startUnreachableDownload:[self uniqueId:@"first"]].taskIdentifier + 1;
    NSString *paused = [self uniqueId:@"paused"];
    NSString *resumed = [self uniqueId:@"resumed"];
    [self addPausedDownloadWithId:paused key:next];
    [self addPausedDownloadWithId:resumed key:900301];

    [self.module resumeTaskInternal:resumed resolve:^(id result) {} reject:^(NSString *code, NSString *message, NSError *error) {}];
    XCTAssertEqual([self taskForId:resumed].taskIdentifier, next);

    @synchronized ([self lock]) {
        XCTAssertEqualObjects(self.taskToConfigMap[@(next)].id, resumed);
    }
    XCTAssertEqualObjects([self existingDownloadWithId:paused in:self.module][@"state"], @(NSURLSessionTaskStateCanceling));
}

- (void)testADownloadStartedAgainReplacesItsPausedConfig
{
    XCTSkipIf([self backgroundSessionTestsSkipped], @"nsurlsessiond doesn't serve this test process on CI");
    NSString *identifier = [self uniqueId:@"again"];
    [self addPausedDownloadWithId:identifier key:900302];

    NSUInteger key = [self startUnreachableDownload:identifier].taskIdentifier;

    @synchronized ([self lock]) {
        XCTAssertNil(self.taskToConfigMap[@900302]);
        XCTAssertEqualObjects(self.taskToConfigMap[@(key)].id, identifier);
    }
}

@end
