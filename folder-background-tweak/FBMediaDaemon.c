// FolderBackground 素材同步守护进程
// 设置 App 以 mobile 保存素材；部分 roothide/SpringBoard 环境读不到这些新文件。
// 守护进程把当前素材原地复制到安装时预创建的固定缓存文件，确保 SpringBoard 立即可见。
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <notify.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *kChanged = "com.songpihuadan.folderbg.changed";
static const char *kReady = "com.songpihuadan.folderbg.media.ready";
static const char *kDir = "/var/mobile/Library/FolderBackground";
static const char *kPointer = "/var/mobile/Library/FolderBackground/active.path";
static const char *kCache = "/var/mobile/Library/FolderBackground/active-media.bin";

static void ensure_cache(void) {
    int fd = open(kCache, O_WRONLY | O_CREAT, 0644);
    if (fd >= 0) close(fd);
    chown(kCache, 0, 0);
    chmod(kCache, 0644);
}

// 必须原地覆盖，不能 rename：部分 SpringBoard 沙盒只认可启动时已存在的目录项。
static void copy_in_place(const char *src) {
    int in = open(src, O_RDONLY);
    if (in < 0) return;
    int out = open(kCache, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) { close(in); return; }
    char buf[256 * 1024];
    ssize_t n;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        char *p = buf;
        ssize_t left = n;
        while (left > 0) {
            ssize_t written = write(out, p, left);
            if (written <= 0) break;
            p += written;
            left -= written;
        }
        if (left > 0) break;
    }
    fsync(out);
    close(out);
    close(in);
    chown(kCache, 0, 0);
    chmod(kCache, 0644);
}

static void sync_media(void) {
    ensure_cache();
    DIR *dir = opendir(kDir);
    if (dir) {
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL) {
            const char *name = entry->d_name;
            if (strncmp(name, "custom-", 7) != 0) continue;
            char path[1024];
            snprintf(path, sizeof(path), "%s/%s", kDir, name);
            chown(path, 0, 0);
            chmod(path, 0644);
        }
        closedir(dir);
    }
    char selected[1024] = {0};
    int fd = open(kPointer, O_RDONLY);
    if (fd >= 0) {
        ssize_t n = read(fd, selected, sizeof(selected) - 1);
        close(fd);
        if (n > 0) {
            char *newline = strchr(selected, '\n');
            if (newline) *newline = '\0';
            copy_in_place(selected);
        }
    }
    notify_post(kReady);
}

int main(void) {
    ensure_cache();
    int token = 0;
    notify_register_dispatch(kChanged, &token, dispatch_get_main_queue(), ^(int state) {
        sync_media();
    });
    dispatch_main();
    return 0;
}
