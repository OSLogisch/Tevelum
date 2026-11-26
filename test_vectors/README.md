# TVL v1 synthetic vectors

The checked-in `v1/` set contains two fragments, one raw and one Zstd-compressed, and a two-record manifest. Its 8,200-byte original is the eight ASCII bytes `tvl test` followed by 8,192 uppercase ASCII `Z` bytes. Its public synthetic recovery code is derived from the bytes 0 through 31 in ascending order. Each container was produced with a fresh native libsodium Secretstream header.

On a machine with Python 3.10+, libsodium and libzstd, run the following from the repository root. The destination must support same-directory hard links and have no existing file named `recovered.bin`.

```sh
mkdir recovered
python tool/verify_tvl.py \
  --manifest test_vectors/v1/000102030405060708090a0b0c0d0e0f.tvlm \
  --destination recovered \
  test_vectors/v1/000102030405060708090a0b0c0d0e0f_000002.tvlf \
  test_vectors/v1/000102030405060708090a0b0c0d0e0f_000001.tvlf \
  < test_vectors/v1/recovery.txt
b2sum -l 256 recovered/recovered.bin
cat test_vectors/v1/content.blake2b256
python -m unittest discover -s test_vectors -v
```

For private data, enter the recovery code at the interactive prompt. The reference decoder accepts a TVL manifest and its exact fragment set. Fragment names and argument order are immaterial.
