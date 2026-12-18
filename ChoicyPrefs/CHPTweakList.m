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

#import "CHPTweakList.h"
#import "CHPTweakInfo.h"
#import "CHPDaemonInfo.h"
#import "CHPMachoParser.h"
#import "../Shared.h"
#import "../HBLogWeak.h"
#include "../ChoicyJbRoot.h"

@implementation CHPTweakList

+ (instancetype)sharedInstance
{
	static CHPTweakList *sharedInstance = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^ {
		//Initialise instance
		sharedInstance = [[CHPTweakList alloc] init];
	});
	return sharedInstance;
}

+ (NSArray *)possibleInjectionLibrariesPaths
{
	// jbroot-based 逻辑路径，由对应 scheme 的路径宏转换为真实可访问路径；
	// /var/containers/Bundle/tweaksupport 与 /var/jb 两条为裸路径兜底。
	// 结果只解析一次并缓存：isTweakLibraryPath 会在每个安装包清单的逐行判定中被调用，
	// 避免重复构造数组与重复解析 jbroot。
	static NSArray *paths = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSArray *candidates = @[
			JBROOT_PATH_NSSTRING(@"/Library/MobileSubstrate/DynamicLibraries"),
			JBROOT_PATH_NSSTRING(@"/usr/lib/TweakInject"),
			@"/var/containers/Bundle/tweaksupport/Library/MobileSubstrate/DynamicLibraries",
			@"/var/containers/Bundle/tweaksupport/usr/lib/TweakInject",
			@"/var/jb/Library/MobileSubstrate/DynamicLibraries",
			@"/var/jb/usr/lib/TweakInject"
		];

		NSMutableArray *unique = [NSMutableArray new];
		for (NSString *candidate in candidates) {
			if (![candidate isKindOfClass:[NSString class]] || candidate.length == 0) continue;
			if ([unique containsObject:candidate]) continue;
			[unique addObject:candidate];
		}
		paths = [unique copy];
	});
	return paths;
}

+ (NSString *)injectionLibrariesPath
{
	for (NSString *possibleInjectionLibrariesPath in [self possibleInjectionLibrariesPaths]) {
		BOOL isDirectory = NO;
		if ([[NSFileManager defaultManager] fileExistsAtPath:possibleInjectionLibrariesPath isDirectory:&isDirectory] && isDirectory) {
			return possibleInjectionLibrariesPath;
		}
	}

	// 这里不能抛异常：specifiers 构建过程中抛出会让整个页面直接失败（表现为列表全空白），
	// 返回 nil 后由调用方降级成空列表，至少页面其余分组仍可正常显示。
	return nil;
}

+ (BOOL)isTweakLibraryPath:(NSString *)path
{
	if (![path.pathExtension isEqualToString:@"dylib"]) return NO;

	for (NSString *possibleInjectionLibrariesPath in [self possibleInjectionLibrariesPaths]) {
		if ([path hasPrefix:possibleInjectionLibrariesPath]) return YES;
	}

	return NO;
}

+ (NSURL *)injectionLibrariesURL
{
	NSString *path = [self injectionLibrariesPath];
	if (!path) return nil;

#if defined(ROOTHIDE_BUILD) || defined(ROOTLESS_BUILD)
	// jbroot 路径是进程内虚拟路径，由 libroot/roothide 在文件系统调用层映射到真实目录。
	// 对它做 realpath 会得到沙盒进程不可直接访问的真实路径，随后目录枚举返回空，
	// 设置页的插件列表（含"插件故障排除"里的软件包列表）就整片空白，无法勾选排除。
	return [NSURL fileURLWithPath:path isDirectory:YES];
#else
	return [NSURL fileURLWithPath:path].URLByResolvingSymlinksInPath;
#endif
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		[self updateTweakList];
	}
	return self;
}

