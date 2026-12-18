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
static NSString *g_activeDpkgInfoDirectory;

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
		NSMutableArray *candidates = [NSMutableArray new];
		for (NSString *root in ChoicyCandidateJailbreakRoots()) {
			NSString *candidate = [root stringByAppendingString:@"/var/lib/dpkg/info"];
			if (![candidates containsObject:candidate]) {
				[candidates addObject:candidate];
			}
		}
		paths = [candidates copy];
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

		// dpkg 数据库只存在一份，读到就不再试后面的候选。
		break;
	}

	g_packageNamesByIdentifier = packageNamesByIdentifierM.copy;
}

+ (void)loadAvailablePackages
{
	//Load all packages that have a dylib into g_packageInfos
	NSMutableArray *packageInfos = [NSMutableArray new];

	// dpkg 数据库实际只存在于一个位置。先按候选顺序找出真正含 .list 的目录，
	// 记下来供后续按包读取 .list 使用，避免每个包都把全部候选举一遍。
	NSString *infoDirectory = g_activeDpkgInfoDirectory;
	if (!infoDirectory) {
		for (NSString *candidate in [self candidateDpkgInfoDirectories]) {
			for (NSString *filename in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:candidate error:nil]) {
				if ([filename hasSuffix:@".list"]) {
					infoDirectory = candidate;
					break;
				}
			}
			if (infoDirectory) break;
		}
		g_activeDpkgInfoDirectory = infoDirectory;
	}

	if (infoDirectory) {
		NSDirectoryEnumerator *dirEnum = [[NSFileManager defaultManager] enumeratorAtPath:infoDirectory];
		NSString *filename;
		while (filename = [dirEnum nextObject]) {
			if (![filename hasSuffix:@".list"]) continue;

			CHPPackageInfo *packageInfo = [[CHPPackageInfo alloc] initWithPackageIdentifier:[filename stringByDeletingPathExtension]];
			// Filter out packages that do not have tweaks associated
			if (packageInfo.tweakDylibs.count) {
				[packageInfos addObject:packageInfo];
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

	NSMutableArray *directories = [NSMutableArray new];
	if (g_activeDpkgInfoDirectory) [directories addObject:g_activeDpkgInfoDirectory];
	for (NSString *candidate in [CHPPackageInfo candidateDpkgInfoDirectories]) {
		if (![directories containsObject:candidate]) [directories addObject:candidate];
	}

	for (NSString *infoDirectory in directories) {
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