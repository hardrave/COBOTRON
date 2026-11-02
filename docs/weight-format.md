# Weight file format (`models/cobotron/weights.bin`)

This document describes the binary file that `tools/convert_weights.py` writes from the Hugging Face checkpoint and that the COBOL Weight_Loader (M3) and the numpy oracle read. It is written so that the loader can be built from this page alone. The source of truth for every offset is `tools/weight_format.py` (`HEADER_FIELDS`, `DIR_ENTRY_FIELDS`); `tests/python/test_format_docs.py` checks that the tables below agree with it.

The file has three parts, in this order:

1. the Weight_Header, 512 bytes at offset 0;
2. the Tensor_Directory, 146 entries of 128 bytes each (18,688 bytes) at offset 512;
3. the tensor data, from `data_offset` 19,200 to the end of the file.

For M1 the file is exactly 4,943,276,800 bytes: 19,200 header and directory bytes plus 1,235,814,400 float32 elements × 4 bytes = 4,943,257,600 data bytes.

## Source data and conversion

The checkpoint `model.safetensors` stores every tensor as bfloat16 (bf16). A bf16 value is the upper 16 bits of a float32, so the converter widens it exactly: it shifts the 16-bit pattern left by 16 bits and leaves the low 16 bits zero (`u16.astype('<u4') << 16`). Every bf16 value, including infinities and NaNs, becomes the float32 with the same value, bit for bit. No rounding happens anywhere in the conversion. `tests/python/test_weight_content.py` compares every element with `torch.Tensor.float()`.

All numbers in the file are little-endian, which is the native byte order of x86-64.

## Type legend

| Type | Bytes | Signedness | Endianness | GnuCOBOL USAGE (tech.md mapping) |
| --- | --- | --- | --- | --- |
| `bytes[n]` | n | n/a | n/a | `PIC X(n)` |
| `i32` | 4 | signed two's complement, values 0 to 2,147,483,647 in these files | LE | `BINARY-LONG` |
| `u32` | 4 | unsigned, values below 2^31 in these files | LE | `BINARY-LONG` (safe because every value is below 2^31) |
| `u64` | 8 | unsigned | LE | `BINARY-DOUBLE UNSIGNED` |
| `f64` | 8 | IEEE 754 binary64 | LE | `COMP-2` |
| `f32` | 4 | IEEE 754 binary32 (tensor data only) | LE | `COMP-1` |

`bytes[n]` is a raw byte array of length n; byte order does not apply to it. The Weight_File does not use `u32`; the type is listed because the legend is shared with `docs/tokenizer-format.md`.

COBOL note: `BINARY-LONG`, `BINARY-DOUBLE`, `COMP-1` and `COMP-2` are stored in the machine's native byte order, so on x86-64 they read these little-endian fields directly. Do not describe these fields as `PIC 9(n) COMP` or `BINARY`: GnuCOBOL stores those big-endian, and the values would come out byte-swapped.

