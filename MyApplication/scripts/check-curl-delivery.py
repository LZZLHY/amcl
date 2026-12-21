"""核对下载器生产输入和所选 HAP 中的 Native、证书字节。"""
import argparse
import configparser
import hashlib
from pathlib import Path
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def check(hap):
    # 其他节含历史同名字段，本门只读下载栈、CA 的机器锁。
    locks = configparser.ConfigParser(interpolation=None, strict=False, inline_comment_prefixes=('#',))
    locks.read(ROOT / 'deps.lock', encoding='utf-8')
    native = locks['curl-native']
    ca = locks['cacert']
    source = (ROOT / 'entry/libs/arm64-v8a/libcurl.so').read_bytes()
    cert = (ROOT / 'entry/src/main/resources/rawfile/cacert.pem').read_bytes()
    headers = ROOT / 'entry/src/main/cpp/third_party/curl/include/curl'
    # 老 Windows 检出可能保留某个未变头文件的 CRLF；以官方 LF 正文核对每个名称和全部内容。
    header_lines = []
    for header in sorted(headers.glob('*.h')):
        canonical = header.read_bytes().replace(b'\r\n', b'\n')
        header_lines.append(f"{header.name} {sha256(canonical)}\n")
    if sha256(''.join(header_lines).encode()) != native['headers_sha256']:
        raise ValueError('curl 公开头文件和来源锁不符')
    if len(source) != native.getint('size') or sha256(source) != native['sha256'] or sha256(cert) != ca['sha256']:
        raise ValueError('curl 或 CA 工程原件与依赖锁不符')
    if hap:
        # SDK 可直接打入原件，也可 strip。只接受来自同一原件的已核两种字节。
        with ZipFile(hap) as package:
            library = 'libs/arm64-v8a/libcurl.so'
            bundle = 'resources/rawfile/cacert.pem'
            for name in (library, bundle):
                if package.namelist().count(name) != 1:
                    raise ValueError('HAP 下载器条目缺失或重复: ' + name)
            if sha256(package.read(library)) not in (native['sha256'], native['hap_stripped_sha256']):
                raise ValueError('HAP libcurl.so 身份不符')
            if sha256(package.read(bundle)) != ca['sha256']:
                raise ValueError('HAP 根证书身份不符')
    print(f"curl {native['curl_version']} / OpenSSL {native['openssl_version']} / nghttp2 {native['nghttp2_version']} / CA {ca['version']}: OK")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--hap', type=Path)
    check(parser.parse_args().hap)
