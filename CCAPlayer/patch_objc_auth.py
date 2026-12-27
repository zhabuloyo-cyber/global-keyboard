#!/usr/bin/env python3
"""
patch_objc_auth.py —— 把 arm64e dylib 里 ObjC 类元数据的裸指针修正字改成认证修正字。

背景: 本机 clang-18 没实现 arm64e 的 ObjC 类指针签名 (LLVM 缺口), 生成的 .o 里
isa/superclass/bits 全是 ARM64_RELOC_UNSIGNED, 于是 ld64 产出 auth=0 的 chained fixup。
iOS 14+ 的 libobjc 在 arm64e 上会按 PAC 鉴权这些指针, 读到裸指针 -> 鉴权失败 ->
map_images 阶段崩溃 (构造函数一个都跑不到)。

依据 (objc4 objc-config.h / objc-runtime-new.h):
    isa:        key = ptrauth_key_process_independent_data (ASDA=2), discriminator 0x6AE1, 地址多样化
    superclass: key = 2, discriminator 0xB5AB, 地址多样化
    class_data_bits (ro 指针): key = 2, discriminator 0x61F8, 地址多样化

只改 __objc_data 里每 40 字节条目中偏移 0 (isa) / 8 (superclass) / 32 (bits) 三个槽位,
其余 (cache 等) 与 next 链一律保留。

用法: patch_objc_auth.py <dylib>
"""
import struct, sys, os

ISA_DIV   = 0x6AE1
SUPER_DIV = 0xB5AB
BITS_DIV  = 0x61F8
KEY_ASDA  = 2
ADDR_DIV  = 1

def find_section(d, want):
    ncmds, = struct.unpack_from('<I', d, 16)
    off = 32
    for _ in range(ncmds):
        cmd, csz = struct.unpack_from('<II', d, off)
        if cmd == 0x19:
            n = struct.unpack_from('<I', d, off + 64)[0]
            p = off + 72
            for _ in range(n):
                sn = d[p:p+16].rstrip(b'\0').decode()
                a, s = struct.unpack_from('<QQ', d, p + 32)
                fo, = struct.unpack_from('<I', d, p + 48)
                if sn == want:
                    return a, s, fo
                p += 80
        off += csz
    return None


def auth_word(old, diversity):
    """把一个非认证 chained fixup 字转成认证版 (key=ASDA, 地址多样化)。
    两种布局的 field0/next/bind/auth 位位置完全一致, 只是中间 19 位
    (addend 或 diversity+addrDiv+key) 被替换掉。"""
    field0 = old & 0xFFFFFFFF
    next_ = (old >> 51) & 0x7FF
    bind = (old >> 62) & 1
    return (field0
            | (diversity << 32)
            | (ADDR_DIV << 48)
            | (KEY_ASDA << 49)
            | (next_ << 51)
            | (bind << 62)
            | (1 << 63))


def patch(path):
    d = bytearray(open(path, 'rb').read())
    total = 0

    # ---- 1. __objc_data: 每 40 字节条目的 isa(0)/superclass(8)/bits(32) ----
    od = find_section(d, '__objc_data')
    if od is None:
        print('!! 找不到 __objc_data')
        return False
    a, s, fo = od
    print('__objc_data fileoff=0x%x size=0x%x' % (fo, s))
    divmap = {0: ISA_DIV, 8: SUPER_DIV, 32: BITS_DIV}
    for slot in range(0, s, 8):
        which = slot % 40
        if which not in divmap:
            continue
        off = fo + slot
        old = struct.unpack_from('<Q', d, off)[0]
        if (old >> 63) & 1:
            continue
        bind = (old >> 62) & 1
        new = auth_word(old, divmap[which])
        struct.pack_into('<Q', d, off, new)
        total += 1
    print('  __objc_data 修补完成')

    # ---- 2. __cfstring: 每 32 字节条目的 isa(0) ----
    # NSString/CFString 字面量的 isa 指向 NSConstantString, 同样是 objc 对象的
    # isa, 读取时也要 PAC 鉴权。+16 的 str 是指向 __cstring 的普通数据指针,
    # +8/+24 是 flags/length 原始数据, 都不动。
    cf = find_section(d, '__cfstring')
    if cf is None:
        print('  (无 __cfstring)')
    else:
        a, s, fo = cf
        cnt = 0
        for slot in range(0, s, 8):
            if slot % 32 != 0:
                continue
            off = fo + slot
            old = struct.unpack_from('<Q', d, off)[0]
            if (old >> 63) & 1:
                continue
            new = auth_word(old, ISA_DIV)
            struct.pack_into('<Q', d, off, new)
            cnt += 1
        print('  __cfstring isa 修补 %d 处' % cnt)
        total += cnt

    open(path, 'wb').write(d)
    print('==> 共改 %d 处' % total)
    return total > 0

if __name__ == '__main__':
    for p in sys.argv[1:]:
        if os.path.isfile(p):
            patch(p)