## Weight_Header (512 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 8 | bytes[8] | n/a | magic | ASCII `COBOTWGT` |
| 8 | 4 | i32 | LE | format_version | 1 |
| 12 | 4 | i32 | LE | dtype_code | 1 = float32 (the only code) |
| 16 | 8 | u64 | LE | header_size | 512 |
| 24 | 8 | u64 | LE | dir_offset | 512 (equals header_size) |
| 32 | 8 | u64 | LE | dir_entry_size | 128 |
| 40 | 8 | u64 | LE | tensor_count | 146 |
| 48 | 8 | u64 | LE | data_offset | 19200 = 512 + 146 × 128, a multiple of 64 |
| 56 | 8 | u64 | LE | file_size | 4,943,276,800 for M1 |
| 64 | 8 | u64 | LE | header_checksum | Header_Checksum, see "Checksums" |
| 72 | 4 | i32 | LE | tied_embeddings | 1 = output projection reuses `tok_embeddings` |
| 76 | 4 | i32 | LE | hidden_size | 2048 |
| 80 | 4 | i32 | LE | num_layers | 16 |
| 84 | 4 | i32 | LE | num_heads | 32 |
| 88 | 4 | i32 | LE | num_kv_heads | 8 |
| 92 | 4 | i32 | LE | head_dim | 64 |
| 96 | 4 | i32 | LE | intermediate_size | 8192 |
| 100 | 4 | i32 | LE | vocab_size | 128256 |
| 104 | 4 | i32 | LE | hidden_act_code | 1 = silu |
| 108 | 4 | i32 | LE | rope_type_code | 1 = llama3 |
| 112 | 4 | i32 | LE | rope_original_max_pos | 8192 |
| 116 | 4 | i32 | LE | bos_id | 128000 |
| 120 | 4 | i32 | LE | eos_id | 128001 |
| 124 | 4 | i32 | LE | start_header_id | 128006 |
| 128 | 4 | i32 | LE | end_header_id | 128007 |
| 132 | 4 | i32 | LE | eot_id | 128009 |
| 136 | 8 | f64 | LE | rms_norm_eps | `config.json` `rms_norm_eps` (1e-5) |
| 144 | 8 | f64 | LE | rope_theta | `config.json` `rope_theta` (500000) |
| 152 | 8 | f64 | LE | rope_factor | `rope_scaling.factor` (32.0) |
| 160 | 8 | f64 | LE | rope_low_freq_factor | `rope_scaling.low_freq_factor` (1.0) |
| 168 | 8 | f64 | LE | rope_high_freq_factor | `rope_scaling.high_freq_factor` (4.0) |
| 176 | 32 | bytes[32] | n/a | source_sha256 | raw SHA-256 of `model.safetensors` |
| 208 | 32 | bytes[32] | n/a | payload_sha256 | Payload_Checksum: raw SHA-256 of bytes [data_offset, file_size), padding included |
| 240 | 272 | bytes[272] | n/a | reserved | zero |

Every numeric field starts at a multiple of its own size. Code 0 is invalid for every code field (`dtype_code`, `hidden_act_code`, `rope_type_code`), so an all-zero header is always rejected. The f64 values are the exact doubles that Python's `json` parser gives for the `config.json` text.

## Tensor_Directory entry (128 bytes)

Entry i (0 ≤ i < 146) starts at byte 512 + 128 × i of the file.

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 64 | bytes[64] | n/a | name | printable ASCII 0x21 to 0x7E, NUL padded, at least one NUL |
| 64 | 4 | i32 | LE | ndim | 1 or 2 |
| 68 | 4 | bytes[4] | n/a | reserved0 | zero |
| 72 | 8 | u64 | LE | dim0 | rows (Hugging Face shape[0]) |
| 80 | 8 | u64 | LE | dim1 | columns, or 0 when ndim is 1 |
| 88 | 8 | u64 | LE | dim2 | 0 |
| 96 | 8 | u64 | LE | dim3 | 0 |
| 104 | 8 | u64 | LE | data_offset | from the start of the file, a multiple of 64 |
| 112 | 8 | u64 | LE | byte_length | 4 × product of the used dims |
| 120 | 8 | bytes[8] | n/a | reserved1 | zero |

The name is followed by NUL bytes (0x00) up to 64 bytes; the longest M1 name, `tok_embeddings`, has 14 characters. In COBOL a `PIC X(64)` field holds it; compare it with a literal padded with `LOW-VALUES` (the COBOL name for NUL bytes), not with spaces.

## Tensor data

Each tensor is a contiguous block of float32 values in row-major order, as Hugging Face holds it. For a 2-D tensor with `dim0` rows and `dim1` columns, element (r, c) is at byte `data_offset + 4 × (r × dim1 + c)` of the file. A 1-D tensor of length `dim0` has element j at `data_offset + 4 × j`.

