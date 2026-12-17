//
//  install.m
//  TrollInstallerX
//
//  Created by Alfie on 22/03/2024.
//

#import <Foundation/Foundation.h>

#import <spawn.h>
#import <sys/stat.h>
#import <objc/message.h>

#import "run.h"

// This only asks LaunchServices to open an existing app. No installation or
// privilege changes occur here. The caller must not interpret acceptance as
// proof that the destination launched successfully.
bool open_installed_app(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0 || ![NSThread isMainThread]) return false;
    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        if (!workspaceClass || ![workspaceClass respondsToSelector:defaultSelector]) return false;
        id workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, defaultSelector);
        SEL openSelector = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (!workspace || ![workspace respondsToSelector:openSelector]) return false;
        NSMethodSignature *signature = [workspace methodSignatureForSelector:openSelector];
        if (!signature || signature.numberOfArguments != 3 ||
            signature.methodReturnLength != sizeof(BOOL)) return false;
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = workspace;
        invocation.selector = openSelector;
        [invocation setArgument:&bundleIdentifier atIndex:2];
        [invocation invoke];
        BOOL accepted = NO;
        [invocation getReturnValue:&accepted];
        return accepted;
    } @catch (NSException *exception) {
        return false;
    }
}

// Install TrollStore
bool install_trollstore(NSString *tar) {
    NSString *stdout;
    NSString *helperPath = @"/private/preboot/tmp/trollstorehelper";
    chmod(helperPath.UTF8String, 0755);
    chown(helperPath.UTF8String, 0, 0);
    int ret = run_binary(helperPath, @[@"install-trollstore", tar], &stdout);
    printf("trollstorehelper output: %s\n", [stdout UTF8String]);
    return ret == 0;
}

NSString *find_path_for_app(NSString *appName) {
    // Go through /var/containers/Bundle/Application
    // Look inside every folder for @appName.app
    // If we get a match, return $PATH_TO_APP/@appName

    // Hacky, but it works
    
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *bundlePath = @"/var/containers/Bundle/Application";
    NSArray *bundleContents = [fileManager contentsOfDirectoryAtPath:bundlePath error:nil];

    for (NSString *bundle in bundleContents) {
        NSString *bundleFullPath = [bundlePath stringByAppendingPathComponent:bundle];
        NSString *bundleFullPathWithApp = [bundleFullPath stringByAppendingPathComponent:appName];
        NSString *appPath = [bundleFullPathWithApp stringByAppendingString:@".app"];
        if ([fileManager fileExistsAtPath:appPath]) {
            return appPath;
        }
    }
    
    return nil;
}

bool install_persistence_helper(NSString *app) {
    NSString *stdout;
    NSString *helperPath = @"/private/preboot/tmp/trollstorehelper";
    NSString *persistenceHelperPath = @"/private/preboot/tmp/TrollStore/TrollStore.app/PersistenceHelper";
    int ret = run_binary(helperPath, @[@"install-persistence-helper", app, persistenceHelperPath, helperPath], &stdout);
    printf("trollstorehelper returned %d\n", ret);
    printf("trollstorehelper output: %s\n", [stdout UTF8String]);
    return ret == 0;
}
