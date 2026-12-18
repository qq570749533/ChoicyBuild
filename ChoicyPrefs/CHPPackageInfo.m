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

#import "CHPPackageInfo.h"
#import "CHPTweakList.h"
#include "../ChoicyJbRoot.h"

NSDictionary *g_packageNamesByIdentifier;
NSArray *g_packageInfos;

@implementation CHPPackageInfo

+ (void)ensureLoaded
{
	// 原来是 +load，在 bundle 被 dyld 加载的瞬间就固定结果。
	// 越狱环境里 jbroot 映射与 dpkg 目录可能稍后可用，+load 时机过早，
	// 一旦失败整个设置页就会永远拿不到包列表（表现为"插件故障排除"里软件包分组空白）。
	// 改成首次访问时加载。
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^ {
		[self loadPackageNames];
		[self loadAvailablePackages];
	});
}

+ (NSArray *)candidateDpkgInfoDirectories
{
	static NSArray *paths = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^ {
		NSArray *candidates = @[
			JBROOT_PATH_NSSTRING(@"/var/lib/dpkg/info"),
			@"/var/containers/Bundle/tweaksupport/var/lib/dpkg/info",
			@"/var/containers/Bundle/Application/.jbroot/var/lib/dpkg/info",
			@"/var/jb/var/lib/dpkg/info",
			@"/var/lib/dpkg/info"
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

+ (void)loadPackageNames
{
	NSMutableDictionary *packageNamesByIdentifierM = [NSMutableDictionary new];

	for (NSString *infoDirectory in [self candidateDpkgInfoDirectories]) {
		NSString *statusPath = [[infoDirectory stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"status"];
		NSString *status = [NSString stringWithContentsOfFile:statusPath encoding:NSUTF8StringEncoding error:nil];
		if (status.length == 0) continue;

		NSArray *statusSections = [status componentsSeparatedByString:@"\n\n"];
		[statusSections enumerateObjectsUsingBlock:^(NSString *packageInfoStr, NSUInteger idx, BOOL *stop) {
			if ([packageInfoStr hasPrefix:@"Package: "]) {
				NSArray *packageLines = [packageInfoStr componentsSeparatedByString:@"\n"];

				NSString *packageIDLine = packageLines.firstObject;
				NSString *packageID = [packageIDLine substringWithRange:NSMakeRange(9, packageIDLine.length-9)];
				__block NSString *packageName;

				[packageLines enumerateObjectsUsingBlock:^(NSString *line, NSUInteger idx, BOOL *stop) {
					if ([line hasPrefix:@"Name: "]) {
						packageName = [line substringWithRange:NSMakeRange(6, line.length-6)];
						*stop = YES;
					}
				}];

				if (packageName) {
					packageNamesByIdentifierM[packageID] = packageName;
				}
			}
		}];
	}

	g_packageNamesByIdentifier = packageNamesByIdentifierM.copy;
}

+ (void)loadAvailablePackages
{
	//Load all packages that have a dylib into g_packageInfos
	NSMutableArray *packageInfos = [NSMutableArray new];
	NSMutableSet *seenIdentifiers = [NSMutableSet new];

	for (NSString *infoDirectory in [self candidateDpkgInfoDirectories]) {
		NSDirectoryEnumerator *dirEnum = [[NSFileManager defaultManager] enumeratorAtPath:infoDirectory];
		if (!dirEnum) continue;

		NSString *filename;
		while (filename = [dirEnum nextObject]) {
			if ([filename hasSuffix:@".list"]) {
				NSString *packageID = [filename stringByDeletingPathExtension];
				if ([seenIdentifiers containsObject:packageID]) continue;
				[seenIdentifiers addObject:packageID];

				CHPPackageInfo *packageInfo = [[CHPPackageInfo alloc] initWithPackageIdentifier:packageID];
				// Filter out packages that do not have tweaks associated
				if (packageInfo.tweakDylibs.count) {
					[packageInfos addObject:packageInfo];
				}
			}
		}
	}

	g_packageInfos = packageInfos.copy;
}

+ (NSString *)diagnostics
{
	NSMutableArray *lines = [NSMutableArray new];
	for (NSString *infoDirectory in [self candidateDpkgInfoDirectories]) {
		NSUInteger packageCount = 0;
		for (NSString *filename in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:infoDirectory error:nil]) {
			if ([filename hasSuffix:@".list"]) packageCount++;
		}
		[lines addObject:[NSString stringWithFormat:@"%@ → %lu 个包", infoDirectory, (unsigned long)packageCount]];
	}
	[lines addObject:[NSString stringWithFormat:@"已识别带插件的包：%lu", (unsigned long)g_packageInfos.count]];
	return [lines componentsJoinedByString:@"\n"];
}

+ (instancetype)fetchPackageInfoForDylibName:(NSString *)dylibName
{
	[self ensureLoaded];
	__block CHPPackageInfo *result = nil;
	[g_packageInfos enumerateObjectsUsingBlock:^(CHPPackageInfo *info, NSUInteger idx, BOOL *stop) {
		if ([info.tweakDylibs containsObject:dylibName]) {
			result = info;
			*stop = YES;
		}
	}];
	return result;
}

+ (NSArray *)allInstalledPackages
{
	[self ensureLoaded];
	NSSortDescriptor *nameSortDescriptor = [[NSSortDescriptor alloc] initWithKey:@"name" ascending:YES selector:@selector(localizedCaseInsensitiveCompare:)];
	return [g_packageInfos sortedArrayUsingDescriptors:@[nameSortDescriptor]];
}

- (instancetype)initWithPackageIdentifier:(NSString *)packageID
{
	self = [super init];
	if (self) {
		_identifier = packageID;
		_name = g_packageNamesByIdentifier[packageID] ?: packageID;
		[self loadTweakDylibs];
	}
	return self;
}

- (void)loadTweakDylibs
{
	NSMutableArray *tweakDylibsM = [NSMutableArray new];
	NSMutableSet *seenDylibNames = [NSMutableSet new];

	for (NSString *infoDirectory in [CHPPackageInfo candidateDpkgInfoDirectories]) {
		NSString *dpkgInfoPath = [infoDirectory stringByAppendingPathComponent:[_identifier stringByAppendingString:@".list"]];
		NSString *dpkgInfo = [NSString stringWithContentsOfFile:dpkgInfoPath encoding:NSUTF8StringEncoding error:nil];
		if (dpkgInfo.length == 0) continue;

		[dpkgInfo enumerateLinesUsingBlock:^(NSString *infoLine, BOOL *stop) {
			if ([CHPTweakList isTweakLibraryPath:infoLine]) {
				NSString *dylibName = infoLine.lastPathComponent.stringByDeletingPathExtension;
				if ([seenDylibNames containsObject:dylibName]) return;
				[seenDylibNames addObject:dylibName];
				[tweakDylibsM addObject:dylibName];
			}
		}];
	}

	_tweakDylibs = tweakDylibsM.copy;
}

@end