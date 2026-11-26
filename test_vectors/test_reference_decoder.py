"""Synthetic TVL-v1 acceptance cases using fresh native encryption per test."""

import base64
import ctypes as c
import json
from pathlib import Path
import tempfile
import unittest

from tool import verify_tvl as tvl


class Fixtures:
    def __init__(self, directory):
        self.directory = directory
        self.key = bytes(range(32))
        self.object_id = bytes(range(16))
        payload = self.key + tvl.hash32(b'TVR1' + self.key).digest()[:4]
        self.code = 'TVR1-' + base64.urlsafe_b64encode(payload).decode('ascii')
        sodium = tvl.library('sodium')
        sodium.sodium_init()
        ptr, size, ull = c.c_void_p, c.c_size_t, c.c_ulonglong
        prefix = 'crypto_secretstream_xchacha20poly1305_'
        self.state_size = tvl.signature(sodium, prefix + 'statebytes', size)()
        self.init_push = tvl.signature(sodium, prefix + 'init_push', c.c_int, ptr, ptr, ptr)
        self.push = tvl.signature(sodium, prefix + 'push', c.c_int, ptr, ptr, ptr,
                                  ptr, ull, ptr, ull, c.c_ubyte)
        zstd = tvl.library('zstd')
        self.compress = tvl.signature(zstd, 'ZSTD_compress', size, ptr, size, ptr, size, c.c_int)

    def write(self, kind, number, records):
        # Explicit offsets provide a separate construction path from the decoder.
        domain = b'TVL1 object' + bytes([kind]) + self.object_id + number.to_bytes(4, 'little')
        key = tvl.hash32(domain, key=self.key).digest()
        state = c.create_string_buffer(self.state_size)
        stream = c.create_string_buffer(24)
        assert self.init_push(state, stream, key) == 0
        header = b'TVL\0' + bytes([1, kind, 56, 0, 0, 0, 1, 0])
        header += self.object_id + number.to_bytes(4, 'little') + stream.raw
        output = bytearray(header)
        for index, (codec, original, body, tag) in enumerate(records):
            payload = bytes([codec]) + original.to_bytes(4, 'little') + body
            length = len(payload) + 17
            length_bytes = length.to_bytes(4, 'little')
            ad = header + index.to_bytes(8, 'little') + length_bytes
            ciphertext = c.create_string_buffer(length)
            assert self.push(state, ciphertext, None, payload, len(payload),
                             ad, len(ad), tag) == 0
            output.extend(length_bytes + ciphertext.raw)
        path = self.directory / f'synthetic-{kind}-{number}'
        path.write_bytes(output)
        return path

    def files(self, sources=(b'tvl test', b'Z' * 8192), name='recovered.bin'):
        paths, parts = [], []
        for number, data in enumerate(sources, 1):
            codec = int(len(data) > 100)
            body = data
            if codec:
                zipped = c.create_string_buffer(len(data))
                length = self.compress(zipped, len(data), data, len(data), 3)
                assert length < len(data)
                body = zipped[:length]
            path = self.write(1, number, [(codec, len(data), body, 3)])
            encrypted = path.read_bytes()
            parts.append({
                'n': number, 'plain': str(len(data)), 'stored': str(len(encrypted)),
                'hash': tvl.hash32(encrypted).hexdigest(),
            })
            paths.append(path)
        manifest = {
            'version': 1, 'id': self.object_id.hex(), 'name': name, 'mime': None,
            'created': None, 'modified': None, 'uploaded': '2026-01-01T00:00:00.000Z',
            'compression': 'mixed' if len(sources) > 1 else 'raw',
            'count': len(parts), 'parts': parts, 'size': str(sum(map(len, sources))),
            'contentHash': tvl.hash32(b''.join(sources)).hexdigest(),
        }
        encoded = json.dumps(manifest).encode()
        middle = len(encoded) // 2
        manifest_path = self.write(2, 0, [
            (0, middle, encoded[:middle], 0),
            (0, len(encoded) - middle, encoded[middle:], 3),
        ])
        return manifest_path, paths


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.out = self.directory / 'out'
        self.out.mkdir()
        self.fixture = Fixtures(self.directory)

    def recover(self, manifest, parts, code=None):
        return tvl.recover(manifest, parts, self.out, code or self.fixture.code)

    def assert_empty(self):
        self.assertEqual(list(self.out.iterdir()), [])

    def test_mixed_compression_with_renamed_out_of_order_parts(self):
        manifest, parts = self.fixture.files()
        path = self.recover(manifest, parts[::-1])
        self.assertEqual(path.read_bytes(), b'tvl test' + b'Z' * 8192)

    def test_checked_in_interoperability_vector(self):
        directory = Path(__file__).with_name('v1')
        manifest, = directory.glob('*.tvlm')
        parts = sorted(directory.glob('*.tvlf'), reverse=True)
        code = (directory / 'recovery.txt').read_text(encoding='ascii').strip()
        expected = (directory / 'content.blake2b256').read_text(encoding='ascii').strip()
        recovered = self.recover(manifest, parts, code)
        self.assertEqual(tvl.hash32(recovered.read_bytes()).hexdigest(), expected)

    def test_empty_file(self):
        manifest, parts = self.fixture.files((b'',))
        self.assertEqual(self.recover(manifest, parts).read_bytes(), b'')

    def test_wrong_check_and_valid_code_for_wrong_vault(self):
        manifest, parts = self.fixture.files()
        wrong_key = bytes(reversed(self.fixture.key))
        checksum = tvl.hash32(b'TVR1' + wrong_key).digest()[:4]
        wrong_vault = 'TVR1-' + base64.urlsafe_b64encode(wrong_key + checksum).decode()
        for code in (wrong_vault, self.fixture.code[:-4] + 'aaaa'):
            with self.subTest(code_length=len(code)):
                with self.assertRaisesRegex(tvl.TvlError, '^authenticationFailed$'):
                    self.recover(manifest, parts, code)
                self.assert_empty()

    def test_corrupt_fragment_never_published(self):
        manifest, parts = self.fixture.files()
        payload = bytearray(parts[1].read_bytes())
        payload[-1] ^= 1
        parts[1].write_bytes(payload)
        with self.assertRaisesRegex(tvl.TvlError, '^authenticationFailed$'):
            self.recover(manifest, parts)
        self.assert_empty()
        self.assertEqual(parts[1].read_bytes(), payload)

    def test_bad_framing_never_published(self):
        for suffix in (b'', b'trailing bytes'):
            manifest, parts = self.fixture.files()
            data = parts[1].read_bytes()
            parts[1].write_bytes(data + suffix if suffix else data[:-1])
            with self.assertRaisesRegex(tvl.TvlError, '^malformed$'):
                self.recover(manifest, parts)
            self.assert_empty()

    def test_missing_duplicate_and_out_of_set_parts(self):
        manifest, parts = self.fixture.files()
        for subset, error in ((parts[:1], 'missingPart'), ([parts[0]] * 2, 'conflict')):
            with self.assertRaisesRegex(tvl.TvlError, f'^{error}$'):
                self.recover(manifest, subset)
            self.assert_empty()

    def test_authenticated_duplicate_manifest_keys(self):
        payload = b'{"id":1,"id":2}'
        manifest = self.fixture.write(2, 0, [(0, len(payload), payload, 3)])
        with self.assertRaisesRegex(tvl.TvlError, '^malformed$'):
            self.recover(manifest, [])
        self.assert_empty()

    def test_authenticated_reserved_name_rejected(self):
        manifest, parts = self.fixture.files(name='COM1.txt')
        with self.assertRaisesRegex(tvl.TvlError, '^malformed$'):
            self.recover(manifest, parts)
        self.assert_empty()

    def test_decoder_accepts_a_valid_frame_larger_than_its_plaintext(self):
        # Encoding chooses raw for this input. The compressed frame is still valid.
        compressed = c.create_string_buffer(64)
        length = self.fixture.compress(compressed, len(compressed), b'a', 1, 1)
        self.assertGreater(length, 1)
        part = self.fixture.write(1, 1, [(1, 1, compressed[:length], 3)])
        with part.open('rb') as source, tempfile.TemporaryFile() as output:
            tvl.decode(tvl.Native(), source, self.fixture.key,
                       (1, self.fixture.object_id, 1), 1, part.stat().st_size, output)
            output.seek(0)
            self.assertEqual(output.read(), b'a')

    def test_authenticated_unknown_codec_and_excess_output_budget(self):
        native = tvl.Native()
        for codec, original, limit, error in (
            (9, 1, 1, 'unsupported'),
            (1, tvl.BLOCK + 1, tvl.BLOCK + 1, 'limitExceeded'),
            (1, 2, 1, 'limitExceeded'),
        ):
            path = self.fixture.write(1, 1, [(codec, original, b'a', 3)])
            with path.open('rb') as source:
                with tempfile.TemporaryFile() as output:
                    with self.assertRaisesRegex(tvl.TvlError, f'^{error}$'):
                        tvl.decode(native, source, self.fixture.key,
                                   (1, self.fixture.object_id, 1), limit,
                                   path.stat().st_size, output)
                    self.assertEqual(output.tell(), 0)

    def test_existing_symlink_is_preserved(self):
        manifest, parts = self.fixture.files()
        original = self.directory / 'outside'
        original.write_bytes(b'existing')
        target = self.out / 'recovered.bin'
        try:
            target.symlink_to(original)
        except OSError:
            self.skipTest('symbolic links are unavailable')
        with self.assertRaisesRegex(tvl.TvlError, '^conflict$'):
            self.recover(manifest, parts)
        self.assertTrue(target.is_symlink())
        self.assertEqual(original.read_bytes(), b'existing')

    def test_existing_file_is_preserved(self):
        manifest, parts = self.fixture.files()
        target = self.out / 'recovered.bin'
        target.write_bytes(b'existing')
        with self.assertRaisesRegex(tvl.TvlError, '^conflict$'):
            self.recover(manifest, parts)
        self.assertEqual(list(self.out.iterdir()), [target])
        self.assertEqual(target.read_bytes(), b'existing')


if __name__ == '__main__':
    unittest.main()
