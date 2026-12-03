// One read-only request using callback types observed in the installed framework.
// No private entitlement, setter, connection repair, or preference mutation.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <sys/stat.h>

@protocol UCReadOnlyBasic
- (void)xpcAdminInterfaceWithCompletion:(void (^)(id, NSError *))reply;
@end
@protocol UCReadOnlyAdmin
- (void)xpcGetConfigurationWithCompletion:(void (^)(NSData *, NSError *))reply;
@end

static NSString *destination;
static void finish(NSString *status, NSError *error, NSDictionary *details) {
    NSMutableDictionary *value = [@{@"status": status, @"readOnly": @YES,
                                    @"privateEntitlementAdded": @NO,
                                    @"time": [[NSDate date] description]} mutableCopy];
    if (error) {
        value[@"errorDomain"] = error.domain;
        value[@"errorCode"] = @(error.code);
        value[@"errorDescription"] = error.localizedDescription;
        value[@"errorUserInfo"] = error.userInfo.description;
    }
    [value addEntriesFromDictionary:details ?: @{}];
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:destination atomically:YES];
    chmod(destination.fileSystemRepresentation, 0600);
    printf("%s\n", [[value description] UTF8String]);
    exit(0);
}

static Protocol *findProtocol(const char *wanted) {
    unsigned n = 0;
    Protocol * __unsafe_unretained *all = objc_copyProtocolList(&n);
    Protocol *found = nil;
    for (unsigned i = 0; i < n; i++) {
        if (strstr(protocol_getName(all[i]), wanted)) { found = all[i]; break; }
    }
    free(all);
    return found;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        destination = [NSString stringWithUTF8String:argv[1]];
        umask(0077);
        void *handle = dlopen("/System/Library/PrivateFrameworks/UniversalControl.framework/Versions/A/UniversalControl", RTLD_LAZY | RTLD_LOCAL);
        if (!handle) finish(@"frameworkUnavailable", nil, nil);
        Protocol *basic = findProtocol("UniversalControlXPCBasicInterface");
        Protocol *admin = findProtocol("UniversalControlXPCAdminInterface");
        if (!basic || !admin) finish(@"protocolUnavailable", nil, nil);
        NSXPCInterface *basicInterface = [NSXPCInterface interfaceWithProtocol:basic];
        NSXPCInterface *adminInterface = [NSXPCInterface interfaceWithProtocol:admin];
        [basicInterface setInterface:adminInterface forSelector:@selector(xpcAdminInterfaceWithCompletion:) argumentIndex:0 ofReply:YES];
        NSXPCConnection *connection = [[NSXPCConnection alloc] initWithMachServiceName:@"com.apple.ensemble" options:0];
        connection.remoteObjectInterface = basicInterface;
        connection.interruptionHandler = ^{ finish(@"connectionInterrupted", nil, nil); };
        connection.invalidationHandler = ^{ finish(@"connectionInvalidated", nil, nil); };
        [connection resume];
        id<UCReadOnlyBasic> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
            finish(@"transportError", error, nil);
        }];
        [proxy xpcAdminInterfaceWithCompletion:^(id<UCReadOnlyAdmin> adminProxy, NSError *error) {
            if (error || !adminProxy) {
                finish(@"adminInterfaceDeniedOrUnavailable", error, @{@"adminProxyReceived": @(adminProxy != nil)});
                return;
            }
            [adminProxy xpcGetConfigurationWithCompletion:^(NSData *configuration, NSError *readError) {
                finish(readError ? @"configurationReadDenied" : @"configurationReadable", readError,
                       @{@"configurationBytes": @(configuration.length), @"adminProxyReceived": @YES});
            }];
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            finish(@"timeoutNoPermissionConclusion", nil, nil);
        });
        [[NSRunLoop mainRunLoop] run];
    }
}
