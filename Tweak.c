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

#include <mach/mach.h>
#include <stdlib.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <libgen.h>
#include <os/log.h>
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>
#include <limits.h>
#include <sys/sysctl.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include "ChoicyJbRoot.h"
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <ptrauth.h>
#include <litehook.h>
#include "dyld_interpose.h"
#include "Util.h"

void *(*dlopen_orig)(const char*, int);
void *dlopen_hook(const char *path, int mode);

void *(*dyld_dlopen_orig)(const void *, const char*, int);
void *dyld_dlopen_hook(const void *dyld, const char *path, int mode);

bool gShouldLog = true;

#define kEnvDeniedTweaksOverride "CHOICY_DENIED_TWEAKS_OVERRIDE"
#define kEnvAllowedTweaksOverride "CHOICY_ALLOWED_TWEAKS_OVERRIDE"
#define kEnvOverwriteGlobalConfigurationOverride "CHOICY_OVERWRITE_GLOBAL_TWEAK_CONFIGURATION_OVERRIDE"
#define kChoicyPrefsPlistPath JBROOT_PATH("/var/mobile/Library/Preferences/com.opa334.choicyprefs.plist")
#define kChoicyPrefsKeyGlobalDeniedTweaks "globalDeniedTweaks"
#define kChoicyPrefsKeyAppSettings "appSettings"
#define kChoicyPrefsKeyDaemonSettings "daemonSettings"
#define kChoicyProcessPrefsKeyTweakInjectionDisabled "tweakInjectionDisabled"
#define kChoicyProcessPrefsKeyCustomTweakConfigurationEnabled "customTweakConfigurationEnabled"
#define kChoicyProcessPrefsKeyAllowDenyMode "allowDenyMode"
#define kChoicyProcessPrefsKeyDeniedTweaks "deniedTweaks"
#define kChoicyProcessPrefsKeyAllowedTweaks "allowedTweaks"
#define kChoicyProcessPrefsKeyOverwriteGlobalTweakConfiguration "overwriteGlobalTweakConfiguration"
#define kPreferencesBundleID "com.apple.Preferences"
#define kSpringboardBundleID "com.apple.springboard"

enum {
	PROCESS_TYPE_BINARY,
	PROCESS_TYPE_APP,
	PROCESS_TYPE_PLUGIN,
};

char *gExecutablePath = NULL;
char *gBundleIdentifier = NULL;
int gProcessType = 0;

bool gTweakInjectionDisabled = false;

string_list_t *gAllowedTweaks = NULL;
string_list_t *gDeniedTweaks = NULL;
string_list_t *gGlobalDeniedTweaks = NULL;

void parse_allow_deny_list(const char *listStr, string_list_t **listOut)
{
	if (!listStr || !listOut) return;

	string_list_t *list = string_list_create();
	if (!list) return;

	char *listStrCopy = strdup(listStr);
	char *curString = strtok(listStrCopy, ":");
	while (curString != NULL) {
		if (string_list_append(list, curString) != 0) break;
		curString = strtok(NULL, ":");
	}
	free(listStrCopy);

	*listOut = list;
}

void load_global_preferences(plist_object_t *preferencesDict, plist_object_t *processPreferencesDict)
{
	bool overwriteGlobalConfig = false;
	char *overwriteEnvConfigStr = getenv(kEnvOverwriteGlobalConfigurationOverride);
	if (overwriteEnvConfigStr) {
		overwriteGlobalConfig = !strcmp(overwriteEnvConfigStr, "1");
	}
	else if (processPreferencesDict) {
		overwriteGlobalConfig = plist_dict_get_bool(processPreferencesDict, kChoicyProcessPrefsKeyOverwriteGlobalTweakConfiguration);
	}

	if (!overwriteGlobalConfig) {
		plist_object_t *globalDeniedTweaksArr = plist_dict_get_array(preferencesDict, kChoicyPrefsKeyGlobalDeniedTweaks);
		if (globalDeniedTweaksArr && plist_object_is_array(globalDeniedTweaksArr)) {
			gGlobalDeniedTweaks = string_list_create_from_plist_array(globalDeniedTweaksArr);
		}
	}
}

