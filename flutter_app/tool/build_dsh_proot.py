#!/usr/bin/env python3
"""CI 步骤：把 Termux proot 的 4 个原生库取到 jniLibs（本机 DSH 的启动器）。

为什么不自己写启动器：
  在 Android 上跑「x86_64 编译的 Linux 用户态」（也就是 DSH 的 Ubuntu rootfs）
  唯一成熟的路子就是 PRoot —— Termux 用了十年的同一套二进制。它的价值全在
  这些补丁里：--link2symlink / --kill-on-exit / --sysvipc，缺一个就会出现
  "node 起不来 / 退出后 node 变孤儿 / pnpm 装包失败"。

为什么要改名：
  APK 只把 `lib*.so` 从 jniLibs 解压到 nativeLibraryDir；带版本号的
  `libtalloc.so.2` 不会被解压，proot 就 DT_NEEDED 找不到。所以
  DT_NEEDED / DT_SONAME 里的 `libtalloc.so.2` 等长缩成 `libtalloc.so`。
  （同一招在 4.81.99 的 Termux node 上已经用过。）

★ 4.81.126 修：原来钉死 proot_5.1.107.102 + 只用清华镜源。Termux 一升版，
  那个路径就 404，CI 直接挂 —— 4.81.125 整轮构建失败就是这个原因，不是代码错。
  现在两重保险：
    1) 仓库里已带现成 4 个 .so → 直接复用，零网络（默认路径）；
    2) 万一产物缺失，按「镜像 × 版本」全组合逐个试，任一成功即止。

运行位置：flutter_app 目录（脚本自定位）。
"""
import subprocess
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parent
OUT = APP / "android/app/src/main/jniLibs/arm64-v8a"
WORK = HERE / ".dsh-proot-build"

MIRRORS = [
    "https://packages.termux.dev/apt/termux-main/pool/main",
    "https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main/pool/main",
]
# 新版在前，旧版兜底（镜像滞后/回滚时还有得取）
PROOT_VERSIONS = ["5.1.107.104", "5.1.107.102"]
TALLOC_VERSIONS = ["2.5.0"]
SHMEM_VERSIONS = ["0.7"]

# (deb 候选相对路径列表, deb 内相对路径, jniLibs 文件名)
SRC = [
    ([f"p/proot/proot_{v}_aarch64.deb" for v in PROOT_VERSIONS],
     "data/data/com.termux/files/usr/bin/proot", "libproot.so"),
    ([f"p/proot/proot_{v}_aarch64.deb" for v in PROOT_VERSIONS],
     "data/data/com.termux/files/usr/libexec/proot/loader", "libproot-loader.so"),
    ([f"libt/libtalloc/libtalloc_{v}_aarch64.deb" for v in TALLOC_VERSIONS],
     "data/data/com.termux/files/usr/lib/libtalloc.so.2.5.0", "libtalloc.so"),
    ([f"liba/libandroid-shmem/libandroid-shmem_{v}_aarch64.deb" for v in SHMEM_VERSIONS],
     "data/data/com.termux/files/usr/lib/libandroid-shmem.so", "libandroid-shmem.so"),
]

OUTPUTS = [out for _rels, _inner, out in SRC]


def download(url: str, dst: Path):
    if dst.exists() and dst.stat().st_size > 0:
        return
    print(f"  download {url}", flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": "thirdhub-ci/1"})
    with urllib.request.urlopen(req, timeout=180) as r, dst.open("wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
    if dst.stat().st_size < 8192:
        dst.unlink(missing_ok=True)
        raise RuntimeError(f"体积异常 {dst.name}")


def fetch(rels, dst: Path) -> str:
    """按 版本×镜像 全组合重试，返回成功的 url。"""
    errs = []
    for rel in rels:
        for base in MIRRORS:
            url = f"{base}/{rel}"
            try:
                download(url, dst)
                return url
            except Exception as e:  # noqa: BLE001
                errs.append(f"{url} -> {e}")
                dst.unlink(missing_ok=True)
    raise SystemExit("所有镜像/版本都取不到:\n  " + "\n  ".join(errs))


def vendored() -> bool:
    return all((OUT / n).exists() and (OUT / n).stat().st_size > 4096 for n in OUTPUTS)


def main():
    sys.path.insert(0, str(HERE))

    if vendored():
        print("jniLibs 已带现成 proot 产物，跳过下载", flush=True)
        for n in OUTPUTS:
            p = OUT / n
            p.chmod(0o755)
            print(f"  runtime {n}: {p.stat().st_size}B", flush=True)
        print(f"OK: jniLibs 共 {len(OUTPUTS)} 个: {', '.join(OUTPUTS)}", flush=True)
        return

    from patch_termux_elf import Elf  # noqa: E402

    WORK.mkdir(parents=True, exist_ok=True)
    extract = WORK / "x"
    debs = {}

    for rels, _inner, _out in SRC:
        key = rels[0].rsplit("/", 1)[-1]
        if key in debs:
            continue
        dst = WORK / key
        url = fetch(rels, dst)
        print(f"  取自 {url}", flush=True)
        debs[key] = dst
        subprocess.run(["dpkg-deb", "-x", str(dst), str(extract)], check=True)

    OUT.mkdir(parents=True, exist_ok=True)
    for rels, inner, out_name in SRC:
        hits = list(extract.rglob(inner))
        if not hits:
            raise SystemExit(f"包内没找到 {inner} (from {rels[0]})")
        src = hits[0]
        dst = OUT / out_name
        if out_name == "libproot-loader.so":
            # 静态可执行，没有 PT_DYNAMIC，不需要改 dynstr
            dst.write_bytes(src.read_bytes())
        else:
            elf = Elf(src)
            changes = elf.patch()
            elf.save(dst)
            print(f"  {out_name}: {'; '.join(changes) or '无改动'}", flush=True)
        dst.chmod(0o755)
        if dst.stat().st_size < 4096:
            raise SystemExit(f"{out_name} 体积异常: {dst.stat().st_size}B")
        print(f"  runtime {out_name} <- {src.stat().st_size}B", flush=True)

    got = sorted(p.name for p in OUT.glob("*.so"))
    print(f"OK: jniLibs 共 {len(got)} 个: {', '.join(got)}", flush=True)


if __name__ == "__main__":
    main()
