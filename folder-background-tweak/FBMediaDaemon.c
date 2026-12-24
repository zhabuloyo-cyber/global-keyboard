// FolderBackground 素材属主修复守护进程
// 设置 App 以 mobile 保存素材；部分 roothide/SpringBoard 环境拒绝读取这些新文件。
// 收到配置变更后，将统一素材目录中的自定义文件归 root:wheel，再通知 SpringBoard 刷新。
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <notify.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *kChanged = "com.songpihuadan.folderbg.changed";
static const char *kReady = "com.songpihuadan.folderbg.media.ready";
static const char *kDir = "/var/mobile/Library/FolderBackground";

static void fix_media(void) {
    DIR *dir = opendir(kDir);
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        const char *name = entry->d_name;
        if (strncmp(name, "custom-", 7) != 0) continue;
        size_t len = strlen(name);
        if (len < 12) continue;
        const char *ext = name + len - 4;
        if (strcmp(ext, ".mp4") != 0 && strcmp(ext, ".mov") != 0 &&
            strcmp(ext, ".jpg") != 0 && strcmp(ext, ".png") != 0) continue;
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s", kDir, name);
        if (chown(path, 0, 0) == 0) chmod(path, 0644);
    }
    closedir(dir);
}

int main(void) {
    int token = 0;
    notify_register_dispatch(kChanged, &token, dispatch_get_main_queue(), ^(int state) {
        fix_media();
        // 第二次通知确保 SpringBoard 在属主修复后才重新解析素材。
        notify_post(kReady);
    });
    dispatch_main();
    return 0;
}