void load_process_preferences(plist_object_t *preferencesDict, plist_object_t *processPreferencesDict)
{
	// There are two possible cases how we can get here with kChoicyProcessPrefsKeyTweakInjectionDisabled=true in the plist
	// (Since normally that option will also prevent this dylib from injecting, meaning our code would not execute in the first place)
	// 1) The process is not an app spawned by SpringBoard (Since we can only set _SafeMode variables from SpringBoard/runningboardd)
	// 2) The process was launched via the "Launch with Tweaks" haptic touch option on SpringBoard
	// We can differentiate between the two, because 2) will also set the "_ChoicyInjectionEnabledFromSpringBoard" env variable
	if (getenv("_ChoicyInjectionEnabledFromSpringBoard")) {
		gTweakInjectionDisabled = false;
	}
	else {
		gTweakInjectionDisabled = plist_dict_get_bool(processPreferencesDict, kChoicyProcessPrefsKeyTweakInjectionDisabled);
	}

	bool customTweakConfigurationEnabled = plist_dict_get_bool(processPreferencesDict, kChoicyProcessPrefsKeyCustomTweakConfigurationEnabled);
	os_log_dbg("Process preferences: tweakInjectionDisabled=%d, customTweakConfigurationEnabled=%d", gTweakInjectionDisabled, customTweakConfigurationEnabled);
	if (customTweakConfigurationEnabled) {
		int64_t allowDenyMode = 1;

		plist_object_t *allowDenyModeVal = plist_dict_get(processPreferencesDict, kChoicyProcessPrefsKeyAllowDenyMode);
		if (allowDenyModeVal && plist_object_is_number(allowDenyModeVal)) {
			allowDenyMode = plist_number_get_value_i64(allowDenyModeVal);
		}

		if (allowDenyMode == 2) { // DENY
			plist_object_t *deniedTweaksArr = plist_dict_get_array(processPreferencesDict, kChoicyProcessPrefsKeyDeniedTweaks);
			if (deniedTweaksArr) {
				gDeniedTweaks = string_list_create_from_plist_array(deniedTweaksArr);
			}
		}
		else if (allowDenyMode == 1) { // ALLOW
			plist_object_t *allowedTweaksArr = plist_dict_get_array(processPreferencesDict, kChoicyProcessPrefsKeyAllowedTweaks);
			if (allowedTweaksArr) {
				gAllowedTweaks = string_list_create_from_plist_array(allowedTweaksArr);
			}
			else {
				// 允许模式下一个插件都没勾选时，偏好里根本不会有 allowedTweaks 键。
				// 这里必须建一个空列表（语义：除勾选者外一律不加载），
				// 否则 gAllowedTweaks 为 NULL，下面的放行判定会被整体跳过，导致"自定义允许"完全失效。
				gAllowedTweaks = string_list_create();
			}
		}
	}
}

