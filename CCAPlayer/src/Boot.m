// Boot.m — CCAPlayer arm64e 加载探针
//
// 目的: 在 dyld 把本 dylib 映射进来之后、任何其他初始化之前,
// 立刻落一行日志。这样就能把故障明确地切成两段:
//
//   有 boot.log  -> dyld 成功加载了本 dylib, arm64e/PAC/签名/链接都没问题
//                   剩下的故障在 Objective-C 运行时或钩子逻辑里
//   无 boot.log  -> 压根没被加载, 是架构 / 签名 / 依赖层面的问题
//
// 只用最保守的 libc + dyld API, 不碰 Foundation 之外的任何东西,
// 确保它自己不可能崩。

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

#define CCA_LOG_DIR  "/var/mobile/Library/Logs/CCAPlayer"
// 文件名允许编译期覆盖, 用来区分「探针」与「完整版」, 避免新旧日志混在一起
#ifndef CCA_BOOT_LOG_NAME
#define CCA_BOOT_LOG_NAME "boot.log"
#endif
#define CCA_LOG_FILE CCA_LOG_DIR "/" CCA_BOOT_LOG_NAME

static void cca_mkdir_p(const char *path)
{
    char tmp[512];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return;
    memcpy(tmp, path, len + 1);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            mkdir(tmp, 0777);
            tmp[i] = '/';
        }
    }
    mkdir(tmp, 0777);
}

__attribute__((constructor(101)))
static void CCAPlayerBootProbe(void){
    // 任何一张嘴都不张开: 所有操作都做空值保护
    cca_mkdir_p(CCA_LOG_DIR);

    FILE *f = fopen(CCA_LOG_FILE, "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char stamp[64];
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tmv);

    fprintf(f, "===== CCAPlayer arm64e boot probe @ %s =====\n", stamp);

    const struct mach_header_64 *mh = NULL;
    uint32_t nimages = _dyld_image_count();
    if (nimages > 0) {
        mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    }
    if (mh && mh->magic == MH_MAGIC_64) {
        fprintf(f, "main image: cputype=0x%08x cpusubtype=0x%08x filetype=%u\n",
                mh->cputype, mh->cpusubtype, mh->filetype);
    }
    fprintf(f, "pid=%d ppid=%d uid=%d image_count=%u\n",
            (int)getpid(), (int)getppid(), (int)getuid(), nimages);

    // 列出所有镜像里有没有本 dylib, 它自己的 cpusubtype 是多少
    for (uint32_t i = 0; i < nimages; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm) continue;
        if (!strstr(nm, "CCAPlayer")) continue;
        const struct mach_header_64 *h =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        fprintf(f, "  [%u] %s\n", i, nm);
        if (h && h->magic == MH_MAGIC_64) {
            fprintf(f, "       cputype=0x%08x cpusubtype=0x%08x filetype=%u\n",
                    h->cputype, h->cpusubtype, h->filetype);
        }
    }

    fprintf(f, "===== probe done =====\n");
    fflush(f);
    fclose(f);

    sync();
}

// 供 Tweak.xm 的 %ctor 做「同步、崩溃也能留下」的阶段打点。
// 与异步日志不同, 这里每次调用都立即 fopen/fwrite/fclose, 即使紧接着崩掉也能保留。
void CCASyncLog(const char *stage)
{
    cca_mkdir_p(CCA_LOG_DIR);
    FILE *f = fopen("/var/mobile/Library/Logs/CCAPlayer/stage.log", "a");
    if (!f) return;
    fprintf(f, "%lld %s\n", (long long)time(NULL), stage ? stage : "(null)");
    fclose(f);
}
