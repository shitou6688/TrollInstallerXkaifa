"""Run the production launcher against a mock workspace; never opens a real app."""
from pathlib import Path
import subprocess
import tempfile

source = Path('TrollInstallerX/Installer/install.m').read_text()
function = source[source.index('bool open_installed_app('):source.index('// Install TrollStore')]
# Change only the lookup target so the test never reaches macOS LaunchServices.
function = function.replace('@"LSApplicationWorkspace"', '@"TIXMockWorkspace"')
fixture = r'''
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <assert.h>
static int calls = 0;
static int mode = 0;
@interface TIXMockWorkspace : NSObject
+ (id)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)identifier;
@end
@implementation TIXMockWorkspace
+ (id)defaultWorkspace { return mode == 3 ? nil : [self new]; }
- (BOOL)openApplicationWithBundleID:(NSString *)identifier {
    calls++;
    assert([identifier isEqualToString:@"com.apple.tips"]);
    if (mode == 2) @throw [NSException exceptionWithName:@"Denied" reason:nil userInfo:nil];
    return mode == 0;
}
@end
'''
checks = r'''
int main(void) {
    @autoreleasepool {
        assert(!open_installed_app(@"")); assert(calls == 0);
        assert(open_installed_app(@"com.apple.tips")); assert(calls == 1);
        mode = 1; assert(!open_installed_app(@"com.apple.tips"));
        mode = 2; assert(!open_installed_app(@"com.apple.tips"));
        mode = 3; assert(!open_installed_app(@"com.apple.tips"));
        puts("PASS: empty identifier, accepted, rejected, exception, unavailable workspace");
    }
    return 0;
}
'''
with tempfile.TemporaryDirectory() as temp:
    harness = Path(temp) / 'OpenApp.m'
    executable = Path(temp) / 'OpenApp'
    harness.write_text(fixture + function + checks)
    subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', str(harness), '-o', str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