void load_process_info(void)
{
	// Load executable path
	uint32_t executablePathSize = 0;
	_NSGetExecutablePath(NULL, &executablePathSize);
	gExecutablePath = malloc(executablePathSize);
	_NSGetExecutablePath(gExecutablePath, &executablePathSize);

	// Calling os_log from inside logd or notifyd deadlocks the system, prevent that...
	if (!strcmp(gExecutablePath, "/usr/libexec/logd") || !strcmp(gExecutablePath, "/usr/sbin/notifyd")) gShouldLog = false;

	// Load process type
	char *executableDir = path_copy_dirname(gExecutablePath);
	if (string_has_suffix(executableDir, ".app"))		 gProcessType = PROCESS_TYPE_APP;
	else if (string_has_suffix(executableDir, ".appex")) gProcessType = PROCESS_TYPE_PLUGIN;
	else												 gProcessType = PROCESS_TYPE_BINARY;

	os_log_dbg("Identified process type: %d\n", gProcessType);

	// Load application identifier
	size_t infoPlistPathSize = strlen(executableDir) + strlen("/Info.plist") + 1;
	char infoPlistPath[infoPlistPathSize];
	strlcpy(infoPlistPath, executableDir, infoPlistPathSize);
	strlcat(infoPlistPath, "/Info.plist", infoPlistPathSize);
	free(executableDir);
	if ((gProcessType == PROCESS_TYPE_APP || gProcessType == PROCESS_TYPE_PLUGIN) && access(infoPlistPath, R_OK) == 0) {
		plist_object_t *infoDict = plist_open(infoPlistPath, NULL, 0);
		if (plist_object_is_dict(infoDict)) {
			char *bundleIdentifier = plist_copy_string(plist_dict_get(infoDict, "CFBundleIdentifier"));
			if (bundleIdentifier) {
				gBundleIdentifier = bundleIdentifier;
				os_log_dbg("Identified bundle identifier: %{PUBLIC}s", gBundleIdentifier);
			}
		}
		plist_close(infoDict);
	}

	// Load overwrites from environment
	parse_allow_deny_list(getenv(kEnvDeniedTweaksOverride), &gDeniedTweaks);
	if (gDeniedTweaks) {
		log_string_list("Loaded denied tweaks from environment", gDeniedTweaks);
	}
	parse_allow_deny_list(getenv(kEnvAllowedTweaksOverride), &gAllowedTweaks);
	if (gAllowedTweaks) {
		log_string_list("Loaded allowed tweaks from environment", gAllowedTweaks);
	}

	// Load preferences
	plist_object_t *preferencesDict = plist_open(kChoicyPrefsPlistPath, NULL, 0);
	if (preferencesDict) {
		if (plist_object_is_dict(preferencesDict)) {
			plist_object_t *processPreferencesDict = NULL;

			if (gBundleIdentifier) {
				plist_object_t *appPreferencesDict = plist_dict_get_dict(preferencesDict, kChoicyPrefsKeyAppSettings);
				if (appPreferencesDict && plist_object_is_dict(appPreferencesDict)) {
					processPreferencesDict = plist_dict_get_dict(appPreferencesDict, gBundleIdentifier);
				}
			}
			else {
				plist_object_t *daemonPreferencesDict = plist_dict_get_dict(preferencesDict, kChoicyPrefsKeyDaemonSettings);
				if (daemonPreferencesDict && plist_object_is_dict(daemonPreferencesDict)) {
					const char *executableName = strrchr(gExecutablePath, '/');
					if (executableName) {
						processPreferencesDict = plist_dict_get_dict(daemonPreferencesDict, (char *)&executableName[1]);
					}
				}
			}

			// Load global preferences
			load_global_preferences(preferencesDict, processPreferencesDict);
			if (gGlobalDeniedTweaks) {
				log_string_list("Loaded globally denied tweaks", gGlobalDeniedTweaks);
			}

			// If neither the allow nor the deny list has been overwritten from the environment, load them from preferences
			if (!gDeniedTweaks && !gAllowedTweaks && processPreferencesDict) {
				load_process_preferences(preferencesDict, processPreferencesDict);
				if (gDeniedTweaks) {
					log_string_list("Loaded denied tweaks from process preferences", gDeniedTweaks);
				}
				if (gAllowedTweaks) {
					log_string_list("Loaded allowed tweaks from process preferences", gAllowedTweaks);
				}
			}
		}
		plist_close(preferencesDict);
	}
	else if (gShouldLog) {
		os_log_err("Choicy failed to load preferences");
	}
}

