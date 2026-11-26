#!/usr/bin/env python3
"""Offline TVL v1 file-recovery reference decoder (Python 3.10+)."""

import argparse
import base64
from contextlib import contextmanager
import ctypes as c
from ctypes.util import find_library
from datetime import datetime
import getpass
from hashlib import blake2b
from hmac import compare_digest
import json
import os
from pathlib import Path
import re
import secrets
import stat
import struct
import sys
import tempfile


BLOCK = 1024 * 1024
MAX_METADATA = 64 * BLOCK
MAX_FRAGMENT = (1 << 32) - 1
MAX_PARTS = 999999
HEADER = struct.Struct('<4sBBHHBB16sI24s')
U32 = struct.Struct('<I')
AD_TAIL = struct.Struct('<QI')
MAX_U64 = (1 << 64) - 1


class TvlError(Exception):
    """A safe diagnostic with no container metadata or recovery material."""


def require(condition, category='malformed'):
    if not condition:
        raise TvlError(category)


def hash32(data=b'', *, key=b''):
    return blake2b(data, digest_size=32, key=key)


def recovery_key(code):
    require(re.fullmatch(r'TVR1-[A-Za-z0-9_-]{48}', code), 'authenticationFailed')
    payload = base64.urlsafe_b64decode(code[5:])
    key, check = payload[:32], payload[32:]
    require(compare_digest(check, hash32(b'TVR1' + key).digest()[:4]),
            'authenticationFailed')
    return key


def library(name):
    path = find_library(name)
    require(path, 'nativeLibraryUnavailable')
    return c.CDLL(path)


def signature(lib, name, result, *args):
    function = getattr(lib, name)
    function.restype = result
    function.argtypes = args
    return function


class FrameHeader(c.Structure):
    _fields_ = [
        ('content_size', c.c_ulonglong), ('window_size', c.c_ulonglong),
        ('block_size_max', c.c_uint), ('frame_type', c.c_int),
        ('header_size', c.c_uint), ('dict_id', c.c_uint),
        ('checksum_flag', c.c_uint), ('reserved1', c.c_uint),
        ('reserved2', c.c_uint),
    ]


class Native:
    def __init__(self):
        sodium = library('sodium')
        require(signature(sodium, 'sodium_init', c.c_int)() >= 0,
                'nativeLibraryUnavailable')
        prefix = 'crypto_secretstream_xchacha20poly1305_'
        ptr, size, ull = c.c_void_p, c.c_size_t, c.c_ulonglong
        self.state_size = signature(sodium, prefix + 'statebytes', size)()
        self.init_pull = signature(sodium, prefix + 'init_pull', c.c_int, ptr, ptr, ptr)
        self.pull = signature(sodium, prefix + 'pull', c.c_int, ptr, ptr, ptr,
                              ptr, ptr, ull, ptr, ull)
        self.wipe = signature(sodium, 'sodium_memzero', None, ptr, size)
        self.zstd = None

    def decompress(self, source, expected):
        if self.zstd is None:
            self.zstd = library('zstd')
            lib = self.zstd
            ptr, size = c.c_void_p, c.c_size_t
            self.frame_header = signature(lib, 'ZSTD_getFrameHeader', size, ptr, ptr, size)
            self.frame_size = signature(lib, 'ZSTD_findFrameCompressedSize', size, ptr, size)
            self.decode_frame = signature(lib, 'ZSTD_decompress', size, ptr, size, ptr, size)
        header = FrameHeader()
        require(self.frame_header(c.byref(header), source, len(source)) == 0)
        require(header.frame_type == 0 and header.dict_id == 0)
        require(header.content_size == expected and header.window_size <= BLOCK)
        require(self.frame_size(source, len(source)) == len(source))
        output = c.create_string_buffer(expected)
        require(self.decode_frame(output, expected, source, len(source)) == expected)
        return output.raw


def parse_header(raw):
    require(len(raw) == HEADER.size)
    magic, version, kind, length, flags, suite, reserved, object_id, number, stream = (
        HEADER.unpack(raw)
    )
    require(magic == b'TVL\0')
    require(version == 1 and kind in (1, 2, 3) and length == HEADER.size
            and flags == 0 and suite == 1 and reserved == 0, 'unsupported')
    require(1 <= number <= MAX_PARTS if kind == 1 else number == 0)
    return kind, object_id, number, stream


