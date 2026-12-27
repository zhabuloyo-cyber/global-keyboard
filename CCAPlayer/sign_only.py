#!/usr/bin/env python3
"""
sign_only.py — 给 ld64.lld 产出的 arm64 dylib 做收尾处理

  1. 保持 cpusubtype = 0 (ARM64/ARM64_ALL)  —— 绝不能改成 2 (ARM64E)
     lld 不生成 ptrauth 指令, chained fixups 也是无认证的 DYLD_CHAINED_PTR_64。
     把镜像谎报成 arm64e 会让 dyld/libobjc 用 PAC 去校验 ObjC 的
     superclass / classref 指针 -> 鉴权失败 -> 在 map_images 阶段崩溃,
     连 constructor 都进不去 (表现为白苹果且完全没有日志)。
  2. 校验/修正 chained fixups imports 表里非法的 name_offset
  3. 移除 CydiaSubstrate 的 LC_LOAD_DYLIB (已自带 MSHookMessageEx 实现),
     前提是没有 import 还引用它
  4. 追加 ad-hoc 代码签名 (SHA-256 页哈希), 并扩展 __LINKEDIT 覆盖签名

用法: sign_only.py <dylib>
"""
import struct, sys, os, hashlib

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x18
LC_REEXPORT_DYLIB = 0x1F
LC_CHAINED_FIXUPS = 0x80000034

CSMAGIC_EMBEDDED_SIGNATURE = 0xfade0cc0
CSMAGIC_CODEDIRECTORY = 0xfade0c02
CS_ADHOC = 0x2
CS_HASHTYPE_SHA256 = 2
PAGE_SIZE = 0x1000
PAGE_SIZE_LOG2 = 12


def make_signature(code_data):
    n_slots = max(1, (len(code_data) + PAGE_SIZE - 1) // PAGE_SIZE)
    hashes = bytearray()
    for i in range(n_slots):
        page = code_data[i * PAGE_SIZE:(i + 1) * PAGE_SIZE]
        hashes += hashlib.sha256(page).digest()
    ident = b"cca\x00"
    ident_offset = 88
    hash_offset = ident_offset + len(ident)
    cd_len = hash_offset + len(hashes)
    cd = bytearray()
    cd += struct.pack('>IIIII', CSMAGIC_CODEDIRECTORY, cd_len, 0x20400, CS_ADHOC, hash_offset)
    cd += struct.pack('>III', ident_offset, 0, n_slots)
    cd += struct.pack('>I', len(code_data))
    cd += struct.pack('>BBBB', 32, CS_HASHTYPE_SHA256, 0, PAGE_SIZE_LOG2)
    cd += struct.pack('>IIII', 0, 0, 0, 0)
    cd += struct.pack('>QQQ', 0, 0, 0)
    cd += struct.pack('>Q', 0)
    cd += ident
    cd += hashes
    assert len(cd) == cd_len
    sb = bytearray()
    sb += struct.pack('>III', CSMAGIC_EMBEDDED_SIGNATURE, 12 + 8 + len(cd), 1)
    sb += struct.pack('>II', 0, 20)
    sb += cd
    return bytes(sb)


def scan_lc(d):
    """返回 (ncmds, sizeofcmds, [(off, cmd, cmdsize)], [dylib ordinal->(off,cmdsize,name)])"""
    ncmds = struct.unpack_from("<I", d, 16)[0]
    sizeofcmds = struct.unpack_from("<I", d, 20)[0]
    cmds, dylibs = [], []
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", d, off)
        cmds.append((off, cmd, cmdsize))
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB):
            nameoff, = struct.unpack_from('<I', d, off + 8)
            name = bytes(d[off + nameoff:off + cmdsize]).split(b'\0')[0].decode('latin1')
            dylibs.append((off, cmdsize, name))
        off += cmdsize
    return ncmds, sizeofcmds, cmds, dylibs