bool dylib_is_tweak(const char *dylibPath)
{
	if (!dylibPath) return false;

	bool isTweak = false;
	if (string_has_suffix(dylibPath, ".dylib") &&
	    (strstr(dylibPath, "/TweakInject/") || strstr(dylibPath, "/MobileSubstrate/DynamicLibraries/"))) {
		// 固定缓冲替代 VLA：超长路径直接判非 tweak（原 VLA 长度来自外部路径）。
		char plistPath[PATH_MAX];
		size_t dylibPathLength = strlen(dylibPath);
		if (dylibPathLength + 1 > sizeof(plistPath)) return false;
		memcpy(plistPath, dylibPath, dylibPathLength + 1);
		memcpy(&plistPath[dylibPathLength - 5], "plist", 6); // 只换 "dylib" 五字，保留点号

		if (access(plistPath, R_OK) == 0) {
			plist_object_t *tweakPlist = plist_open(plistPath, NULL, 0);
			if (tweakPlist) {
				plist_object_t *filterDict = plist_dict_get_dict(tweakPlist, "Filter");
				if (filterDict && plist_object_is_dict(filterDict)) {
					for (uint16_t i = 0; i < plist_dict_get_count(filterDict); i++) {
						plist_object_t *value = plist_dict_get_value_at_idx(filterDict, i);
						if (plist_object_is_array(value)) {
							if (plist_array_get_count(value) > 0) {
								isTweak = true;
								break;
							}
						}
					}
				}
				plist_close(tweakPlist);
			}
		}
	}
	return isTweak;
}

// 判定结果按完整路径记忆化：名单/偏好在进程生命周期内不变（改配置靠重启
// 进程生效），同一 dylib 重复 dlopen 不再重解析 Filter plist、线性扫三名单、
// 分配 basename。固定 512 槽开放寻址，表满时不写入（退化为逐次判定）；
// dlopen 可并发调用，查表/写入持锁，判定本身在锁外。
#define kDecisionCacheSlots 512
typedef struct {
	char *path;
	bool allowed;
	bool used;
} decision_cache_entry_t;
static decision_cache_entry_t gDecisionCache[kDecisionCacheSlots];
static pthread_mutex_t gDecisionCacheLock = PTHREAD_MUTEX_INITIALIZER;

static unsigned decision_cache_hash(const char *str)
{
	unsigned hash = 5381;
	for (const unsigned char *p = (const unsigned char *)str; *p; p++) {
		hash = hash * 33 + *p;
	}
	return hash;
}

static bool should_load_dylib_uncached(const char *dylibPath, const char *dylibName)
{

	if (!strcmp(dylibName, "   Choicy")) return true;

	os_log_dbg("Checking whether %{public}s.dylib should be loaded...", dylibName);

	if (dylib_is_tweak(dylibPath)) {
		// dylibs crucial for Choicy itself to work
		if (gProcessType == PROCESS_TYPE_APP && gBundleIdentifier) {
			if (!strcmp(gBundleIdentifier, kPreferencesBundleID)) {
				if (!strcmp(dylibName, "PreferenceLoader") || !strcmp(dylibName, "preferred")) {
					os_log_dbg("%{public}s.dylib ✅ (crucial)", dylibName);
					return true;
				}
			}
			else if (!strcmp(gBundleIdentifier, kSpringboardBundleID)) {
				if (!strcmp(dylibName, "ChoicySB")) {
					os_log_dbg("%{public}s.dylib ✅ (crucial)", dylibName);
					return true;
				}
			}
		}

		if (gTweakInjectionDisabled) {
			os_log_dbg("%{public}s.dylib ❌ (tweak injection disabled)", dylibName);
			return false;
		}

		bool tweakIsAllowed = string_list_contains(gAllowedTweaks, dylibName);
		bool tweakIsDenied = string_list_contains(gDeniedTweaks, dylibName);
		bool tweakIsGloballyDenied = string_list_contains(gGlobalDeniedTweaks, dylibName);

		if (tweakIsGloballyDenied) {
			os_log_dbg("%{public}s.dylib ❌ (disabled in global tweak configuration)", dylibName);
			return false;
		}

		if (gAllowedTweaks && !tweakIsAllowed) {
			os_log_dbg("%{public}s.dylib ❌ (custom tweak configuration on allow and tweak not allowed)", dylibName);
			return false;
		}

		if (gDeniedTweaks && tweakIsDenied) {
			os_log_dbg("%{public}s.dylib ❌ (custom tweak configuration on deny and tweak denied)", dylibName);
			return false;
		}
	}
	else {
		os_log_dbg("%{public}s.dylib ✅ (not a tweak)", dylibName);
		return true;
	}

	os_log_dbg("%{public}s.dylib ✅ (allowed)", dylibName);
	return true;
}

