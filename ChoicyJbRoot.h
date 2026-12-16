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

#endif /* CHOICY_JBROOT_H */
