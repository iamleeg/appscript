// SPDX-License-Identifier: AGPL-3.0-or-later
//
// ASiOSAppDelegate.m — iOS app delegate for the AppScript integration test harness
// Copyright (C) 2026 Graham Lee
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

#import "ASiOSAppDelegate.h"
#import <AppScript/AppScript.h>
#import <AppScript/NSBundle+AppScriptBridgeSupportLoading.h>

// ASTestRunner is defined in AppScript (ASTestRunner.appscript), not ObjC.
// This protocol declares the method signature so the compiler knows about it.
@protocol ASTestRunnerProtocol <NSObject>
- (NSArray *)runAllTests;
@end

@implementation ASiOSAppDelegate {
    UITextView *_resultsView;
}

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {

    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.backgroundColor = [UIColor systemBackgroundColor];

    UIViewController *rootViewController = [[UIViewController alloc] init];
    self.window.rootViewController = rootViewController;

    // Results text view fills the screen
    _resultsView = [[UITextView alloc] initWithFrame:rootViewController.view.bounds];
    _resultsView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _resultsView.editable = NO;
    _resultsView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _resultsView.textColor = [UIColor labelColor];
    _resultsView.backgroundColor = [UIColor systemBackgroundColor];
    _resultsView.textContainerInset = UIEdgeInsetsMake(40, 12, 12, 12);
    [rootViewController.view addSubview:_resultsView];

    [self.window makeKeyAndVisible];

    [self appendOutput:@"AppScript iOS Harness\n"];
    [self appendOutput:@"======================\n\n"];

    // Run setup + tests on a background queue so the UI can update
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self runHarness];
    });
}

- (void)runHarness {
    @autoreleasepool {
        // --- Load BridgeSupport from the app bundle ---
        [self appendOutput:@"Loading BridgeSupport...\n"];

        NSError *bsError = nil;
        if (![NSBundle loadBridgeSupportForFramework:@"Foundation" error:&bsError]) {
            [self appendOutput:[NSString stringWithFormat:
                @"  Foundation: FAILED — %@\n", bsError.localizedDescription]];
        } else {
            [self appendOutput:@"  Foundation: OK\n"];
        }

        // UIKit metadata is generated at build time via gen_bridge_metadata.
        // If it wasn't bundled, that's not fatal — ObjC message dispatch still works.
        NSError *uikitError = nil;
        if (![NSBundle loadBridgeSupportForFramework:@"UIKit" error:&uikitError]) {
            [self appendOutput:[NSString stringWithFormat:
                @"  UIKit: skipped — %@\n", uikitError.localizedDescription]];
        } else {
            [self appendOutput:@"  UIKit: OK\n"];
        }

        NSError *coreGraphicsError = nil;
        if (![NSBundle loadBridgeSupportForFramework:@"CoreGraphics" error:&coreGraphicsError]) {
            [self appendOutput:[NSString stringWithFormat:
                @"  CoreGraphics: skipped — %@\n", coreGraphicsError.localizedDescription]];
        } else {
            [self appendOutput:@"  CoreGraphics: OK\n"];
        }

        // --- Load AppScript test scripts ---
        [self appendOutput:@"\nLoading scripts...\n"];

        NSError *loadError = nil;
        if (![[NSBundle mainBundle] loadScriptsWithError:&loadError]) {
            [self appendOutput:[NSString stringWithFormat:
                @"  FAILED — %@\n", loadError.localizedDescription]];
            [self appendOutput:@"\n*** HARNESS SETUP FAILED ***\n"];
            return;
        }
        [self appendOutput:@"  OK\n"];

        // --- Run tests ---
        [self appendOutput:@"\nRunning tests...\n\n"];

        // ASTestRunner is defined in AppScript, not ObjC. Resolve at runtime.
        Class runnerClass = NSClassFromString(@"ASTestRunner");
        if (runnerClass == Nil) {
            [self appendOutput:@"  FATAL: ASTestRunner class not found after loading scripts\n"];
            [self appendOutput:@"\n*** HARNESS SETUP FAILED ***\n"];
            return;
        }

        id runner = [[runnerClass alloc] init];
        NSArray *results = [(id<ASTestRunnerProtocol>)runner runAllTests];

        NSUInteger passed = 0;
        NSUInteger failed = 0;
        for (id result in results) {
            id name = [result valueForKey:@"testName"];
            id passedNum = [result valueForKey:@"passed"];
            BOOL didPass = [passedNum respondsToSelector:@selector(boolValue)]
                ? [passedNum boolValue] : NO;

            if (didPass) {
                passed++;
                [self appendOutput:[NSString stringWithFormat:@"  PASS %@\n", name]];
            } else {
                failed++;
                [self appendOutput:[NSString stringWithFormat:@"  FAIL %@\n", name]];
            }
        }

        [self appendOutput:[NSString stringWithFormat:
            @"\n%lu passed, %lu failed\n",
            (unsigned long)passed, (unsigned long)failed]];

        if (failed == 0) {
            [self appendOutput:@"\n*** ALL TESTS PASSED ***\n"];
        } else {
            [self appendOutput:@"\n*** TEST FAILURES ***\n"];
        }
    }
}

- (void)appendOutput:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_resultsView.text = [self->_resultsView.text stringByAppendingString:text];
        [self->_resultsView scrollRangeToVisible:NSMakeRange(
            self->_resultsView.text.length, 0)];
    });
}

@end
