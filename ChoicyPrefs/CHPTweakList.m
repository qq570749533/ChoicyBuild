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
			@"/var/containers/Bundle/Application/.jbroot/Library/MobileSubstrate/DynamicLibraries",
			@"/var/containers/Bundle/Application/.jbroot/usr/lib/TweakInject",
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

+ (NSArray *)existingInjectionLibrariesPaths
{
	// 这里刻意不做 fileExistsAtPath / isDirectory 预判。
	// roothide 的文件系统映射由 libroot 在调用层完成，stat 类接口不一定被完整覆盖，
	// 预判一旦失败就会把真实存在的插件目录判掉，页面表现就是插件列表整片空白。
	// 直接把全部候选交给枚举，枚举不到的目录自然贡献 0 条。
	return [self possibleInjectionLibrariesPaths];
}

+ (NSArray *)entriesOfDirectory:(NSString *)directory
{
	if (directory.length == 0) return @[];

	NSError *error = nil;
	NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:[NSURL fileURLWithPath:directory isDirectory:YES]
												   includingPropertiesForKeys:nil
																	  options:0
																		error:&error];
	if (!entries) {
		// URL 枚举在部分越狱环境（jbroot 虚拟路径 / 沙盒差异）下会失败，退回 path 枚举。
		NSMutableArray *urls = [NSMutableArray new];
		for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:&error]) {
			[urls addObject:[NSURL fileURLWithPath:[directory stringByAppendingPathComponent:name]]];
		}
		entries = [urls copy];
	}
	return entries ?: @[];
}

+ (NSString *)injectionLibrariesPath
{
	NSArray *existing = [self existingInjectionLibrariesPaths];

	// 关键：不能只取"第一个存在的目录"。roothide 下 /var/jb 常常存在但为空，
	// 一旦命中它，插件列表就会整片空白（看起来像排除功能失效）。
	// 这里优先返回真正读得到内容的那一个。
	for (NSString *directory in existing) {
		if ([self entriesOfDirectory:directory].count > 0) {
			return directory;
		}
	}

	// 抛异常会让整个 specifiers 构建中断（页面全空白），改为返回 nil 由调用方降级。
	return existing.firstObject;
}

+ (BOOL)isTweakLibraryPath:(NSString *)path
{
	if (![path.pathExtension isEqualToString:@"dylib"]) return NO;

	// dpkg 的 .list 里记录的是相对 jbroot 的逻辑路径（/Library/...、./Library/...），
	// 也可能是带 /var/jb 或 $JBROOT 前缀的绝对路径。不同越狱上逐字符比对前缀会漏判，
	// 导致包被判定为"不含插件"而从列表里整批过滤掉。这里按关键目录片段判定，
	// 与注入侧 dylib_is_tweak 的判据保持一致。
	if ([path containsString:@"/MobileSubstrate/DynamicLibraries/"]) return YES;
	if ([path containsString:@"/TweakInject/"]) return YES;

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
	NSMutableSet *seenDylibNames = [NSMutableSet new];
	NSMutableArray *report = [NSMutableArray new];

	NSArray *directories = [CHPTweakList existingInjectionLibrariesPaths];

	// 遍历所有存在的候选目录取并集：不同越狱（roothide / rootless / rootful）
	// 插件可能落在其中任意一个，且可能有一个是存在但为空的空壳目录。
	for (NSString *directory in directories) {
		NSArray *entries = [CHPTweakList entriesOfDirectory:directory];
		NSUInteger addedCount = 0;

		for (NSURL *URL in entries) {
			if (![[URL pathExtension] isEqualToString:@"plist"]) continue;

			NSURL *dylibURL = [[URL URLByDeletingPathExtension] URLByAppendingPathExtension:@"dylib"];
			if (![dylibURL checkResourceIsReachableAndReturnError:nil]) continue;

			NSString *dylibName = [[dylibURL.path lastPathComponent] stringByDeletingPathExtension];
			if ([seenDylibNames containsObject:dylibName]) continue;
			[seenDylibNames addObject:dylibName];

			CHPTweakInfo *tweakInfo = [[CHPTweakInfo alloc] initWithDylibPath:dylibURL.path plistPath:URL.path];
			if (!tweakInfo) continue;
			[tweakListM addObject:tweakInfo];
			addedCount++;
		}

		[report addObject:[NSString stringWithFormat:@"%@ → %lu 条",
					[directory stringByReplacingOccurrencesOfString:@"/var/containers/Bundle/tweaksupport" withString:@"$JBROOT"],
					(unsigned long)addedCount]];
	}

	if (directories.count == 0) {
		self.enumerationDiagnostics = [NSString stringWithFormat:@"未找到插件目录\njbroot: %@\n候选: %@",
					JBROOT_PATH_NSSTRING(@"/Library/MobileSubstrate/DynamicLibraries"),
					[CHPTweakList possibleInjectionLibrariesPaths]];
	}
	else {
		self.enumerationDiagnostics = [report componentsJoinedByString:@"\n"];
	}

	HBLogDebugWeak(@"Choicy: tweak enumeration\n%@", self.enumerationDiagnostics);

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