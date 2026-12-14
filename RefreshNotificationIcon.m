#import <Foundation/Foundation.h>
#include <errno.h>
#include <libproc.h>
#include <signal.h>
#include <sys/proc_info.h>
#include <unistd.h>
#include <uuid/uuid.h>

@interface NSObject (PetIconServices)
- (instancetype)initWithBundleIdentifier:(NSString *)identifier;
- (instancetype)initWithBundleURL:(NSURL *)url;
- (id)digest;
- (instancetype)initWithStoreFileURL:(NSURL *)url capacity:(NSUInteger)capacity;
- (BOOL)removeValuePassingTest:(BOOL (^)(const void *))predicate;
@end

static NSArray<NSData *> *petIconKeys(void) {
    NSBundle *icons = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/IconServices.framework"];
    if (![icons load]) return nil;
    id identifierIcon = [[NSClassFromString(@"ISBundleIdentifierIcon") alloc]
                         initWithBundleIdentifier:@"local.codex.xiaoxue"];
    id bundleIcon = [[NSClassFromString(@"ISBundleIcon") alloc]
                     initWithBundleURL:[NSURL fileURLWithPath:@"/Applications/小雪.app" isDirectory:YES]];
    if (![identifierIcon respondsToSelector:@selector(digest)] ||
        ![bundleIcon respondsToSelector:@selector(digest)]) return nil;
    NSMutableArray<NSData *> *keys = [NSMutableArray arrayWithCapacity:2];
    for (id icon in @[identifierIcon, bundleIcon]) {
        NSUUID *digest = [[NSUUID alloc] initWithUUIDString:[[icon digest] description]];
        if (!digest) return nil;
        uuid_t bytes;
        [digest getUUIDBytes:bytes];
        [keys addObject:[NSData dataWithBytes:bytes length:sizeof(bytes)]];
    }
    return keys;
}

static BOOL invalidateIconEntries(NSArray<NSData *> *keys) {
    char cacheDirectory[PATH_MAX];
    size_t length = confstr(_CS_DARWIN_USER_CACHE_DIR, cacheDirectory, sizeof(cacheDirectory));
    if (length == 0 || length > sizeof(cacheDirectory)) return NO;
    NSURL *folder = [NSURL fileURLWithPath:[NSString stringWithUTF8String:cacheDirectory] isDirectory:YES];
    NSURL *store = [folder URLByAppendingPathComponent:@"com.apple.iconservices/store.index"];
    NSError *error = nil;
    if (![store checkResourceIsReachableAndReturnError:&error]) {
        return [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
    }
    id index = [[NSClassFromString(@"ISMutableStoreIndex") alloc] initWithStoreFileURL:store capacity:0];
    if (![index respondsToSelector:@selector(removeValuePassingTest:)]) return NO;
    [index removeValuePassingTest:^BOOL(const void *entry) {
        if (!entry) return NO;
        for (NSData *key in keys) {
            if (memcmp(entry, key.bytes, key.length) == 0) return YES;
        }
        return NO;
    }];
    return YES;
}

static BOOL refreshDisplayProcesses(void) {
    uid_t user = getuid();
    int bytes = proc_listpids(PROC_UID_ONLY, user, NULL, 0);
    if (bytes <= 0) return NO;
    NSMutableData *processes = [NSMutableData dataWithLength:(NSUInteger)bytes + 64 * sizeof(pid_t)];
    int used = proc_listpids(PROC_UID_ONLY, user, processes.mutableBytes, (int)processes.length);
    if (used <= 0) return NO;
    const pid_t *identifiers = processes.bytes;
    NSMutableArray<NSNumber *> *refreshing = [NSMutableArray array];
    for (NSUInteger i = 0; i < (NSUInteger)used / sizeof(pid_t); i++) {
        pid_t pid = identifiers[i];
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (pid <= 0 || proc_pidpath(pid, path, sizeof(path)) <= 0) continue;
        // These two agents reload the icon on launch. The notification store lives in usernoted.
        if (strcmp(path, "/System/Library/CoreServices/iconservicesagent") != 0 &&
            strcmp(path, "/System/Library/CoreServices/NotificationCenter.app/Contents/MacOS/NotificationCenter") != 0) {
            continue;
        }
        if (kill(pid, SIGTERM) == 0) {
            [refreshing addObject:@(pid)];
        } else if (errno != ESRCH) {
            return NO;
        }
    }
    for (NSNumber *pid in refreshing) {
        for (int retry = 0; retry < 15 && kill(pid.intValue, 0) == 0; retry++) usleep(20000);
    }
    return YES;
}

int main(void) {
    @autoreleasepool {
        NSArray<NSData *> *keys = petIconKeys();
        if (!keys || !invalidateIconEntries(keys) || !refreshDisplayProcesses()) return EXIT_FAILURE;
        return EXIT_SUCCESS;
    }
}
