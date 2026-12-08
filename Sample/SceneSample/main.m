/* Teak Example -- Copyright (C) 2026 GoCarrot Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import "AppDelegate.h"
#import "SceneDelegate.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// Step 1:
// Import Teak into the main.m file to use the initialization method.
#import <Teak/Teak.h>

// -SceneSampleAppDelegateActivity YES gives the app delegate its own universal link handler, the
// setup where the scene delegate has none and only the app delegate handles links.
static BOOL SceneSampleAppDelegateContinueUserActivity(id self, SEL _cmd, UIApplication* application, NSUserActivity* activity, void (^restorationHandler)(NSArray*)) {
  NSLog(@"SceneSample: app delegate continueUserActivity %@", activity.webpageURL);
  return NO;
}

// -SceneSampleLogURLContexts YES gives the scene delegate a scene:openURLContexts: that only logs, to
// show which entry point a link arrived on.
static void SceneSampleLogURLContexts(id self, SEL _cmd, UIScene* scene, NSSet<UIOpenURLContext*>* contexts) API_AVAILABLE(ios(13.0)) {
  for (UIOpenURLContext* context in contexts) {
    NSLog(@"SceneSample: scene openURLContexts %@", context.URL);
  }
}

int main(int argc, char* argv[]) {
  @autoreleasepool {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SceneSampleAppDelegateActivity"]) {
      SEL sel = @selector(application:continueUserActivity:restorationHandler:);
      const char* types = protocol_getMethodDescription(@protocol(UIApplicationDelegate), sel, NO, YES).types;
      class_addMethod([AppDelegate class], sel, (IMP)SceneSampleAppDelegateContinueUserActivity, types);
    }
    if (@available(iOS 13, *)) {
      if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SceneSampleLogURLContexts"]) {
        SEL sel = @selector(scene:openURLContexts:);
        const char* types = protocol_getMethodDescription(@protocol(UISceneDelegate), sel, NO, YES).types;
        class_addMethod([SceneDelegate class], sel, (IMP)SceneSampleLogURLContexts, types);
      }
    }

    // Step 2:
    // Initialize Teak inside the @autoreleasepool but before UIApplicationMain() is called.
    [Teak initForApplicationId:@"613659812345256"                    // Use your Teak Application Id here.
                     withClass:[AppDelegate class]                   // Use the name of your main UIApplicationDelegate here.
                     andApiKey:@"41ff00cfd4cb85702e265aa3d5ab7858"]; // Use your Teak API Key here.

    // Show Teak's lifecycle callbacks and handled deep links on screen.
    SceneSampleInstallStatus();

    // Continue to our AppDelegate.m file for the next steps.

    return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
  }
}