- (void)updateTweakList
{
	NSMutableArray *tweakListM = [NSMutableArray new];

	NSURL *directoryURL = [CHPTweakList injectionLibrariesURL];
	if (!directoryURL) {
		HBLogDebugWeak(@"Choicy: unable to locate tweak directory, candidates: %@", [CHPTweakList possibleInjectionLibrariesPaths]);
		self.tweakList = @[];
		return;
	}

	NSError *enumerationError = nil;
	NSArray *dynamicLibraries = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:directoryURL includingPropertiesForKeys:nil options:0 error:&enumerationError];

	if (!dynamicLibraries) {
		// URL 枚举在部分越狱环境（jdroot 虚拟路径 / 沙盒差异）下会失败，退回 path 枚举再试一次。
		HBLogDebugWeak(@"Choicy: contentsOfDirectoryAtURL failed for %@ (%@), retrying with path API", directoryURL.path, enumerationError);
		NSMutableArray *urls = [NSMutableArray new];
		for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directoryURL.path error:&enumerationError]) {
			[urls addObject:[directoryURL URLByAppendingPathComponent:name]];
		}
		dynamicLibraries = [urls copy];
		HBLogDebugWeak(@"Choicy: path API returned %lu entries for %@ (%@)", (unsigned long)dynamicLibraries.count, directoryURL.path, enumerationError);
	}

	for (NSURL *URL in dynamicLibraries) {
		if ([[URL pathExtension] isEqualToString:@"plist"]) {
			NSURL *dylibURL = [[URL URLByDeletingPathExtension] URLByAppendingPathExtension:@"dylib"];
			if ([dylibURL checkResourceIsReachableAndReturnError:nil]) {
				CHPTweakInfo *tweakInfo = [[CHPTweakInfo alloc] initWithDylibPath:dylibURL.path plistPath:URL.path];
				[tweakListM addObject:tweakInfo];
			}
		}
	}

	[tweakListM sortUsingSelector:@selector(caseInsensitiveCompare:)];

	self.tweakList = [tweakListM copy];
}

- (NSArray *)tweakListForExecutableAtPath:(NSString *)executablePath
{
	HBLogDebugWeak(@"tweakListForExecutableAtPath:%@", executablePath);
	if (!executablePath) return nil;

	NSString *bundleID = [NSBundle bundleWithPath:executablePath.stringByDeletingLastPathComponent].bundleIdentifier;
	NSString *executableName = executablePath.lastPathComponent;
	NSSet *linkedFrameworks = [[CHPMachoParser sharedInstance] frameworkBundleIdentifiersForMachoAtPath:executablePath];

	NSMutableArray *tweakListForExecutable = [NSMutableArray new];
	[self.tweakList enumerateObjectsUsingBlock:^(CHPTweakInfo *tweakInfo, NSUInteger idx, BOOL *stop) {
		if (bundleID) {
			if ([tweakInfo.filterBundles containsObject:bundleID]) {
				[tweakListForExecutable addObject:tweakInfo];
				return;
			}
		}

		if (executableName) {
			if ([tweakInfo.filterExecutables containsObject:executableName]) {
				[tweakListForExecutable addObject:tweakInfo];
				return;
			}
		}
		
		if (linkedFrameworks) {
			[linkedFrameworks enumerateObjectsUsingBlock:^(NSString *frameworkID, BOOL *stop) {
				if ([tweakInfo.filterBundles containsObject:frameworkID]) {
					[tweakListForExecutable addObject:tweakInfo];
					*stop = YES;
				}
			}];
		}
	}];

	return tweakListForExecutable;
}

- (BOOL)oneOrMoreTweaksInjectIntoExecutableAtPath:(NSString *)executablePath
{
	for (CHPTweakInfo *tweakInfo in [self tweakListForExecutableAtPath:executablePath]) {
		if ([tweakInfo.dylibName containsString:@"Choicy"]) {
			continue;
		}
		
		return YES;
	}

	return NO;
}

- (BOOL)isTweak:(CHPTweakInfo *)tweak hiddenForApplicationWithIdentifier:(NSString *)applicationID
{
	if ([applicationID isEqualToString:kSpringboardBundleID]) {
		if ([kAlwaysInjectSpringboard containsObject:tweak.dylibName]) {
			return YES;
		}
	}

	if ([applicationID isEqualToString:kPreferencesBundleID]) {
		if ([kAlwaysInjectPreferences containsObject:tweak.dylibName]) {
			return YES;
		}
	}

	return [kAlwaysInjectGlobal containsObject:tweak.dylibName];
}

- (BOOL)isTweakHiddenForAnyProcess:(CHPTweakInfo *)tweak
{
	if ([self isTweak:tweak hiddenForApplicationWithIdentifier:kSpringboardBundleID]) {
		return YES;
	}

	if ([self isTweak:tweak hiddenForApplicationWithIdentifier:kPreferencesBundleID]) {
		return YES;
	}

	return NO;
}

@end