#!/usr/bin/env python3
"""
sign_final.py — 给 Apple ld64 产出的 arm64e Mach-O 收尾并签名

修掉的致命 bug:
  上一版是先算页哈希、再去修改 Mach 头 (__LINKEDIT filesize、插入 LC_CODE_SIGNATURE、
  改 ncmds / sizeofcmds)。这些字段全都落在第 0 页里, 导致第 0 页哈希是旧值,
  内核重算时对不上 -> 直接 kill。正确顺序必须是: 结构全部定稿 -> 再算哈希 -> 追加签名。

流程:
  1. 校验 cpusubtype (arm64e 进程加载 arm64 slice 会被拒)
  2. 校验 chained fixups imports 表的 name_offset
  3. 移除未被引用的 CydiaSubstrate 依赖
  4. 按最终布局算出签名落点, 写入 __LINKEDIT 尺寸与 LC_CODE_SIGNATURE
  5. 对「定稿后的整个代码区」计算 SHA-256 页哈希, 追加 ad-hoc 签名

用法: sign_final.py <mach-o> [更多 mach-o...]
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

CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CS_ADHOC = 0x2
CS_HASHTYPE_SHA256 = 2
CD_VERSION = 0x20400          # CS_SUPPORTSEXECSEG
PAGE_SIZE = 0x1000
PAGE_SIZE_LOG2 = 12
IDENT = b"cca\x00"
CD_HEADER_LEN = 88            # CodeDirectory 固定头部长度


def scan_lc(d):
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


def n_code_slots(code_limit):
    return max(1, (code_limit + PAGE_SIZE - 1) // PAGE_SIZE)


def signature_len(code_limit):
    """签名 blob 的精确长度 (未对齐), 只取决于代码区大小。"""
    n = n_code_slots(code_limit)
    return 20 + CD_HEADER_LEN + len(IDENT) + 32 * n


def make_signature(code_data, text_fileoff=0, text_filesize=0, exec_flags=0):
    n_slots = n_code_slots(len(code_data))
    hashes = bytearray()
    for i in range(n_slots):
        page = code_data[i * PAGE_SIZE:(i + 1) * PAGE_SIZE]
        hashes += hashlib.sha256(page).digest()

    ident_offset = CD_HEADER_LEN
    hash_offset = ident_offset + len(IDENT)
    cd_len = hash_offset + len(hashes)

    cd = bytearray()
    cd += struct.pack('>IIIII', CSMAGIC_CODEDIRECTORY, cd_len,
                      CD_VERSION, CS_ADHOC, hash_offset)
    cd += struct.pack('>III', ident_offset, 0, n_slots)
    cd += struct.pack('>I', len(code_data))
    cd += struct.pack('>BBBB', 32, CS_HASHTYPE_SHA256, 0, PAGE_SIZE_LOG2)
    cd += struct.pack('>IIII', 0, 0, 0, 0)      # scatter, teamID, spare3, unused
    cd += struct.pack('>QQQ', 0, text_fileoff, text_filesize)  # codeLimit64(留0,用32位codeLimit), execSegBase, execSegLimit
    cd += struct.pack('>Q', exec_flags)         # execSegFlags (参考插件=0, 仅需 execSegLimit 非0)
    cd += IDENT
    cd += hashes
    assert len(cd) == cd_len, (len(cd), cd_len)

    sb = bytearray()
    sb += struct.pack('>III', CSMAGIC_EMBEDDED_SIGNATURE,
                      12 + 8 + len(cd), 1)
    sb += struct.pack('>II', 0, 20)             # index[0]: type=0, offset=20
    sb += cd
    return bytes(sb)


def fix(path, keep_subtype=True):
    d = bytearray(open(path, "rb").read())
    name = os.path.basename(path)
    print("==== %s ====" % name)
    if len(d) < 32 or struct.unpack_from("<I", d, 0)[0] != MH_MAGIC_64 or \
       struct.unpack_from("<i", d, 4)[0] != CPU_TYPE_ARM64:
        print("  不是 arm64 Mach-O 64")
        return False

    cpusub = struct.unpack_from("<i", d, 8)[0]
    low = cpusub & 0xFF
    if low == 2:
        print("  [keep] cpusubtype=0x%x (arm64e)" % cpusub)
    elif low == 0:
        print("  [keep] cpusubtype=0x%x (arm64)" % cpusub)
    else:
        d[8:12] = struct.pack("<i", (cpusub & ~0xFF) | 2)
        print("  [fix] cpusubtype 0x%x -> 0x%x (arm64e)" %
              (cpusub, (cpusub & ~0xFF) | 2))

    ncmds, sizeofcmds, cmds, dylibs = scan_lc(d)

    # ---- 已经签过名就拒绝重签, 避免出现两个 LC_CODE_SIGNATURE ----
    for off, cmd, cmdsize in cmds:
        if cmd == LC_CODE_SIGNATURE:
            print("  ** 该 Mach-O 已被签名, 请先从干净产物重来 **")
            return False

    # ---- 2. 校验 chained fixups imports ----
    for off, cmd, cmdsize in cmds:
        if cmd == LC_CHAINED_FIXUPS:
            fo, fs = struct.unpack_from("<II", d, off + 8)
            (ver, starts_off, imports_off, syms_off, imp_cnt, imp_fmt, _) = \
                struct.unpack_from('<7I', d, fo)
            print("  chained fixups: imports=%d format=%d" % (imp_cnt, imp_fmt))
            pool = bytes(d[fo + syms_off:fo + fs])
            # 收集符号池里所有字符串起点 (不要限制数量, 否则会误判)
            offs, p = [], 0
            while p < len(pool):
                offs.append(p)
                while p < len(pool) and pool[p] != 0:
                    p += 1
                p += 1
            pool_set = set(offs)
            stride = 4 if imp_fmt == 1 else 8
            imp_start = fo + imports_off
            bad = [k for k in range(imp_cnt)
                   if ((struct.unpack_from('<I', d, imp_start + k * stride)[0]) >> 9)
                   not in pool_set]
            # 注意: 这里只做校验, 绝不改写。
            # ld64(以及任何正规 linker)产出的 import 表本身就是正确的;
            # 早期版本在这里做「按 1:1 修正」反而会把指向符号池靠后字符串的
            # 那几项改坏 -> 加载时解析到错误的符号。已实测: 越界项 = 0。
            if bad:
                print("    ** %d/%d 项 name_offset 越界, 不予改写: %s"
                      % (len(bad), imp_cnt, bad[:8]))
            else:
                print("    [ok] %d 项 name_offset 全部合法" % imp_cnt)
            break

    # ---- 3. 移除未被引用的 CydiaSubstrate ----
    sub_ordinal = next((i for i, (_, _, n) in enumerate(dylibs, 1)
                        if 'substrate' in n.lower()), None)
    if sub_ordinal is None:
        print("  [ok] 无 CydiaSubstrate 依赖")
    else:
        used = set()
        for off, cmd, cmdsize in cmds:
            if cmd == LC_CHAINED_FIXUPS:
                fo, fs = struct.unpack_from("<II", d, off + 8)
                # dyld_chained_fixups_header:
                #   version(0) starts_offset(4) imports_offset(8)
                #   symbols_offset(12) imports_count(16) imports_format(20)
                impo, = struct.unpack_from('<I', d, fo + 8)
                impc, = struct.unpack_from('<I', d, fo + 16)
                impf, = struct.unpack_from('<I', d, fo + 20)
                st = 4 if impf == 1 else 8
                for k in range(impc):
                    used.add(struct.unpack_from('<I', d, fo + impo + k * st)[0] & 0xFF)
        if sub_ordinal in used:
            print("  [keep] 仍有 import 引用 substrate (ordinal %d)" % sub_ordinal)
        else:
            o, csz, nm = dylibs[sub_ordinal - 1]
            del d[o:o + csz]
            struct.pack_into('<I', d, 16, struct.unpack_from('<I', d, 16)[0] - 1)
            struct.pack_into('<I', d, 20, struct.unpack_from('<I', d, 20)[0] - csz)
            print("  [fix] 移除 LC_LOAD_DYLIB: %s" % nm)
            ncmds, sizeofcmds, cmds, dylibs = scan_lc(d)

    # ---- 4. 定稿: 算出签名落点, 写入 __LINKEDIT 尺寸和 LC_CODE_SIGNATURE ----
    linkedit = None
    for off, cmd, cmdsize in cmds:
        if cmd == LC_SEGMENT_64 and b'LINK' in bytes(d[off + 8:off + 24]):
            linkedit = off
    if linkedit is None:
        print("  ** 找不到 __LINKEDIT **")
        return False

    # 先对齐到 16 字节
    if len(d) % 16:
        d += b'\x00' * (16 - len(d) % 16)
    sig_offset = len(d)
    sig_size_raw = signature_len(sig_offset)
    sig_size = ((sig_size_raw + 15) // 16) * 16

    # segment_command_64 字段排布:
    #   cmd(0) cmdsize(4) segname(8..23) vmaddr(24) vmsize(32)
    #   fileoff(40) filesize(48) maxprot(56) initprot(60) nsects(64) flags(68)
    # 务必用 +40 取 fileoff。写成 +32 会取到 vmsize, 算出来的 filesize 会大得离谱,
    # 导致 fileoff+filesize 超出文件大小 -> dyld 直接拒载。
    lfileoff = struct.unpack_from('<Q', d, linkedit + 40)[0]
    old_filesize = struct.unpack_from('<Q', d, linkedit + 48)[0]
    new_fs = (sig_offset + sig_size) - lfileoff
    new_vs = ((new_fs + PAGE_SIZE - 1) // PAGE_SIZE) * PAGE_SIZE
    struct.pack_into('<Q', d, linkedit + 32, new_vs)
    struct.pack_into('<Q', d, linkedit + 48, new_fs)
    assert lfileoff + new_fs == sig_offset + sig_size, "签名尺寸与 __LINKEDIT 覆盖不一致"
    print("  __LINKEDIT: fileoff=0x%x filesize 0x%x -> 0x%x (vmsize=0x%x)"
          % (lfileoff, old_filesize, new_fs, new_vs))

    ncmds2, sizeofcmds2, cmds2, _ = scan_lc(d)
    lc_end = 32 + sizeofcmds2
    if bytes(d[lc_end:lc_end + 16]) != b'\x00' * 16:
        print("  ** 头部没有 16 字节空位放 LC_CODE_SIGNATURE **")
        return False
    d[lc_end:lc_end + 16] = struct.pack('<IIII', LC_CODE_SIGNATURE, 16,
                                        sig_offset, sig_size)
    struct.pack_into('<I', d, 16, ncmds2 + 1)
    struct.pack_into('<I', d, 20, sizeofcmds2 + 16)
    print("  LC_CODE_SIGNATURE @0x%x size=%d" % (sig_offset, sig_size))

    # ---- 5. 此刻结构全部定稿, 才真正计算签名 ----
    # 找 __TEXT 段的 fileoff/filesize, 用于 execSeg 标记
    # (否则内核会把 __TEXT 映射成不可执行 -> Instruction Abort 崩溃)
    text_fileoff, text_filesize = 0, 0
    for off, cmd, cmdsize in cmds:
        if cmd == LC_SEGMENT_64 and bytes(d[off + 8:off + 24]).split(b'\0')[0] == b'__TEXT':
            text_fileoff = struct.unpack_from('<Q', d, off + 40)[0]
            text_filesize = struct.unpack_from('<Q', d, off + 48)[0]
            break
    sig = make_signature(bytes(d), text_fileoff, text_filesize, 0)
    if len(sig) % 16:
        sig += b'\x00' * (16 - len(sig) % 16)
    assert len(sig) == sig_size, (len(sig), sig_size)
    d += sig

    with open(path, "wb") as f:
        f.write(d)
    print("  [ok] %s -> %d bytes" % (name, len(d)))
    return True


if __name__ == "__main__":
    bad = 0
    for p in sys.argv[1:]:
        if os.path.isfile(p) and not p.startswith("-"):
            if not fix(p):
                bad += 1
    sys.exit(1 if bad else 0)
