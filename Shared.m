// Copyright (c) 2019-2021 Lars Fröder

// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:

// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.

// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

#import "Shared.h"
#include "ChoicyJbRoot.h"

#import <dlfcn.h>

/*
 * 从自身镜像的真实路径反推越狱根。
 *
 * ChoicyPrefs.bundle 就装在越狱根的 Library/PreferenceBundles 下，dladdr 拿到的
 * 是该 bundle 的镜像路径。它能被 dyld 成功加载，说明这条路径在本进程里一定可访问，
 * 因此"镜像路径截掉越狱内相对部分"得到的根，比 jbroot() 或任何硬编码常量都可靠：
 * 不同 RootHide / rootless 布局下根的真实位置（/var/containers/Bundle/tweaksupport、
 * /private/preboot/<uuid>/... 等）各不相同，猜路径必然有踩空的一天。
 */
NSString *ChoicyResolvedJailbreakRoot(void)
{
	static NSString *root = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^ {
		root = @"";
		Dl_info info;
		if (dladdr((void *)ChoicyResolvedJailbreakRoot, &info) != 0 && info.dli_fname) {
			NSString *imagePath = [NSString stringWithUTF8String:info.dli_fname];
			// 自身可能位于 <root>/Library/... 或 <root>/usr/lib/...
			for (NSString *marker in @[@"/Library/PreferenceBundles/", @"/Library/PreferenceLoader/", @"/Library/MobileSubstrate/", @"/Library/Frameworks/", @"/usr/lib/"]) {
				NSRange range = [imagePath rangeOfString:marker];
				if (range.location != NSNotFound) {
					root = [imagePath substringToIndex:range.location];
					break;
				}
			}
		}
	});
	return root;
}


BOOL parseNumberBool(id number, BOOL default_)
{
	if (!number) return default_;
	if (![number isKindOfClass:[NSNumber class]]) return default_;
	return ((NSNumber *)number).boolValue;
}

NSInteger parseNumberInteger(id number, NSInteger default_)
{
	if (!number) return default_;
	if (![number isKindOfClass:[NSNumber class]]) return default_;
	return ((NSNumber *)number).integerValue;
}

NSString *localize(NSString *key)
{	
	static NSBundle *CHBundle;
	static NSDictionary *englishLocalizations;

	if (key == nil) {
		return nil;
	}

	if (!CHBundle) {
		CHBundle = [NSBundle bundleWithPath:JBROOT_PATH_NSSTRING(@"/Library/Application Support/Choicy.bundle")];
	}

	NSString *localizedString = [CHBundle localizedStringForKey:key value:key table:nil];

	if ([localizedString isEqualToString:key]) {
		if (!englishLocalizations) {
			englishLocalizations = [NSDictionary dictionaryWithContentsOfFile:[CHBundle pathForResource:@"Localizable" ofType:@"strings" inDirectory:@"en.lproj"]];
		}

		//If no localization was found, fallback to english
		NSString *engString = [englishLocalizations objectForKey:key];

		if (engString) {
			return engString;
		}
		else {
			//If an english localization was not found, just return the key itself
			return key;
		}
	}

	return localizedString;
}

NSDictionary *processPreferencesForApplication(NSDictionary *preferences, NSString *applicationID)
{
	NSDictionary *appSettings = [preferences objectForKey:kChoicyPrefsKeyAppSettings];
	return [appSettings objectForKey:applicationID];
}

NSDictionary *processPreferencesForDaemon(NSDictionary *preferences, NSString *daemonDisplayName)
{
	NSDictionary *daemonSettings = [preferences objectForKey:kChoicyPrefsKeyDaemonSettings];
	return [daemonSettings objectForKey:daemonDisplayName];
}