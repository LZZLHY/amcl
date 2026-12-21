"""兼容层三个入口共用的调用目录分配；不改变全工作区的路径或清理契约。"""
from pathlib import Path
import hashlib
import json
import shutil
import sys
import zlib
import os
import tempfile
from lib.workspace_paths import external_output_path, workspace_path
from lib.build_dependencies import dependency_path


def new_compat_session(task_id, explicit_output=None):
    """显式目录要求全新；默认在工作区任务父目录中原子分配独立invocation。

    正常SDK流程会在相同AMCL_RUN_DIR里多次构建兼容JAR。workspace_path返回的是任务
    归档父位置，不能把它误当成每次调用唯一目录。mkdtemp显式指定该父目录，避免全局
    临时目录、PID或秒级时间戳带来的撞名；不删除旧证据，也不共享任何旧classes树。
    """
    if explicit_output is not None:
        directory = external_output_path(explicit_output)
        directory.mkdir(parents=True, exist_ok=False)
        return directory
    # 已有包装器的显式输出环境优先；普通IDE无该环境时才使用本机配置的外置父目录。
    # 只影响兼容层会话，不修改os.environ、全局TEMP或公共JS/Python/PowerShell路由。
    configured = None if os.environ.get("AMCL_RUN_DIR") or os.environ.get("AMCL_WORKSPACE_ROOT") else dependency_path("compatRunRoot")
    if configured is not None:
        # 沿用公共分配器校验task_id，拒绝../等越界；只解析，不在旧默认位置创建文件。
        workspace_path("run", task_id)
        parent = external_output_path(configured / task_id)
    else:
        parent = workspace_path("run", task_id)
    parent.mkdir(parents=True, exist_ok=True)
    # 父路径及最终子路径均经公共仓外/链接边界检查，公共workspace_paths本身不作改动。
    parent = external_output_path(parent)
    directory = Path(tempfile.mkdtemp(prefix="invocation-", dir=parent))
    return external_output_path(directory)

def file_sha256(path):
    """读取真实内容，不使用文件日期或绝对路径作为缓存身份。"""
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def compile_key(root, recipe, dependencies, compiler, version):
    """绑定源码、资源、构建配方、顺序化依赖、编译器实现及 Java 21 标准库视图。"""
    javac = Path(compiler).resolve()
    home = javac.parent.parent
    toolchain = [javac, home / "release", home / "lib/modules", home / "lib/ct.sym"]
    # 不完整的工具链仍可按原路径真实编译，但不能据此发布可复用的缓存凭证。
    if not all(item.is_file() for item in toolchain):
        return None
    state = {"schema": 1, "java": version, "release": 21,
             "tools": [file_sha256(item) for item in toolchain],
             "zip": [sys.platform, sys.version, zlib.ZLIB_RUNTIME_VERSION],
             "sources": [[item.relative_to(root).as_posix(), file_sha256(item)] for item in recipe if item.is_file()],
             "classpath": dependencies}
    return hashlib.sha256(json.dumps(state, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def cached_build(root, name, key, products, force=False):
    """只复用本工作树的同名模块，所有交付文件（含生成的 ArkTS 与清单）须与成功时逐字节一致。"""
    if force or not key:
        return False
    path = root / "JavaApp/build" / (name + ".inputs.json")
    try:
        if path.is_symlink() or path.stat().st_size > 8192:
            return False
        receipt = json.loads(path.read_text(encoding="utf-8"))
        return receipt == {"schema": 1, "key": key, "files": output_identity(root, products)}
    except (OSError, ValueError):
        return False


def output_identity(root, products):
    """实际输出需为普通文件，凭据不能指向调用方传入的任意路径。"""
    result = {}
    for path in products:
        if path.is_symlink() or not path.is_file():
            raise ValueError("Missing or linked compatibility output: " + path.name)
        result[path.relative_to(root).as_posix()] = file_sha256(path)
    return result


def finish_build(root, name, key, products, directory, receipt_name, proof, explicit):
    """仅收尾本次已成功的独占会话。显式目录保留调用方请求的产物，失败现场由调用方复核。"""
    if key is not None and (len(key) != 64 or any(c not in '0123456789abcdef' for c in key)):
        raise ValueError('Invalid compatibility build fingerprint')
    outputs = output_identity(root, products)
    proof.update(inputSha256=key, reused=False)
    (directory / receipt_name).write_text(json.dumps(proof, indent=2) + "\n", encoding="utf-8")
    if key:
        parent = root / "JavaApp/build"
        parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=parent,
                                         prefix=name + ".", suffix=".tmp", delete=False) as stream:
            json.dump({"schema": 1, "key": key, "files": outputs}, stream)
        Path(stream.name).replace(parent / (name + ".inputs.json"))
    if not explicit:
        for part in ("classes", "test-classes"):
            child = directory / part
            if child.is_dir() and not child.is_symlink() and child.resolve().parent == directory.resolve():
                shutil.rmtree(child)
        local = directory / (name + ".jar")
        if local.is_file() and not local.is_symlink() and file_sha256(local) == outputs[products[0].relative_to(root).as_posix()]:
            local.unlink()
