"""在锁定交付之前，核实同轮 SDL 候选的角色、原件与公开头文件。"""
import argparse
import hashlib
import json
from pathlib import Path
import re


def header_digest(directory):
    directory = Path(directory)
    files = sorted((p.relative_to(directory).as_posix(), p) for p in directory.rglob('*') if p.is_file())
    if not (directory / 'SDL.h').is_file() or not files:
        raise ValueError('Missing SDL public headers: ' + str(directory))
    digest = hashlib.sha256()
    for name, path in files:
        digest.update(name.encode() + b'\0' + hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).digest())
    return digest.hexdigest()


def read_candidate(path, role, pin=None, headers=None):
    record = json.loads(Path(path).read_text(encoding='utf-8-sig'))
    if record.get('state') != 'VerifiedCandidate' or record.get('mode') != 'candidate':
        raise ValueError('Unverified SDL candidate: ' + str(path))
    source, artifact = record['source'], record['artifact']
    commit, public_headers = source['pin'], source['headersSha256']
    if not re.fullmatch('[a-f0-9]{40}', commit) or not re.fullmatch('[a-f0-9]{64}', public_headers):
        raise ValueError('Incomplete SDL candidate source identity')
    if (pin and pin != commit) or (headers and headers != public_headers):
        raise ValueError('SDL candidate source or public headers do not match')
    image = Path(artifact['path'])
    expected = 'libSDL3.so' if role == 'window' else 'libamcl_sdl_controller.so'
    if image.name != expected or image.stat().st_size != artifact['size'] or not artifact['patchsetMarkerVerified']:
        raise ValueError('Wrong SDL candidate image: ' + str(image))
    data = image.read_bytes()
    if hashlib.sha256(data).hexdigest() != artifact['sha256'] or artifact['revision'].encode() not in data:
        raise ValueError('SDL candidate image identity mismatch: ' + str(image))
    return record


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest='command', required=True)
    commands.add_parser('headers').add_argument('directory', type=Path)
    window = commands.add_parser('window')
    window.add_argument('receipt', type=Path)
    window.add_argument('pin')
    window.add_argument('headers')
    args = cli.parse_args()
    if args.command == 'headers':
        print(header_digest(args.directory))
    else:
        print(read_candidate(args.receipt, 'window', args.pin, args.headers)['artifact']['path'])