def decode(native, source, key, identity, plain_limit, stored_limit, output,
           content_hash=None):
    container_hash = hash32()
    stored = 0

    def read(size):
        nonlocal stored
        require(size <= stored_limit - stored, 'limitExceeded')
        data = source.read(size)
        require(len(data) == size)
        stored += size
        container_hash.update(data)
        return data

    header = read(HEADER.size)
    kind, object_id, number, stream_header = parse_header(header)
    require((kind, object_id, number) == identity, 'conflict')
    object_key = hash32(b'TVL1 object' + bytes([kind]) + object_id + U32.pack(number),
                        key=key).digest()
    state = c.create_string_buffer(native.state_size)
    try:
        require(native.init_pull(state, stream_header, object_key) == 0,
                'authenticationFailed')
        plain = index = 0
        codecs = set()
        while True:
            length, = U32.unpack(read(4))
            require(22 <= length <= BLOCK + 22)
            ciphertext = read(length)
            ad = header + AD_TAIL.pack(index, length)
            decrypted = c.create_string_buffer(length - 17)
            actual, tag = c.c_ulonglong(), c.c_ubyte()
            require(native.pull(state, decrypted, c.byref(actual), c.byref(tag),
                                ciphertext, length, ad, len(ad)) == 0,
                    'authenticationFailed')
            require(actual.value == length - 17)
            require(tag.value in (0, 3), 'unsupported')
            codec = decrypted[0][0]
            original, = U32.unpack_from(decrypted, 1)
            require(original <= BLOCK and original <= plain_limit - plain, 'limitExceeded')
            require(codec in (0, 1) and (kind == 1 or codec == 0), 'unsupported')
            if original == 0:
                require(kind == 1 and plain_limit == 0 and number == 1
                        and index == 0 and tag.value == 3 and codec == 0)
            body = decrypted[5:actual.value]
            if codec == 0:
                require(len(body) == original)
            else:
                body = native.decompress(body, original)
            output.write(body)
            if content_hash is not None:
                content_hash.update(body)
            plain += original
            codecs.add(codec)
            if tag.value == 3:
                require(source.read(1) == b'')
                return plain, stored, container_hash.hexdigest(), codecs
            index += 1
    finally:
        native.wipe(state, native.state_size)


def unique_fields(items):
    fields = {}
    for key, value in items:
        require(key not in fields)
        fields[key] = value
    return fields


def scalar_text(value):
    require(isinstance(value, str) and not any(0xD800 <= ord(ch) <= 0xDFFF for ch in value))
    return value


def verify_strings(value):
    if isinstance(value, str):
        scalar_text(value)
    elif isinstance(value, dict):
        for key, item in value.items():
            scalar_text(key)
            verify_strings(item)
    elif isinstance(value, list):
        for item in value:
            verify_strings(item)


def fields(value, expected, optional=()):
    require(isinstance(value, dict) and set(expected) <= value.keys()
            and value.keys() <= set(expected) | set(optional))


def decimal(value, max_value=MAX_U64):
    require(isinstance(value, str) and len(value) <= 20
            and re.fullmatch(r'0|[1-9][0-9]*', value))
    number = int(value)
    require(number <= max_value, 'limitExceeded')
    return number


def hex_string(value, size):
    require(isinstance(value, str) and len(value) == size
            and re.fullmatch(r'[a-f0-9]+', value))
    return value


def timestamp(value):
    require(isinstance(value, str) and
            re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z', value))
    try:
        datetime.strptime(value, '%Y-%m-%dT%H:%M:%S.%fZ')
    except ValueError:
        raise TvlError('malformed') from None


def safe_name(name):
    scalar_text(name)
    require(name and name not in ('.', '..') and not name.endswith((' ', '.'))
            and not any(ord(ch) < 32 or ch in '<>:"/\\|?*' for ch in name))
    reserved = r'CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³]'
    require(not re.fullmatch(reserved, name.split('.')[0].rstrip(' ').upper()))
    return name


def invalid_constant(_):
    raise TvlError('malformed')


def read_manifest(staged, object_id):
    try:
        manifest = json.load(staged, object_pairs_hook=unique_fields,
                             parse_constant=invalid_constant)
        verify_strings(manifest)
    except (UnicodeError, ValueError, RecursionError):
        raise TvlError('malformed') from None
    fields(manifest, ('version', 'id', 'name', 'size', 'mime', 'created', 'modified',
                      'uploaded', 'compression', 'count', 'parts', 'contentHash'),
           ('extensions',))
    require(type(manifest['version']) is int and manifest['version'] == 1)
    require(hex_string(manifest['id'], 32) == object_id.hex(), 'conflict')
    safe_name(manifest['name'])
    size = decimal(manifest['size'])
    if manifest['mime'] is not None:
        scalar_text(manifest['mime'])
    for name in ('created', 'modified'):
        if manifest[name] is not None:
            timestamp(manifest[name])
    timestamp(manifest['uploaded'])
    require(manifest['compression'] in ('raw', 'zstd', 'mixed'))
    count = manifest['count']
    require(type(count) is int and 1 <= count <= MAX_PARTS)
    require(isinstance(manifest['parts'], list) and len(manifest['parts']) == count)
    require(size > 0 or count == 1)
    hex_string(manifest['contentHash'], 64)
    remaining = size
    for number, part in enumerate(manifest['parts'], 1):
        fields(part, ('n', 'plain', 'stored', 'hash'), ('messageId',))
        require(type(part['n']) is int and part['n'] == number)
        plain = decimal(part['plain'])
        require(plain <= remaining and (plain > 0 or size == 0))
        remaining -= plain
        stored = decimal(part['stored'], MAX_FRAGMENT)
        require(stored >= HEADER.size + 4 + 22)
        hex_string(part['hash'], 64)
        if 'messageId' in part:
            decimal(part['messageId'], (1 << 63) - 1)
    require(remaining == 0)
    return manifest


def open_regular(path):
    flags = os.O_RDONLY | getattr(os, 'O_BINARY', 0)
    flags |= getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0)
    require_nonlink(path)
    fd = os.open(path, flags)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), 'ioFailure')
        return os.fdopen(fd, 'rb')
    except BaseException:
        os.close(fd)
        raise


