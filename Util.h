#ifndef __UTIL_H
#define __UTIL_H

#include <os/log.h>
#include <plist.h>

typedef struct {
	char **strings;
	size_t count;
} string_list_t;

bool string_has_prefix(const char *str, const char* prefix);
bool string_has_suffix(const char* str, const char* suffix);
char *path_copy_basename(const char *path);
char *path_copy_dirname(const char *path);
string_list_t *string_list_create(void);
int string_list_resize(string_list_t *list, size_t newCount);
int string_list_append(string_list_t *list, const char *string);
bool string_list_contains(string_list_t *list, const char *string);
char *string_list_copy_description(string_list_t *list);
void log_string_list(const char *message, string_list_t *list);
string_list_t *string_list_create_from_plist_array(plist_object_t *array);

extern bool gShouldLog;
// 门控 os_log_debug_enabled：dlopen 热路径每调用两条 debug 日志，debug 未启用时
// 参数不求值、不格式化（Util.c log_string_list 已有同样写法）。error 日志不受影响。
#define os_log_dbg(args ...) if (gShouldLog && os_log_debug_enabled(OS_LOG_DEFAULT)) os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEBUG, args)
#define os_log_err(args ...) if (gShouldLog) os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, args)

#endif