bool should_load_dylib(const char *dylibPath)
{
	if (!dylibPath || !string_has_suffix(dylibPath, ".dylib")) return true;

	pthread_mutex_lock(&gDecisionCacheLock);
	unsigned slot = decision_cache_hash(dylibPath) % kDecisionCacheSlots;
	decision_cache_entry_t *entry = NULL;
	for (unsigned probe = 0; probe < kDecisionCacheSlots; probe++) {
		decision_cache_entry_t *candidate = &gDecisionCache[(slot + probe) % kDecisionCacheSlots];
		if (!candidate->used) { entry = candidate; break; }
		if (!strcmp(candidate->path, dylibPath)) {
			bool cached = candidate->allowed;
			pthread_mutex_unlock(&gDecisionCacheLock);
			return cached;
		}
	}
	pthread_mutex_unlock(&gDecisionCacheLock);

	// basename 去掉 ".dylib" 后缀，固定缓冲无分配无 VLA；超长名不可能命中
	// 名单，按非 tweak 放行（与 dylib_is_tweak 的超长处理一致）。
	const char *base = strrchr(dylibPath, '/');
	base = base ? base + 1 : dylibPath;
	size_t nameLength = strlen(base);
	if (nameLength <= 6 || nameLength - 6 >= 256) return true;
	char dylibName[256];
	memcpy(dylibName, base, nameLength - 6);
	dylibName[nameLength - 6] = '\0';

	bool allowed = should_load_dylib_uncached(dylibPath, dylibName);

	if (entry) {
		pthread_mutex_lock(&gDecisionCacheLock);
		if (!entry->used) {
			entry->path = strdup(dylibPath);
			if (entry->path) {
				entry->allowed = allowed;
				entry->used = true;
			}
		}
		pthread_mutex_unlock(&gDecisionCacheLock);
	}
	return allowed;
}

void *(*dlopen_from_orig)(const char*, int, void *) = NULL;
void *dlopen_from_hook(const char *path, int mode, void *lr)
{
	if (path) {
		if (!should_load_dylib(path)) {
			return NULL;
		}
	}
	if (!dlopen_from_orig) return NULL;
	return dlopen_from_orig(path, mode, lr);
}

void *(*dyld_dlopen_from_orig)(const void *, const char*, int, void *) = NULL;
void *dyld_dlopen_from_hook(const void *dyld, const char *path, int mode, void *lr)
{
	if (path) {
		if (!should_load_dylib(path)) {
			return NULL;
		}
	}
	if (!dyld_dlopen_from_orig) return NULL;
	return dyld_dlopen_from_orig(dyld, path, mode, lr);
}

const struct mach_header *find_tweak_loader_mach_header(const char **pathOut)
{
	const char *tweakLoaderPaths[] = {
		JBROOT_PATH("/usr/lib/TweakLoader.dylib"),													 // Ellekit (Rootless Standard)
		JBROOT_PATH("/usr/lib/substitute-loader.dylib"),											 // Substitute
		JBROOT_PATH("/usr/lib/TweakInject.dylib"),													 // libhooker
		JBROOT_PATH("/usr/lib/substrate/SubstrateLoader.dylib"),									 // Substrate
		JBROOT_PATH("/Library/Frameworks/CydiaSubstrate.framework/Libraries/SubstrateLoader.dylib"), // Substrate (Older versions)
		JBROOT_PATH("/usr/lib/Sonar/libsonar.dylib"),												 // Sonar
	};

	bool foundTweakLoader = false;
	struct stat tweakLoaderStat;
	for (int k = 0; k < sizeof(tweakLoaderPaths) / sizeof(*tweakLoaderPaths); k++) {
		if (access(tweakLoaderPaths[k], F_OK) == 0) {
			stat(tweakLoaderPaths[k], &tweakLoaderStat);
			foundTweakLoader = true;
			break;
		}
	}

	if (!foundTweakLoader) return NULL;

	for (int i = 0; i < _dyld_image_count(); i++) {
		const char *path = _dyld_get_image_name(i);
		struct stat pathStat;
		if (stat(path, &pathStat) == 0) {
			if (pathStat.st_dev == tweakLoaderStat.st_dev && pathStat.st_ino == tweakLoaderStat.st_ino) {
				os_log_dbg("Found tweak loader: %{public}s\n", path);
				if (pathOut) *pathOut = path;
				return _dyld_get_image_header(i);
			}
		}
	}

	return NULL;
}

