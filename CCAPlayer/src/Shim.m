/*
 * Shim.m — MSHookMessageEx 走设备上现成的 hooking 框架 (ElleKit/libhooker),
 * 不再自带实现。
 *
 * 为什么必须这样做 (arm64e 的硬约束):
 *   arm64e 上 IMP (方法实现指针) 也是 ptrauth 签名的。objc4 的
 *   method_t::setImp() 只是裸存, 不负责签名 —— 也就是说调用方必须传入一个
 *   已经按 objc4 约定签好名的 IMP, 否则 objc_msgSend 调用时鉴权失败直接崩。
 *   而且签名用的判别子和 &method->imp 的地址相关, 自己在 tweak 里算非常容易错。
 *
 *   roothide 的注入器 (ElleKit) 本身就加载在 SpringBoard 里, 它提供的
 *   MSHookMessageEx 会把这些全部处理对。所以正确做法是把符号声明成弱引用,
 *   链接时 -undefined dynamic_lookup, 运行时由 dyld 扁平查找解析到 ElleKit。
 *
 *   找不到时符号为 nil, %ctor 里会检测到并跳过 hook 安装 (见 Tweak.xm),
 *   绝不会在 nil 上调用。
 */
#import <objc/runtime.h>
#import <objc/message.h>

#if defined(__arm64e__) || defined(__aarch64__)
extern void MSHookMessageEx(Class cls, SEL sel, IMP replacement, IMP *result)
    __attribute__((weak_import));
#endif