def require_nonlink(path):
    info = path.lstat()
    attributes = getattr(info, 'st_file_attributes', 0)
    require(not stat.S_ISLNK(info.st_mode)
            and not attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT, 'ioFailure')
    return info


@contextmanager
def verified_output(destination, name):
    """Write privately, then publish to the same directory without replacement."""
    require(stat.S_ISDIR(require_nonlink(destination).st_mode), 'ioFailure')
    directory_fd = None
    if (os.open in os.supports_dir_fd and os.link in os.supports_dir_fd
            and os.unlink in os.supports_dir_fd and hasattr(os, 'O_NOFOLLOW')):
        directory_fd = os.open(destination, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        parent = Path()
    else:
        for ancestor in destination.absolute().parents:
            require_nonlink(ancestor)
        parent = destination.resolve(strict=True)
    temporary = parent / ('.tvl-' + secrets.token_hex(16))
    target = parent / name
    try:
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_BINARY', 0)
        fd = os.open(temporary, flags, 0o600, dir_fd=directory_fd)
        try:
            with os.fdopen(fd, 'wb') as output:
                yield output
                output.flush()
                os.fsync(output.fileno())
            try:
                os.link(temporary, target, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
            except FileExistsError:
                raise TvlError('conflict') from None
        finally:
            os.unlink(temporary, dir_fd=directory_fd)
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def recover(manifest_path, fragments, destination, code):
    key = recovery_key(code)
    native = Native()
    with open_regular(manifest_path) as source, tempfile.TemporaryFile(mode='w+b') as staged:
        kind, object_id, number, _ = parse_header(source.read(HEADER.size))
        require(kind == 2, 'conflict')
        source.seek(0)
        # Each nonempty Raw record adds 26 bytes beyond its original payload.
        decode(native, source, key, (kind, object_id, number), MAX_METADATA,
               HEADER.size + 27 * MAX_METADATA, staged)
        staged.seek(0)
        manifest = read_manifest(staged, object_id)

    paths = {}
    for path in fragments:
        with open_regular(path) as source:
            kind, candidate_id, number, _ = parse_header(source.read(HEADER.size))
        require(kind == 1 and candidate_id == object_id, 'conflict')
        require(number <= manifest['count'] and number not in paths, 'conflict')
        paths[number] = path
    require(len(paths) == manifest['count'], 'missingPart')

    digest = hash32()
    codecs = set()
    with verified_output(destination, manifest['name']) as output:
        for part in manifest['parts']:
            number = part['n']
            plain_size = int(part['plain'])
            stored_size = int(part['stored'])
            with open_regular(paths[number]) as source:
                plain, stored, checksum, used = decode(
                    native, source, key, (1, object_id, number), plain_size,
                    stored_size, output, digest,
                )
            require(plain == plain_size and stored == stored_size)
            require(compare_digest(checksum, part['hash']), 'authenticationFailed')
            codecs.update(used)
        compression = {frozenset({0}): 'raw', frozenset({1}): 'zstd',
                       frozenset({0, 1}): 'mixed'}
        require(compression.get(frozenset(codecs)) == manifest['compression'])
        require(compare_digest(digest.hexdigest(), manifest['contentHash']),
                'authenticationFailed')
    return destination / manifest['name']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', required=True, type=Path)
    parser.add_argument('--destination', required=True, type=Path)
    parser.add_argument('fragments', type=Path, nargs='+')
    args = parser.parse_args()
    try:
        # No command-line option for this secret. When piping, use a private source.
        if sys.stdin.isatty():
            code = getpass.getpass('TVL recovery code: ')
        else:
            code = sys.stdin.readline(55).rstrip('\r\n')
        recover(args.manifest, args.fragments, args.destination, code)
    except TvlError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, EOFError, AttributeError):
        print('ioFailure', file=sys.stderr)
        return 1
    print('Recovery verified')
    return 0


if __name__ == '__main__':
    sys.exit(main())