The 2-D tensors are `nn.Linear` weights, stored as [out_features, in_features], so the projection is y = W x with W of shape [dim0, dim1]. Fortran BLAS reads the same bytes as a column-major `dim1 × dim0` matrix, so y = W x is `sgemv_('T', dim1, dim0, 1, W, dim1, x, 1, 0, y, 1)` (see `tech.md`).

### Alignment

Every tensor's `data_offset` is a multiple of 64 bytes. The converter places each tensor at the next multiple of 64 after the end of the previous one and fills any gap with zero bytes. `data_offset` of the first tensor equals the header field `data_offset` (19,200 = 300 × 64). With the M1 shapes every tensor size is already a multiple of 64 bytes, so there are no gaps: the tensors are contiguous and the last one ends exactly at `file_size`.

### Canonical_Order

The directory and the data follow this order: index 0, then for each layer i from 0 to 15 the nine layer tensors, then index 145. Names in the file use the patterns below; `<i>` is the layer number in decimal without leading zeros (`layer.0.wq` … `layer.15.w2`).

| Index | Name | Shape | Source |
| --- | --- | --- | --- |
| 0 | `tok_embeddings` | [128256, 2048] | `model.embed_tokens.weight` |
| 1 + 9i | `layer.<i>.attn_norm` | [2048] | `model.layers.<i>.input_layernorm.weight` |
| 2 + 9i | `layer.<i>.wq` | [2048, 2048] | `model.layers.<i>.self_attn.q_proj.weight` |
| 3 + 9i | `layer.<i>.wk` | [512, 2048] | `model.layers.<i>.self_attn.k_proj.weight` |
| 4 + 9i | `layer.<i>.wv` | [512, 2048] | `model.layers.<i>.self_attn.v_proj.weight` |
| 5 + 9i | `layer.<i>.wo` | [2048, 2048] | `model.layers.<i>.self_attn.o_proj.weight` |
| 6 + 9i | `layer.<i>.ffn_norm` | [2048] | `model.layers.<i>.post_attention_layernorm.weight` |
| 7 + 9i | `layer.<i>.w1` | [8192, 2048] | `model.layers.<i>.mlp.gate_proj.weight` |
| 8 + 9i | `layer.<i>.w3` | [8192, 2048] | `model.layers.<i>.mlp.up_proj.weight` |
| 9 + 9i | `layer.<i>.w2` | [2048, 8192] | `model.layers.<i>.mlp.down_proj.weight` |
| 145 | `norm` | [2048] | `model.norm.weight` |

Meaning of the kinds: `attn_norm` and `ffn_norm` are the RMSNorm weights before attention and before the feed-forward block; `wq`, `wk`, `wv`, `wo` are the attention projections (32 query heads and 8 key/value heads of 64 elements); `w1` (gate), `w3` (up) and `w2` (down) form the SwiGLU feed-forward block, `w2(silu(w1 x) * w3 x)`; `norm` is the final RMSNorm.

### Tied embeddings

The checkpoint has no separate output projection (`lm_head.weight`). When `tied_embeddings` is 1, which it is for M1, the output projection reuses `tok_embeddings`: logits = `tok_embeddings` × h, where h is the 2048-element hidden state after the final `norm`. `tok_embeddings` row t is also the input embedding of token id t. With Fortran BLAS the logits are `sgemv_('T', 2048, 128256, 1, E, 2048, h, 1, 0, logits, 1)`.

### RoPE pairing

The rows of `wq` and `wk` are stored exactly as Hugging Face holds them, without the permutation that some other converters apply. Rotary position embedding therefore uses the `rotate_half` convention: inside each 64-element head of the query and key vectors, element j is rotated together with element j + 32, for j from 0 to 31, using frequency index j. It does not pair adjacent elements (2j, 2j + 1). M5 implements RoPE this way.

## Checksums

The file carries two checksums with different jobs:

- the **Header_Checksum** (`header_checksum`, offset 64) covers the header and directory. The COBOL Weight_Loader checks it at every start.
- the **Payload_Checksum** (`payload_sha256`, offset 208) covers the tensor data. Only the Python Weight_Reader and the tests check it.

