#import <XCTest/XCTest.h>

#define main sf_probe_test_app_main
#include "../../Host/ios/Sources/main.m"
#undef main
#include "../../Host/host/king_diagnostic.c"

static int test_preload_calls;
static int test_guest_calls;
static int test_preload_argc;
static char test_preload_path[4096];

int dm_main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    test_guest_calls++;
    return 0;
}

void dm_host_preload_start(int argc, char **argv) {
    test_preload_calls++;
    test_preload_argc = argc;
    snprintf(test_preload_path, sizeof test_preload_path, "%s", argc > 1 ? argv[1] : "");
}

UIViewController *front_ios_root(void) { return nil; }
void front_ios_focus_event(int event) { (void)event; }
void front_ios_audio_session(void) {}

@interface KingProbeBootTests : XCTestCase
@property(nonatomic) int savedStderr;
@property(nonatomic, copy) NSString *savedDirectory;
@property(nonatomic, strong) NSDictionary<NSString *, NSString *> *savedEnvironment;
@end

@implementation KingProbeBootTests

- (void)setUp {
    [super setUp];
    self.savedStderr = dup(STDERR_FILENO);
    self.savedDirectory = NSFileManager.defaultManager.currentDirectoryPath;
    self.savedEnvironment = NSProcessInfo.processInfo.environment;
    unsetenv("DM_ROMFS");
    test_preload_calls = 0;
    test_preload_argc = 0;
    test_guest_calls = 0;
    test_preload_path[0] = 0;
    king_diagnostic_set_complete(0);
    king_diagnostic_set_block(0);
}

- (void)tearDown {
    fflush(stderr);
    dup2(self.savedStderr, STDERR_FILENO);
    close(self.savedStderr);
    [NSFileManager.defaultManager changeCurrentDirectoryPath:self.savedDirectory];
    NSArray<NSString *> *keys = @[@"DM_ROMFS", @"DM_SAVE", @"DM_TEMP", @"DM_GUEST_FILE_DIR",
        @"DM_FONT_DIR", @"DM_ENV_FILE_KEYS", @"DM_ENV_LAUNCH_KEYS", @"DM_NVN_SHMAP", @"DM_MSL_DIR", @"DM_LANG"];
    for (NSString *key in keys) {
        NSString *value = self.savedEnvironment[key];
        if (value) setenv(key.UTF8String, value.UTF8String, 1);
        else unsetenv(key.UTF8String);
    }
    king_diagnostic_set_block(0);
    king_diagnostic_set_complete(0);
    [super tearDown];
}

- (void)testNormalBootRefusesMissingGameDataBeforePreload {
    XCTAssertEqual(dm_ios_main(), 0);
    XCTAssertEqual(test_preload_calls, 0);
    XCTAssertEqual(test_guest_calls, 0);
}

- (void)testProbeBootStartsPreloadWithoutGameData {
    king_diagnostic_set_block(1);
    XCTAssertEqual(dm_ios_main(), 1);
    XCTAssertEqual(test_preload_calls, 1);
    XCTAssertEqual(test_preload_argc, 2);
    NSString *expected = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"dm"];
    XCTAssertEqualObjects(@(test_preload_path), expected);
    XCTAssertTrue(getenv("DM_ROMFS") == NULL);
    XCTAssertEqual(king_diagnostic_should_block(), 1);
    front_ios_boot();
    dm_ios_launch_guest();
    XCTAssertTrue(boot_thread(NULL) == NULL);
    XCTAssertEqual(test_guest_calls, 0);
}

- (void)testNormalPreparationDoesNotInheritProbeDataBypass {
    king_diagnostic_set_block(1);
    XCTAssertEqual(dm_ios_main(), 1);
    XCTAssertEqual(dm_ios_prepare_game(), 0);
    XCTAssertEqual(test_preload_calls, 1);
    XCTAssertEqual(king_diagnostic_should_block(), 1);
    XCTAssertEqual(test_guest_calls, 0);
}

- (void)testValidatedImageOverridesAnUnrelatedRuntimeImage {
    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil]);
    NSString *path = [directory stringByAppendingPathComponent:@"validated.img"];
    NSMutableData *image = [NSMutableData dataWithLength:32 + sizeof(img_ent)];
    memcpy(image.mutableBytes, "DMROMFS1", 8);
    uint64_t fields[] = {32, sizeof(img_ent), 1};
    memcpy((uint8_t *)image.mutableBytes + 8, fields, sizeof fields);
    img_ent root = {.a = 1};
    memcpy((uint8_t *)image.mutableBytes + 32, &root, sizeof root);
    XCTAssertTrue([image writeToFile:path atomically:YES]);
    setenv("DM_ROMFS", "/unvalidated/alternate.img", 1);
    king_diagnostic_set_block(1);
    XCTAssertEqual(dm_ios_prepare_game_at_path(path.fileSystemRepresentation), 1);
    XCTAssertEqualObjects(@(getenv("DM_ROMFS")), path);
    XCTAssertEqual(test_preload_calls, 1);
    XCTAssertEqual(test_guest_calls, 0);
    XCTAssertEqual(king_diagnostic_should_block(), 1);
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:directory error:nil]);
}

- (void)testInvalidValidatedImageCannotFallBackOrReleaseGate {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    setenv("DM_ROMFS", "/unvalidated/alternate.img", 1);
    king_diagnostic_set_block(1);
    XCTAssertEqual(dm_ios_prepare_game_at_path(path.fileSystemRepresentation), 0);
    XCTAssertEqualObjects(@(getenv("DM_ROMFS")), @"/unvalidated/alternate.img");
    XCTAssertEqual(dm_ios_prepare_game_at_path(NULL), 0);
    XCTAssertEqual(dm_ios_prepare_game_at_path(""), 0);
    XCTAssertEqual(dm_ios_prepare_game_at_path("relative.img"), 0);
    XCTAssertEqual(test_preload_calls, 0);
    XCTAssertEqual(test_guest_calls, 0);
    XCTAssertEqual(king_diagnostic_should_block(), 1);
}

- (void)testEachDiagnosticRearmsCompletedGate {
    king_diagnostic_set_block(1);
    king_diagnostic_set_complete(1);
    XCTAssertEqual(king_diagnostic_should_block(), 0);
    king_diagnostic_set_block(1);
    XCTAssertEqual(king_diagnostic_should_block(), 1);
}

@end
