"""宿主验证与 Native 构建共用同一上游 series 和实际头文件映射。"""
from pathlib import Path
import json


def source_copies(root):
    """主窗口角色的源文件与 SDL 树内目标；映射不得越界或复写同一个目标。"""
    root = Path(root).resolve()
    manifest = json.loads((root / 'prebuilt/sdl3/upstream/source-headers.json').read_bytes())
    copies = {}
    for section in ('common', 'window'):
        for destination, source in manifest[section].items():
            relative = Path(destination)
            path = (root / source).resolve()
            if relative.is_absolute() or '..' in relative.parts or destination in copies:
                raise ValueError('Invalid SDL header destination: ' + destination)
            if not path.is_relative_to(root) or not path.is_file():
                raise ValueError('Invalid SDL header source: ' + source)
            copies[destination] = path
    return copies


def copy_bytes(path):
    """与正式 Native 入口一样只规整 CRLF，保留其他原始 UTF-8 字节。"""
    return path.read_bytes().replace(b'\r\n', b'\n')


def materialize_headers(root, target):
    """向本次独占的 SDL 取源树同步主窗口所用的头。"""
    target = Path(target).resolve()
    for name, source in source_copies(root).items():
        destination = (target / name).resolve()
        if not destination.is_relative_to(target):
            raise ValueError('SDL header escaped target: ' + name)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(copy_bytes(source))