The Weight_Loader checks only the Header_Checksum at start-up. It never reads the whole 4.9 GB payload to verify the Payload_Checksum, because a byte loop over 4.9 GB would take over an hour on the stock compiler.

### Header_Checksum

The covered range is 19,200 bytes: the 512 header bytes, followed by the 18,688 directory bytes (file bytes 0 to 19,199). While computing, both checksum fields are read as zero: bytes 64 to 71 (the Header_Checksum itself) and bytes 208 to 239 (the Payload_Checksum). Whatever those 40 bytes hold, the result is the same. This is why the converter can write the Payload_Checksum after the Header_Checksum without invalidating it.

```text
P = 2147483647                     (2^31 - 1, prime)
A = 1, B = 0
for each byte b (0..255) of the covered range, in file order:
    A = A + b;  if A >= P then A = A - P
    B = B + A;  if B >= P then B = B - P
checksum = B * 2^32 + A            (stored u64: low 4 bytes = A, high 4 bytes = B)
```

This is Adler-32 with a 31-bit prime modulus instead of 65521. The loop uses only additions, comparisons and subtractions, never a multiplication, a division or a bit operation.

**Range of every value.** A and B are always between 0 and P − 1, below 2^31. Before the reduction, `A + b` is at most (2^31 − 2) + 255 and `B + A` is at most 2 × (2^31 − 2); both are below 2^32. One subtraction of P is therefore always enough to bring the value back below P. The packed checksum is below 2^63. Every intermediate value fits a signed 64-bit integer with room to spare, so no step depends on overflow behaviour.

**Computing it in COBOL.**

- Hold A, B and the loop sums in `BINARY-DOUBLE` items (signed 64-bit integers). Every value above fits, so `ON SIZE ERROR` (the COBOL clause that fires when a result does not fit its receiving item) can never trigger, and it makes no difference whether GnuCOBOL computes in native binary or in its decimal intermediate form.
- Read each byte as `FUNCTION ORD(byte) - 1`. `ORD` returns the 1-based position of a character in the character set, so subtracting 1 gives the byte value 0 to 255.
- For bytes 64 to 71 and 208 to 239 use 0 instead of the file byte.
- COBOL never has to form the 64-bit packed value. Put a `REDEFINES` over the 8-byte `header_checksum` field: two `BINARY-LONG` items, the low half first because the file is little-endian. (`REDEFINES` gives a second description of the same bytes.) The first item must equal A and the second must equal B. Both are below 2^31, so they read correctly as signed 32-bit values.

**What it detects.** Changing any single byte of the covered range outside the two checksum fields, by d with 0 < |d| ≤ 255 < P, changes A by d mod P, which is never 0. So every single-byte change is detected. The checksum guards against truncated, mis-written and stray-edited headers, not against deliberate tampering.

### Worked examples

Each row gives the input bytes, A and B after the loop, and the result. The first two exercise the loop on its own (no bytes are zeroed). The third is a full 19,200-byte covered range and shows the zeroing of both checksum fields.

| Input | A | B | Header_Checksum (decimal) | Header_Checksum (hex) | stored bytes (LE) |
| --- | --- | --- | --- | --- | --- |
| `61 62 63` ("abc") | 295 | 589 | 2529735737639 | 0x0000024D00000127 | `27 01 00 00 4d 02 00 00` |
| 4200 × `ff` | 1071001 | 102156053 | 438756906724513689 | 0x0616C71500105799 | `99 57 10 00 15 c7 16 06` |
| 19,200 bytes, byte i = i mod 256, with bytes 64 to 71 and 208 to 239 read as zero | 2440309 | 1776302022 | 7629159092311112821 | 0x69E037C600253C75 | `75 3c 25 00 c6 37 e0 69` |

For "abc": A goes 1 → 98 → 196 → 295, and B goes 0 → 98 → 294 → 589. In the second example B passes P and is reduced. The third value is what `tools.weight_format.header_checksum` returns for that input, whatever bytes 64 to 71 and 208 to 239 contain:

