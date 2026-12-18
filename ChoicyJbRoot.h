#ifndef CHOICY_JBROOT_H
#define CHOICY_JBROOT_H

/*
 * 统一的越狱根路径适配头。
 *
 * - roothide 构建：链接 libroothide.dylib，使用其 jbroot/rootfs C++ 重载接口。
 *   mainline theos/headers 的 <rootless.h> 只暴露 libroot_dyn_*（rootless ABI），
 *   libroothide.dylib 并不导出这套符号，因此这里直接包含 roothide/roothide.h，
 *   并把工程沿用的 JBROOT_PATH* 宏映射到 jbroot 重载。
 *
 * - 其它构建（rootless/rootful）：保留原生 <rootless.h> 行为。
 */

#ifdef ROOTHIDE_BUILD
#  include <roothide/roothide.h>
#  define JBROOT_PATH(path)          jbroot(path)
#  define JBROOT_PATH_NSSTRING(path) jbroot(path)
#  define JBROOT_PATH_CSTRING(path)  jbroot(path)
#else
#  include <rootless.h>
#endif


#ifdef __OBJC__
#  import <Foundation/Foundation.h>
#endif

/*
 * 越狱根候选（按顺序尝试）。
 *
 * 不同 scheme 的根位置不同（roothide 的 jbroot、rootless 的 /var/jb、rootful 的 /），
 * 且 libroot 的路径映射不一定在每个进程里都完整生效，单点取值会整体失败。
 * 这里统一维护一份候选，各调用方拼上自己的子路径后逐个尝试，
 * 避免 dpkg 目录、插件目录等多处各写一份硬编码列表。
 */
#ifdef __OBJC__
/* 定义在 Shared.m：由自身镜像的真实路径反推越狱根 */
NSString *ChoicyResolvedJailbreakRoot(void);

static inline NSArray<NSString *> *ChoicyCandidateJailbreakRoots(void)
{
	NSMutableArray *roots = [NSMutableArray new];

	// 第一位用自身镜像反推出的真实根，它在本进程里必然可访问。
	NSString *ownRoot = ChoicyResolvedJailbreakRoot();
	if (ownRoot.length > 1 && ![roots containsObject:ownRoot]) {
		[roots addObject:ownRoot];
	}

#ifdef ROOTHIDE_BUILD
	NSString *jbrootPath = jbroot(@"");
	if ([jbrootPath isKindOfClass:[NSString class]] && jbrootPath.length > 1) {
		while ([jbrootPath hasSuffix:@"/"]) {
			jbrootPath = [jbrootPath substringToIndex:jbrootPath.length - 1];
		}
		if (jbrootPath.length > 1 && ![roots containsObject:jbrootPath]) {
			[roots addObject:jbrootPath];
		}
	}
#else
	[roots addObject:@"/var/jb"];
#endif

	for (NSString *candidate in @[
			@"/var/containers/Bundle/tweaksupport",
			@"/var/containers/Bundle/Application/.jbroot",
			@"/var/jb",
			@""]) {
		if (![roots containsObject:candidate]) {
			[roots addObject:candidate];
		}
	}

	return roots;
}
#endif

#endif /* CHOICY_JBROOT_H */