def fix(path):
    d = bytearray(open(path, "rb").read())
    if len(d) < 32 or struct.unpack_from("<I", d, 0)[0] != MH_MAGIC_64:
        print("  不是 Mach-O 64")
        return False
    cputype, cpusub = struct.unpack_from("<ii", d, 4)
    if cputype != CPU_TYPE_ARM64:
        return False

    # ---- 1. cpusubtype 必须是 0 (arm64) ----
    if cpusub != 0:
        struct.pack_into("<i", d, 8, 0)
        print("  [fix] cpusubtype %d -> 0 (必须保持 arm64)" % cpusub)
    else:
        print("  [keep] cpusubtype=0 (arm64)")

    ncmds, sizeofcmds, cmds, dylibs = scan_lc(d)

    ledit_fo = ledit_fs = None
    has_sig = False
    for off, cmd, cmdsize in cmds:
        if cmd == LC_SEGMENT_64:
            name = bytes(d[off + 8:off + 24]).rstrip(b'\0')
            if b'LINK' in name:
                _, _, ledit_fo, ledit_fs = struct.unpack_from('<QQQQ', d, off + 24)
        elif cmd == LC_CODE_SIGNATURE:
            has_sig = True

    # ---- 2. 校验 chained fixups imports ----
    sub_ordinal = None
    for i, (off, cmdsize, name) in enumerate(dylibs, 1):
        if 'substrate' in name.lower():
            sub_ordinal = i
    used_ordinals = set()
    for off, cmd, cmdsize in cmds:
        if cmd == LC_CHAINED_FIXUPS:
            fo, fs = struct.unpack_from("<II", d, off + 8)
            (ver, starts_off, imports_off, syms_off, imp_cnt, imp_fmt, _) = \
                struct.unpack_from('<7I', d, fo)
            print("  chained fixups: imports=%d format=%d" % (imp_cnt, imp_fmt))
            pool = bytes(d[fo + syms_off:fo + fs])
            sym_offsets, p = [], 0
            while p < len(pool) and len(sym_offsets) < imp_cnt:
                start = p
                while p < len(pool) and pool[p] != 0:
                    p += 1
                nm = pool[start:p].decode('latin1')
                if nm:
                    sym_offsets.append((start, nm))
                p += 1
            print("  符号池: %d / imports=%d" % (len(sym_offsets), imp_cnt))
            stride = 4 if imp_fmt == 1 else 8
            imp_start = fo + imports_off
            pool_set = set(o for o, _ in sym_offsets)
            bad = []
            for k in range(imp_cnt):
                v = struct.unpack_from('<I', d, imp_start + k * stride)[0]
                used_ordinals.add(v & 0xFF)
                if (v >> 9) not in pool_set:
                    bad.append(k)
            if not bad:
                print("  [ok] imports name_offset 全部合法")
            elif len(sym_offsets) == imp_cnt:
                print("  [fix] %d/%d 项非法, 按 1:1 修正" % (len(bad), imp_cnt))
                for k in bad:
                    real_off, _ = sym_offsets[k]
                    old = struct.unpack_from('<I', d, imp_start + k * stride)[0]
                    new_val = (old & 0xFF) | (((old >> 8) & 1) << 8) | (real_off << 9)
                    struct.pack_into('<I', d, imp_start + k * stride, new_val)
            else:
                print("  *** 符号池与 imports 数量不一致, 跳过 ***")
            break

    # ---- 3. 移除 CydiaSubstrate 依赖 ----
    if sub_ordinal is not None:
        if sub_ordinal in used_ordinals:
            print("  [keep] 仍有 import 引用 substrate (ordinal %d), 保留" % sub_ordinal)
        else:
            off, cmdsize, name = dylibs[sub_ordinal - 1]
            print("  [fix] 移除 LC_LOAD_DYLIB: %s" % name)
            del d[off:off + cmdsize]
            ncmds -= 1
            sizeofcmds -= cmdsize
            struct.pack_into('<I', d, 16, ncmds)
            struct.pack_into('<I', d, 20, sizeofcmds)
    else:
        print("  [ok] 无 CydiaSubstrate 依赖")

    if has_sig:
        print("  (已有签名)")
        with open(path, "wb") as f:
            f.write(d)
        return True

    # ---- 4. 追加 ad-hoc 签名 ----
    if len(d) % 16:
        d += b'\x00' * (16 - len(d) % 16)
    sig_offset = len(d)
    sig = make_signature(bytes(d))
    if len(sig) % 16:
        sig += b'\x00' * (16 - len(sig) % 16)

    ncmds, sizeofcmds, cmds, _ = scan_lc(d)
    for off, cmd, cmdsize in cmds:
        if cmd == LC_SEGMENT_64:
            name = bytes(d[off + 8:off + 24]).rstrip(b'\0')
            if b'LINK' in name:
                new_fs = (sig_offset - ledit_fo) + len(sig)
                new_vs = ((new_fs + PAGE_SIZE - 1) // PAGE_SIZE) * PAGE_SIZE
                struct.pack_into('<Q', d, off + 32, new_vs)
                struct.pack_into('<Q', d, off + 48, new_fs)
                print("  [fix] __LINKEDIT filesize 0x%x -> 0x%x" % (ledit_fs, new_fs))
                break

    lc_end = 32 + sizeofcmds
    if bytes(d[lc_end:lc_end + 16]) == b'\x00' * 16:
        d[lc_end:lc_end + 16] = struct.pack('<IIII', LC_CODE_SIGNATURE, 16, sig_offset, len(sig))
        struct.pack_into('<I', d, 16, ncmds + 1)
        struct.pack_into('<I', d, 20, sizeofcmds + 16)
        d += sig
        print("  [fix] 签名 @0x%x size=%d" % (sig_offset, len(sig)))
    else:
        print("  *** 无 16 字节空位加签名 ***")
        return False

    with open(path, "wb") as f:
        f.write(d)
    print("  [ok] %s (%d bytes)" % (path, len(d)))
    return True


if __name__ == "__main__":
    for p in sys.argv[1:]:
        if not p.startswith("-") and os.path.isfile(p):
            fix(p)
    sys.exit(0)