```sh
env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools.weight_format import header_checksum as h; b=bytes(i%256 for i in range(19200)); print(h(b[:512], b[512:]))"
```

### Payload_Checksum

The Payload_Checksum is the SHA-256 of the file bytes from `data_offset` (19,200) up to `file_size`, padding included: 4,943,257,600 bytes for M1. The header field `payload_sha256` holds the 32 raw digest bytes, not hex text. The same digest, in hex, comes from:

```sh
tail -c +19201 models/cobotron/weights.bin | sha256sum
```

(`tail -c +N` starts at byte N counted from 1, so `+19201` starts at file offset 19,200.) Compare its output with the 64 hex digits that `make inspect-weights` prints for `payload_sha256`.

The Weight_Reader (`tools/weight_format.py`, `open_weights`) checks it by default, as its last check; `verify_payload=False` skips it. The COBOL Weight_Loader never checks it.

## Weight_Reader check order

`open_weights` runs these checks in this order and stops at the first failure. Its error names the check, for example `header_checksum: stored 0x… computed 0x…`. Each check assumes that every earlier check passed.

```text
magic
format_version
header_size
dtype
tensor_count
directory_layout
file_size
header_checksum
architecture
canonical_order
alignment
byte_length
overlap
bounds
payload_checksum
```

### What each check rejects

| # | Check | Fails when |
| --- | --- | --- |
| 1 | magic | file shorter than 8 bytes, or bytes 0 to 7 are not `COBOTWGT` |
| 2 | format_version | not 1 |
| 3 | header_size | not 512, or the file is shorter than 512 bytes |
| 4 | dtype | `dtype_code` is not 1 (float32) |
| 5 | tensor_count | not 146 |
| 6 | directory_layout | `dir_offset` is not `header_size`, `dir_entry_size` is not 128, or `data_offset` is not a multiple of 64 or is below the end of the directory |
| 7 | file_size | the `file_size` field is not the actual size of the file, or the file ends before the directory does |
| 8 | header_checksum | the recomputed Header_Checksum is not the stored one |
| 9 | architecture | any stored constant or code differs from `tools/constants.py` (f64 compared bit for bit) |
| 10 | canonical_order | an entry's name, ndim, dims (unused dims must be 0) or name padding differs from the Canonical_Order entry |
| 11 | alignment | a tensor `data_offset` is not a multiple of 64 |
| 12 | byte_length | `byte_length` is not 4 × product of the dims |
| 13 | overlap | offsets do not increase strictly, a tensor starts before the end of the previous one, or the first tensor starts before `data_offset` |
| 14 | bounds | a tensor ends past `file_size`, or the last tensor's end is not `file_size` |
| 15 | payload_checksum | SHA-256 of bytes [data_offset, file_size) is not `payload_sha256`; skipped only with `verify_payload=False` |

Checks 5 and 6 come before the Header_Checksum because they decide which bytes it covers, and check 7 guarantees that the directory lies inside the file. The payload check is last because it is the only one that reads the 4.9 GB of tensor data. The M3 COBOL Weight_Loader can follow the same order for checks 1 to 14 and skip check 15.

## Reading the file from COBOL (M3 outline)

A COBOL data item cannot describe 4.9 GB, so the loader does not read the file into working storage. It maps the file with `mmap` through `cobol/platform.cob` and gets a `USAGE POINTER` (a C `void *`) to byte 0. It then uses `SET ADDRESS OF` a `LINKAGE SECTION` item to lay the header and directory descriptions over the mapped bytes, runs checks 1 to 14, and hands out `pointer + data_offset` for each tensor. `SET ptr UP BY n` advances a pointer by n bytes. The mmap length and offset arguments are `size_t`/`off_t` and must be passed `BY VALUE SIZE 8` (see `tech.md`), or a file over 4 GiB is mapped short.