// dyld 本体 __TEXT 范围（经 TASK_DYLD_INFO 取 dyldImageLoadAddress 再解析
// mach header 的 __TEXT 段）。gAPIs/gDyld 槽位里的原函数指针应落在此范围内；
// 取不到范围时返回 false，调用方跳过范围校验（不阻断已知可用路径）。
static bool dyld_text_range(uintptr_t *startOut, uintptr_t *endOut)
{
	struct task_dyld_info info;
	mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
	if (task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return false;
	const struct dyld_all_image_infos *allInfos =
		(const struct dyld_all_image_infos *)(uintptr_t)info.all_image_info_addr;
	if (!allInfos || !allInfos->dyldImageLoadAddress) return false;
	const struct mach_header_64 *header = (const struct mach_header_64 *)allInfos->dyldImageLoadAddress;
	if (header->magic != MH_MAGIC_64) return false;
	const uint8_t *cursor = (const uint8_t *)(header + 1);
	for (uint32_t i = 0; i < header->ncmds; i++) {
		const struct load_command *command = (const struct load_command *)cursor;
		if (command->cmd == LC_SEGMENT_64) {
			const struct segment_command_64 *segment = (const struct segment_command_64 *)cursor;
			if (!strcmp(segment->segname, "__TEXT")) {
				*startOut = (uintptr_t)header + (uintptr_t)segment->fileoff;
				*endOut = *startOut + (uintptr_t)segment->filesize;
				return *endOut > *startOut;
			}
		}
		if (command->cmdsize == 0) break;
		cursor += command->cmdsize;
	}
	return false;
}

// kern.osproductversion 解析 "18.4.1" -> major/minor；失败返回 false。
static bool os_product_version(int *majorOut, int *minorOut)
{
	char version[32];
	size_t size = sizeof(version);
	if (sysctlbyname("kern.osproductversion", version, &size, NULL, 0) != 0) return false;
	version[sizeof(version) - 1] = '\0';
	char *dot = strchr(version, '.');
	if (!dot) return false;
	*majorOut = atoi(version);
	*minorOut = atoi(dot + 1);
	return *majorOut > 0;
}

int dyld_hook_routine(void **dyld, int idx, void *hook, void **orig, uint16_t pacSalt)
{
	if (!dyld || !*dyld || idx < 0 || !hook || !orig) return -1;

	__unused uint64_t dyldPacDiversifier = ((uint64_t)dyld & ~(0xFFFFull << 48)) | (0x63FAull << 48);
	void **dyldFuncPtrs = ptrauth_auth_data(*dyld, ptrauth_key_process_independent_data, dyldPacDiversifier);
	if (!dyldFuncPtrs) return -1;

	// 写前校验槽位：有效 API 槽不应为空，且原指针应落在 dyld __TEXT 内。
	// 下标若因 dyld 结构变化而错位，这里尽量在改写错误函数指针前拦下。
	void *current = dyldFuncPtrs[idx];
	if (!current) return -1;
	uintptr_t textStart = 0, textEnd = 0;
	if (dyld_text_range(&textStart, &textEnd)) {
		uintptr_t stripped = (uintptr_t)ptrauth_strip(current, ptrauth_key_process_independent_code);
		if (stripped < textStart || stripped >= textEnd) return -1;
	}

	if (vm_protect(mach_task_self_, (mach_vm_address_t)&dyldFuncPtrs[idx], sizeof(void *), false, VM_PROT_READ | VM_PROT_WRITE) == 0) {
		uint64_t location = (uint64_t)&dyldFuncPtrs[idx];
		__unused uint64_t pacDiversifier = (location & ~(0xFFFFull << 48)) | ((uint64_t)pacSalt << 48);

		*orig = ptrauth_auth_and_resign(dyldFuncPtrs[idx], ptrauth_key_process_independent_code, pacDiversifier, ptrauth_key_function_pointer, 0);
		dyldFuncPtrs[idx] = ptrauth_auth_and_resign(hook, ptrauth_key_function_pointer, 0, ptrauth_key_process_independent_code, pacDiversifier);
		vm_protect(mach_task_self_, (mach_vm_address_t)&dyldFuncPtrs[idx], sizeof(void *), false, VM_PROT_READ);
		return 0;
	}

	return -1;
}

int replace_bss_pointers(const struct mach_header *mh, void *pointersToReplace[], void *replacementPointers[], uint32_t pointerCount)
{
	unsigned long bssSectionSize = 0;
	uint8_t *bssSection = getsectiondata((void *)mh, "__DATA", "__bss", &bssSectionSize);
	if (!bssSection) return 0;

	int replacementCount = 0;
	void **bssPtrs = (void **)bssSection;
	uint32_t bssPtrCount = (bssSectionSize / 8);
	for (uint32_t i = 0; i < bssPtrCount; i++) {
		void *curPtr = bssPtrs[i];
		for (uint32_t k = 0; k < pointerCount; k++) {
			if ((uintptr_t)curPtr == (uintptr_t)pointersToReplace[k]) {
				bssPtrs[i] = replacementPointers[k];
				replacementCount++;
			}
		}
	}
	return replacementCount;
}

__attribute__((constructor)) static void initializer(void)
{
	load_process_info();
	os_log_dbg("Choicy loaded");

	if (gTweakInjectionDisabled || gAllowedTweaks || gDeniedTweaks || gGlobalDeniedTweaks) {
		os_log_dbg("Initializing Choicy...");

		// dyld 结构体下标是硬编码魔法数，只在已知 iOS 版本区间内使用；
		// 区间外或任一 hook 失败时降级为不 hook 并记日志，绝不改写未经
		// 校验的函数指针（结构变化时错位写入会让全进程崩溃）。
		int osMajor = 0, osMinor = 0;
		bool osKnown = os_product_version(&osMajor, &osMinor);
		bool apisIndicesKnown = !osKnown || (osMajor == 18 && osMinor >= 4);
		bool dyldIndicesKnown = !osKnown || (osMajor >= 15 && (osMajor < 18 || (osMajor == 18 && osMinor < 4)));

		void **dyld4ApisStruct = litehook_find_dsc_symbol("/usr/lib/system/libdyld.dylib", "__ZN5dyld45gAPIsE");
		void **dyld4Struct = dyld4ApisStruct ? NULL :
			litehook_find_dsc_symbol("/usr/lib/system/libdyld.dylib", "__ZN5dyld45gDyldE");
		void **hookStruct = NULL;
		int dlopenIdx = -1, dlopenFromIdx = -1;
		if (dyld4ApisStruct && apisIndicesKnown) {
			// iOS 18.4-18.x: gAPIs 下标 13/92
			hookStruct = dyld4ApisStruct; dlopenIdx = 13; dlopenFromIdx = 92;
		}
		else if (dyld4Struct && dyldIndicesKnown) {
			// iOS 15-18.3.1: gDyld 下标 14/97
			hookStruct = dyld4Struct; dlopenIdx = 14; dlopenFromIdx = 97;
		}

		if (hookStruct) {
			// dyld_dynamic_interpose is a stub, so apply the hooks by overwriting function pointers in gDyld/gAPIs
			// This will catch *all* dlopen calls
			int first = dyld_hook_routine(*hookStruct, dlopenIdx, (void *)&dyld_dlopen_hook, (void **)&dyld_dlopen_orig, 0xBF31);
			int second = first == 0 ?
				dyld_hook_routine(*hookStruct, dlopenFromIdx, (void *)&dyld_dlopen_from_hook, (void **)&dyld_dlopen_from_orig, 0xD48C) : -1;
			if (first != 0 || second != 0) {
				os_log_err("Choicy: dyld hook failed (dlopen=%d, dlopen_from=%d, iOS %d.%d); tweak filtering disabled in this process",
					first, second, osMajor, osMinor);
				if (first == 0) {
					// 半成功回滚：恢复 dlopen 槽位，降级为完全不 hook。
					void *restored = NULL;
					dyld_hook_routine(*hookStruct, dlopenIdx, (void *)dyld_dlopen_orig, &restored, 0xBF31);
					dyld_dlopen_orig = NULL;
				}
				dyld_dlopen_from_orig = NULL;
			}
		}
		else if (dyld4ApisStruct || dyld4Struct) {
			os_log_err("Choicy: dyld struct layout unknown for iOS %d.%d; tweak filtering disabled in this process",
				osMajor, osMinor);
		}
		else {
				// iOS <=14
				// gDyld does not exist yet, but dyld_dynamic_interpose still works, so use that
				// This will only catch dlopen calls originating from the tweak loader

				void *libdyldHandle = dlopen("/usr/lib/system/libdyld.dylib", RTLD_NOW);
				void *dlopen_from = dlsym(libdyldHandle, "dlopen_from");

				dlopen_orig = dlopen;
				if (dlopen_from) dlopen_from_orig = dlopen_from;

				const char *tweakLoaderPath = NULL;
				const struct mach_header *tweakLoaderHeader = find_tweak_loader_mach_header(&tweakLoaderPath);
				if (tweakLoaderHeader) {
					// On rootful / iOS <=14, there are multiple different special cases we need to take care of
					// First: substitute-loader.dylib is heavily obfuscated and gets the dlopen pointer via dlsym before Choicy runs
					// So in order to support substitute, we have to find the dlopen pointer in it's BSS section and replace it
					if (!strcmp(tweakLoaderPath, "/usr/lib/substitute-loader.dylib")) {
						void *pointersToReplace[] = {
							dlopen,
							dlopen_from,
						};

						void *replacementPointers[] = {
							dlopen_hook,
							dlopen_from_hook,
						};

						uint32_t pointerCount = sizeof(pointersToReplace) / sizeof(*pointersToReplace);
						if (!dlopen_from) pointerCount--;
						__unused int c = replace_bss_pointers(tweakLoaderHeader, pointersToReplace, replacementPointers, pointerCount);
						os_log_dbg("Replaced %u dlopen/dlopen_from pointer(s) in bss section", c);

						// Fall through, since older versions of substitute-loader still called dlopen normally and we don't know what we're dealing with
					}
	#ifdef __arm64e__
					// Second: dyld_dynamic_interpose seems to cause a nullptr deref in arm64e processes
					// So, we have to use a litehook rebind instead
					litehook_rebind_symbol((const mach_header_u *)tweakLoaderHeader, dlopen, dlopen_hook, NULL);
					if (dlopen_from) {
						litehook_rebind_symbol((const mach_header_u *)tweakLoaderHeader, dlopen_from, dlopen_from_hook, NULL);
					}
					return;
	#endif
					// If not arm64e, we can just use dyld_dynamic_interpose, which (unlike litehook) supports armv7 aswell
					static struct dyld_interpose_tuple interposes[2];
					interposes[0] = (struct dyld_interpose_tuple){ .replacement = dlopen_hook, .replacee = dlopen };
					if (dlopen_from) {
						interposes[1] = (struct dyld_interpose_tuple){ .replacement = dlopen_from_hook, .replacee = dlopen_from };
					}
					dyld_dynamic_interpose(tweakLoaderHeader, interposes, dlopen_from ? 2 : 1);
					os_log_dbg("Initialized %u interpose(s) in tweak loader", dlopen_from ? 2 : 1);
				}
				else {
					os_log_dbg("Unable to find tweak loader");
				}
		}
	}
}