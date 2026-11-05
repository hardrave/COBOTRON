# Design Document: M3 Weight_Loader and Oracle

## Overview

M3 delivers the first half of the real model work and the numpy reference it will be judged against. Two halves, four programs, two test drivers, and the make rules that prove them:

**COBOL half (the runtime):**

1. **`cobol/weight-loader.cob`** (program-id `WEIGHT-LOADER`, data prefix `WL-`) maps `models/cobotron/weights.bin` through the M2 Platform_Wrapper, runs checks 1–14 of the Weight_Reader order before trusting any byte, then hands out one `USAGE POINTER` per tensor laid under a `LINKAGE SECTION` record. It never copies a tensor into `WORKING-STORAGE`, and it calls no library symbol directly — `PF-MAP-FILE`/`PF-UNMAP-FILE` for the mapping and `BL-GEMV` for the one matrix product are the only bridges out.
2. Two new copybooks: **`cobol/copy/architecture.cpy`** (the expected Architecture_Constants, mirroring `tools/constants.py`) and **`cobol/copy/canonical-order.cpy`** (the 146 expected tensor names, ndim and dims, generated from `tools/weight_format.py`). A third, **`cobol/copy/weight-loader.cpy`**, holds the caller-side argument records, like the M2 `blas.cpy`/`platform.cpy`.

**Python half (the reference and its tooling):**

3. **`tools/oracle.py`** reads the Weight_File with the Weight_Reader (`tools.weight_format.open_weights`) and computes one Transformer_Layer and the full Forward_Pass over 16 layers in numpy float32, dumps every layer-0 intermediate plus `final_norm` and `logits` as `.npy`, and in a verification mode checks itself against Hugging Face `transformers` float32 eager.
4. **`tools/compare_dump.py`** compares a Raw_Float32_Dump written by COBOL against a `.npy` reference under configurable `rtol`/`atol`.
5. **`tools/break_weights.py`** writes 15 sparse defect files under `build/`, each failing exactly one Validation_Check (14 checks + one `truncated`), confirmed by the Weight_Reader before the COBOL loader is tested against them.

**Tests and gate:**

6. **`tests/cobol/test-weight-loader.cob`** → `build/test-weight-loader`, printing `WEIGHT-LOADER TESTS: all passed`, which runs the spot-check and the broken-file refusals.
7. **`tests/cobol/test-query-projection.cob`** → `build/test-query-projection`, printing `QUERY-PROJECTION TESTS: all passed`, which computes `q = WQ·x` through `BL-GEMV` and compares to the Oracle.
8. Make rules `test-weight-loader`, `test-query-projection`, `test-m3`, and the gate `test` (M1+M2+M3), with real dependencies so only a changed `.cob` recompiles and nothing reconverts.

The milestone gate (from `roadmap.md`): a spot-check is bit-exact, and the `layer.0.wq` projection matches the Oracle within the written tolerance.

### Research findings that shape the design

These are settled in the cited artifacts; they are load-bearing for the interfaces below.

- **The loader reads the file in place, never into storage.** A COBOL data item cannot describe 4.9 GB. `PF-MAP-FILE` returns a `USAGE POINTER` to byte 0 and the mapped length; the loader lays `LINKAGE SECTION` records over the mapped bytes with `SET ADDRESS OF item TO ptr`, and reaches tensor *i* at `ptr + data_offset` with `SET ptr UP BY n` (`docs/weight-format.md`, "Reading the file from COBOL"). `SET … UP BY` advances a pointer by a byte count; the count is held in a 64-bit `BINARY-DOUBLE UNSIGNED` because tensor offsets reach 4.9 billion, past a 32-bit range.
- **Multi-byte integers in the file are little-endian and must not be read as `PIC 9 COMP`/`BINARY`.** GnuCOBOL stores `PIC 9(n) COMP`/`BINARY` big-endian and would byte-swap the value. The native-order usages read the little-endian fields directly on x86-64: `i32` → `BINARY-LONG`, `u64` → `BINARY-DOUBLE UNSIGNED`, `f64` → `COMP-2`, `f32` → `COMP-1`, `bytes[n]` → `PIC X(n)` (`docs/weight-format.md` type legend, `foreign-calls.md`). This is the single most important rule for the header and directory overlays.
- **The checksum uses only add/compare/subtract, in 64-bit integers.** The Adler-style Header_Checksum over the 19,200 header-and-directory bytes keeps every intermediate below 2³², so a signed 64-bit `BINARY-DOUBLE` holds it with room; `ON SIZE ERROR` can never fire (`docs/weight-format.md`, "Computing it in COBOL"). Each byte is read as `FUNCTION ORD(byte) − 1`; bytes 64–71 and 208–239 are read as zero.
- **BLAS is reached only through `BL-GEMV`, column-major by the transpose trick.** A 2-D tensor is an `nn.Linear` weight stored row-major `[out, in]`; `y = W·x` for `W` of shape `[dim0, dim1]` is `BL-GEMV(W, x, y, n=dim0, k=dim1)`, which the M2 wrapper turns into `sgemv_('T', dim1, dim0, 1, W, dim1, x, 1, 0, y, 1)` (`cobol/blas.cob`, `foreign-calls.md`).
- **Architecture f64 fields compare bit for bit.** The Weight_Reader compares `rms_norm_eps`, `rope_theta`, `rope_factor`, `rope_low_freq_factor`, `rope_high_freq_factor` as their 8 raw bytes (`tools/weight_format.py`, `_f64_bits`). COBOL matches this by overlaying a `PIC X(8)` on both the header field and the expected copybook constant and comparing alphanumerically, not by numeric `COMP-2` equality.
- **The Payload_Checksum is skipped.** Hashing the 4.9 GB payload in COBOL would take over an hour; the loader runs checks 1–14 and stops before `payload_checksum`, which only the Python Weight_Reader verifies (`docs/weight-format.md`, "Checksums").
- **The Platform_Wrapper keeps the mapping alive across calls.** `PLATFORM` is not `INITIAL`, so its Mapping_Table survives between the `PF-MAP-FILE` and the matching `PF-UNMAP-FILE`. The Weight_Loader is likewise not `INITIAL`: it keeps the mapping pointer, length, and parsed directory between `WL-LOAD` and the later `WL-TENSOR-PTR`/`WL-UNMAP` calls (`cobol/platform.cob`, M2 design).

## Architecture

```mermaid
flowchart TB
  subgraph runtime[COBOL runtime - M3]
    WL[cobol/weight-loader.cob<br/>WEIGHT-LOADER, prefix WL-<br/>WL-LOAD / WL-TENSOR-PTR / WL-UNMAP]
    ACPY[copy/architecture.cpy<br/>expected constants]
    CANPY[copy/canonical-order.cpy<br/>146 names + ndim + dims<br/>generated]
    WL -. COPY .-> ACPY
    WL -. COPY .-> CANPY
  end
  subgraph wrappers[M2 wrappers - the only FFI bridge]
    PF[cobol/platform.cob<br/>PF-MAP-FILE PF-UNMAP-FILE]
    BL[cobol/blas.cob<br/>BL-GEMV]
  end
  WL -->|mmap len SIZE 8| PF
  subgraph tests[M3 COBOL tests]
    TWL[test-weight-loader.cob<br/>spot-check + broken-file refusals]
    TQP[test-query-projection.cob<br/>q = WQ x]
  end
  TWL --> WL
  TQP --> WL
  TQP -->|y = W x| BL
  subgraph file[models/cobotron/weights.bin - mapped, read-only]
    HDR[512-byte header]
    DIR[146 x 128-byte directory]
    DAT[float32 tensor data]
  end
  WL -. SET ADDRESS OF over mapped bytes .-> file
  subgraph pyref[Python reference and tooling - M3]
    OR[tools/oracle.py<br/>Transformer_Layer + Forward_Pass<br/>dump mode / verify mode]
    CMP[tools/compare_dump.py<br/>raw f32 dump vs .npy]
    BRK[tools/break_weights.py<br/>15 sparse defect files]
    WR[(tools/weight_format.py<br/>open_weights / header_checksum<br/>canonical_tensors)]
    HF[[transformers float32 eager]]
  end
  OR --> WR
  BRK --> WR
  OR --> HF
  TQP -->|raw f32 dump| CMP
  TWL -->|raw f32 dump| CMP
  OR -->|.npy dumps| CMP
  BRK -->|15 files| TWL
  WR -. same file, same checks 1-14 .-> file
```

### Files added in M3

```text
cobol/weight-loader.cob              Weight_Loader (program-id WEIGHT-LOADER, prefix WL-)
cobol/copy/weight-loader.cpy         caller-side argument records for WEIGHT-LOADER
cobol/copy/architecture.cpy          expected Architecture_Constants (mirrors tools/constants.py)
cobol/copy/canonical-order.cpy       146 expected name/ndim/dims, generated from weight_format.py
tools/oracle.py                      Oracle: Transformer_Layer + Forward_Pass, dump + verify modes
tools/compare_dump.py                Comparison_Tool: raw f32 dump vs .npy
tools/break_weights.py               Broken_File_Generator: 15 sparse defect files under build/
tools/gen_canonical_cpy.py           generator that writes cobol/copy/canonical-order.cpy
tests/cobol/test-weight-loader.cob   Weight_Loader_Test -> build/test-weight-loader
tests/cobol/test-query-projection.cob Query_Projection_Test -> build/test-query-projection
tests/python/test_weight_loader_*.py property drivers (see Correctness Properties)
tests/python/test_compare_dump.py    Comparison_Tool property/example tests
tests/python/test_break_weights.py   Broken_File_Generator property/example tests
tests/python/test_oracle.py          Oracle determinism / stage-set tests
docs/weight-format.md                extended with the M3 loader section (already present)
```

The FFI rule holds: only `blas.cob` and `platform.cob` call a library symbol, and the Weight_Loader reaches them by entry name. The copybooks hold only record descriptions and VALUE clauses, no CALL statements, so they are not a bridge.

### Build and process conventions (reused from M1/M2)

- Compile flags are the project's: `COBFLAGS := -x -free -fstatic-call`, link `-lopenblas`, no C source among the inputs (Requirement 15 criterion 1).
- Each test binary prints its success line only when every case passed and exits 0; on any failure it prints one line per failing case and exits non-zero, omitting the success line.
- Every Weight_Loader operation returns 0 or −1 in `RETURN-CODE`; a test driver does `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN` so no stray value leaks into the exit status (`foreign-calls.md`).
- `WEIGHT-LOADER` is **not** declared `INITIAL`, so GnuCOBOL keeps its `WORKING-STORAGE` (mapping pointer, length, parsed directory, loaded flag) between calls — the same mechanism the M2 Platform_Wrapper relies on for its Mapping_Table.

## Components and Interfaces

Two calling layers appear throughout, exactly as in M2. The **caller layer** is COBOL-to-COBOL: a driver `CALL`s an entry name with all arguments `BY REFERENCE` and reads the Result_Code from `RETURN-CODE`. The **FFI layer** is the M2 wrapper calling C/Fortran. The Weight_Loader lives entirely in the caller layer; it never touches the FFI layer directly.

COBOL type legend (from `tech.md`, reused from `docs/weight-format.md`):

| COBOL USAGE | C type | Bytes | Used for |
| --- | --- | --- | --- |
| `BINARY-LONG` | `int` | 4, native-endian | `i32` header/dir fields, dims as reported to caller |
| `BINARY-DOUBLE` | `int64_t` | 8, native-endian | checksum sums, signed 64-bit arithmetic |
| `BINARY-DOUBLE UNSIGNED` | `uint64_t`/`size_t` | 8, native-endian | `u64` fields, offsets, lengths, mapped length |
| `COMP-1` | `float` | 4 | f32 tensor data, x/y vectors |
| `COMP-2` | `double` | 8 | f64 header fields |
| `USAGE POINTER` | `void *` | 8 | mapping start, tensor pointers |
| `PIC X(n)` | `char[n]` | n | magic, names, raw byte regions, f64 bit compares |

A `PIC 9(n) COMP`/`BINARY` field is big-endian in GnuCOBOL and is never laid over a file field.

### Weight_Loader (`cobol/weight-loader.cob`, program-id `WEIGHT-LOADER`, prefix `WL-`)

One primary entry (unused by callers) and three secondary `ENTRY` points. `ENTRY "name" USING …` declares an extra linkable symbol in the one program, real only because of `-fstatic-call`; its `USING` items are `LINKAGE SECTION` records the caller's `BY REFERENCE` arguments are laid over. Every `ENTRY` ends with `GOBACK`, and the helper paragraphs go after all entries — the ordering that crashed `PF-MAP-FILE` in M2 if violated (`foreign-calls.md`).

#### Caller-side records (`cobol/copy/weight-loader.cpy`)

```cobol
*> Load_Operation
01 WL-PATH-PTR          USAGE POINTER.      *> in: addr of NUL-terminated path
01 WL-DIAG.                                 *> out: diagnostics, valid when RC = -1
   05 WL-DIAG-CHECK     PIC X(16).          *>   failing check name, e.g. "header_checksum"
   05 WL-DIAG-INDEX     BINARY-LONG.        *>   offending directory entry index, else -1
   05 WL-DIAG-CONST     PIC X(24).          *>   first differing constant (architecture), else spaces
   05 WL-DIAG-STORED    BINARY-DOUBLE UNSIGNED. *> stored header_checksum (header_checksum fail)
   05 WL-DIAG-COMPUTED  BINARY-DOUBLE UNSIGNED. *> computed header_checksum (header_checksum fail)
*> Tensor_Pointer_Operation
01 WL-TENSOR-NAME       PIC X(64).          *> in: name, space-padded; matched to the NUL-padded entry
01 WL-TENSOR-POINTER    USAGE POINTER.      *> out: first byte of the tensor, or NULL
01 WL-TENSOR-DIM0       BINARY-LONG.        *> out: rows / element count, or 0
01 WL-TENSOR-DIM1       BINARY-LONG.        *> out: columns, or 0 for a 1-D tensor
```

`WL-TENSOR-NAME` is `PIC X(64)` and space-padded by the caller; the loader compares it to the canonical name text and does not require the caller to embed NUL bytes (see the `canonical_order` check for how the file's NUL padding is validated separately).

#### `WL-LOAD` — Load_Operation (Requirements 1, 2, 3, 4, 5, 7)

`CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG`.

1. If a mapping from a previous `WL-LOAD` is still active, release it first (idempotent re-load), so the loaded state is well-defined.
2. `CALL "PF-MAP-FILE" USING WL-PATH-PTR WL-MAP-PTR WL-MAP-LEN`. If `RETURN-CODE` ≠ 0, set `WL-DIAG-CHECK` to spaces, leave the loaded flag false, set `RETURN-CODE` to −1, and return having performed no check and left `WORKING-STORAGE` otherwise unchanged (R1.3). The loader passes the mapped length the wrapper reports; the wrapper already maps the whole 4.9 GB file via `SIZE 8` lengths (R1.1).
3. Run the 14 checks in order (next section). The first failing check sets `WL-DIAG-CHECK` to its name (and the extra diagnostic fields for `header_checksum`/`architecture`/directory checks), sets `RETURN-CODE` to −1, leaves the loaded flag false, and returns without reading any later field (R2.1, R7.1–7.4).
4. On all 14 passing, populate the parsed-directory table (Data Models), set the loaded flag true, clear `WL-DIAG`, set `RETURN-CODE` to 0.

All reads are through `SET ADDRESS OF` a `LINKAGE` record over the mapping; no tensor data is copied into `WORKING-STORAGE` (R1.2).

#### `WL-TENSOR-PTR` — Tensor_Pointer_Operation (Requirement 6)

`CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER WL-TENSOR-DIM0 WL-TENSOR-DIM1`.

- If no successful `WL-LOAD` is active, set the pointer to `NULL`, both dims to 0, `RETURN-CODE` to −1 (R6.6).
- Trim `WL-TENSOR-NAME` and match it, byte-for-byte case-sensitively, against the parsed-directory names (which equal the Canonical_Order after a passing load). On no match, including an empty name, set the pointer to `NULL`, both dims to 0, `RETURN-CODE` to −1 (R6.5).
- On a match, `SET WL-TENSOR-POINTER TO WL-MAP-PTR` then `SET WL-TENSOR-POINTER UP BY <entry data_offset>`, so the pointer is `mapping start + data_offset` (R6.1). Report `dim0` and, for a 2-D tensor, `dim1` (R6.3); for a 1-D tensor report `dim0` as the element count and `dim1` as 0 (R6.4). `RETURN-CODE` to 0. The pointer stays valid for direct reads as long as the mapping is active (R6.2).

#### `WL-UNMAP` — Unmap step (Requirement 1 criteria 4–5)

`CALL "WL-UNMAP"`. If a mapping is active, `CALL "PF-UNMAP-FILE" USING WL-MAP-PTR WL-MAP-LEN` with the exact pointer and length recorded by `WL-LOAD`, clear the loaded flag, set `RETURN-CODE` to 0 (R1.4). If none is active, set `RETURN-CODE` to −1 and make no `PF-UNMAP-FILE` call (R1.5).

#### Header and directory overlays (little-endian, native usages)

The header is laid over the mapping start; a directory entry is laid over `mapping start + 512 + 128·i`. The field descriptions sit at the exact byte offsets of `docs/weight-format.md`, using native usages so the little-endian file fields read directly (never `PIC 9 COMP`/`BINARY`):

```cobol
LINKAGE SECTION.
01 WL-HEADER.
   05 WL-H-MAGIC            PIC X(8).                 *> offset 0
   05 WL-H-FORMAT-VERSION   BINARY-LONG.              *> 8   i32
   05 WL-H-DTYPE-CODE       BINARY-LONG.              *> 12  i32
   05 WL-H-HEADER-SIZE      BINARY-DOUBLE UNSIGNED.   *> 16  u64
   05 WL-H-DIR-OFFSET       BINARY-DOUBLE UNSIGNED.   *> 24  u64
   05 WL-H-DIR-ENTRY-SIZE   BINARY-DOUBLE UNSIGNED.   *> 32  u64
   05 WL-H-TENSOR-COUNT     BINARY-DOUBLE UNSIGNED.   *> 40  u64
   05 WL-H-DATA-OFFSET      BINARY-DOUBLE UNSIGNED.   *> 48  u64
   05 WL-H-FILE-SIZE        BINARY-DOUBLE UNSIGNED.   *> 56  u64
   05 WL-H-CHECKSUM.                                  *> 64  u64 (REDEFINES below)
      10 WL-H-CK-LOW        BINARY-LONG.              *>   low 4 bytes  = A
      10 WL-H-CK-HIGH       BINARY-LONG.              *>   high 4 bytes = B
   05 WL-H-TIED-EMBEDDINGS  BINARY-LONG.              *> 72  i32
   05 WL-H-HIDDEN-SIZE      BINARY-LONG.              *> 76  i32
   05 WL-H-NUM-LAYERS       BINARY-LONG.              *> 80  i32
   05 WL-H-NUM-HEADS        BINARY-LONG.              *> 84  i32
   05 WL-H-NUM-KV-HEADS     BINARY-LONG.              *> 88  i32
   05 WL-H-HEAD-DIM         BINARY-LONG.              *> 92  i32
   05 WL-H-INTERMEDIATE     BINARY-LONG.              *> 96  i32
   05 WL-H-VOCAB-SIZE       BINARY-LONG.              *> 100 i32
   05 WL-H-HIDDEN-ACT-CODE  BINARY-LONG.              *> 104 i32
   05 WL-H-ROPE-TYPE-CODE   BINARY-LONG.              *> 108 i32
   05 WL-H-ROPE-ORIG-MAX    BINARY-LONG.              *> 112 i32
   05 WL-H-BOS-ID           BINARY-LONG.              *> 116 i32
   05 WL-H-EOS-ID           BINARY-LONG.              *> 120 i32
   05 WL-H-START-HEADER-ID  BINARY-LONG.              *> 124 i32
   05 WL-H-END-HEADER-ID    BINARY-LONG.              *> 128 i32
   05 WL-H-EOT-ID           BINARY-LONG.              *> 132 i32
   05 WL-H-RMS-NORM-EPS     COMP-2.                   *> 136 f64
   05 WL-H-ROPE-THETA       COMP-2.                   *> 144 f64
   05 WL-H-ROPE-FACTOR      COMP-2.                   *> 152 f64
   05 WL-H-ROPE-LOW-FREQ    COMP-2.                   *> 160 f64
   05 WL-H-ROPE-HIGH-FREQ   COMP-2.                   *> 168 f64
   05 WL-H-SOURCE-SHA256    PIC X(32).                *> 176 bytes[32]
   05 WL-H-PAYLOAD-SHA256   PIC X(32).                *> 208 bytes[32]
   05 WL-H-RESERVED         PIC X(272).               *> 240 bytes[272]

01 WL-DIR-ENTRY.
   05 WL-D-NAME             PIC X(64).                *> 0   bytes[64], NUL padded
   05 WL-D-NDIM             BINARY-LONG.              *> 64  i32
   05 WL-D-RESERVED0        PIC X(4).                 *> 68  bytes[4]
   05 WL-D-DIM0             BINARY-DOUBLE UNSIGNED.   *> 72  u64
   05 WL-D-DIM1             BINARY-DOUBLE UNSIGNED.   *> 80  u64
   05 WL-D-DIM2             BINARY-DOUBLE UNSIGNED.   *> 88  u64
   05 WL-D-DIM3             BINARY-DOUBLE UNSIGNED.   *> 96  u64
   05 WL-D-DATA-OFFSET      BINARY-DOUBLE UNSIGNED.   *> 104 u64
   05 WL-D-BYTE-LENGTH      BINARY-DOUBLE UNSIGNED.   *> 112 u64
   05 WL-D-RESERVED1        PIC X(8).                 *> 120 bytes[8]
```

`WL-H-CHECKSUM` is read two ways: as a whole 8-byte `u64` for the stored value, and through the `WL-H-CK-LOW`/`WL-H-CK-HIGH` split so the computed `A` (low) and `B` (high) can be compared without forming the packed 64-bit number — exactly the `REDEFINES` arrangement `docs/weight-format.md` prescribes. (`REDEFINES` gives a second description of the same storage; the low half is first because the file is little-endian.)

`WL-D-NAME` is `PIC X(64)`. The magic and canonical names are NUL-padded, and COBOL calls the NUL byte `LOW-VALUES`; name comparisons therefore compare against `LOW-VALUES`-padded patterns, not spaces (`docs/weight-format.md`).

#### The 14 Validation_Checks, in Weight_Reader order

The loader stops at the first failure, sets `RETURN-CODE` to −1, records `WL-DIAG-CHECK` (and the extra fields noted), and returns. Before each read it bounds the needed byte range against `WL-MAP-LEN` so a truncated file is refused at the first check whose bytes fall past the mapped length, and no byte at or beyond `WL-MAP-LEN` is read (R7.3, R3.5). This mirrors the `actual_size <` guards in `tools/weight_format.py._check_header`.

| # | Check | Loader logic (fails ⇒ `WL-DIAG-CHECK` = the name) | Requirement |
| --- | --- | --- | --- |
| 1 | `magic` | `WL-MAP-LEN` ≥ 8 and `WL-H-MAGIC` = `"COBOTWGT"` | R2.2, R7.3 |
| 2 | `format_version` | `WL-MAP-LEN` ≥ 12 and `WL-H-FORMAT-VERSION` = 1 | R2.3 |
| 3 | `header_size` | `WL-MAP-LEN` ≥ 24, `WL-H-HEADER-SIZE` = 512, and `WL-MAP-LEN` ≥ 512 | R2.4 |
| 4 | `dtype` | `WL-H-DTYPE-CODE` = 1 | R2.5 |
| 5 | `tensor_count` | `WL-H-TENSOR-COUNT` = 146 | R2.6 |
| 6 | `directory_layout` | `dir_offset` = `header_size`; `dir_entry_size` = 128; `data_offset` is a multiple of 64 and ≥ `header_size + 146·128` (= 19200) | R2.7 |
| 7 | `file_size` | `WL-H-FILE-SIZE` = `WL-MAP-LEN`, and `WL-MAP-LEN` ≥ 19200 | R2.8, R7.3 |
| 8 | `header_checksum` | computed checksum = stored; on fail also set `WL-DIAG-STORED`/`WL-DIAG-COMPUTED` | R3 |
| 9 | `architecture` | every Architecture_Constant equals its expected value; on fail set `WL-DIAG-CONST` to the first differing constant in header-field order | R4 |
| 10 | `canonical_order` | for entries 0…145 in order: the 64 name bytes (padding included), `ndim`, and all four dims equal the Canonical_Order entry; on fail set `WL-DIAG-INDEX` to the lowest failing index | R5.4 |
| 11 | `alignment` | every entry `data_offset` is a multiple of 64; `WL-DIAG-INDEX` = lowest failing | R5.5 |
| 12 | `byte_length` | every entry `byte_length` = 4 × product of used dims; `WL-DIAG-INDEX` = lowest failing | R5.6 |
| 13 | `overlap` | offsets strictly increase, no entry starts before the previous entry's end, entry 0 ≥ header `data_offset`; `WL-DIAG-INDEX` = lowest failing | R5.7 |
| 14 | `bounds` | no entry ends past `file_size`, and the last entry ends exactly at `file_size`; `WL-DIAG-INDEX` = lowest failing | R5.8 |

Checks 1–9 read only the header (and, for check 8, the directory bytes). Checks 10–14 walk the 146 directory entries in ascending index order, evaluating all entries within a check and reporting the lowest failing index, then stopping before the next check (R5.1–5.2). The loader deliberately does not run `payload_checksum`: no byte of the tensor payload is read during `WL-LOAD` (R3.5).

**Non-obvious COBOL note:** the name match in check 10 compares a 64-byte region exactly, NUL padding included. The loader checks the file entry's name text against the canonical text and that every byte of the file entry past the text length is `LOW-VALUES`, which is byte-for-byte equivalent to comparing against a `LOW-VALUES`-padded literal — and avoids embedding raw NUL bytes in source. The generated copybook also provides each name as a 64-byte hex literal for a direct `PIC X(64)` compare (see Data Models), so the loader can compare the whole region in one statement.

#### Header_Checksum in COBOL (Requirement 3)

The covered range is the 19,200 contiguous header-and-directory bytes, laid over the mapping as `WL-COVERED PIC X(19200)`. Two sums in signed 64-bit integers:

```cobol
MOVE 1 TO WL-CK-A          *> BINARY-DOUBLE
MOVE 0 TO WL-CK-B          *> BINARY-DOUBLE
PERFORM VARYING WL-I FROM 1 BY 1 UNTIL WL-I > 19200
    *> bytes 64..71 (1-based 65..72) and 208..239 (209..240) read as zero
    IF (WL-I >= 65 AND WL-I <= 72) OR (WL-I >= 209 AND WL-I <= 240)
        MOVE 0 TO WL-BYTE-VAL
    ELSE
        COMPUTE WL-BYTE-VAL = FUNCTION ORD(WL-COVERED(WL-I:1)) - 1
    END-IF
    ADD WL-BYTE-VAL TO WL-CK-A
    IF WL-CK-A >= 2147483647  SUBTRACT 2147483647 FROM WL-CK-A  END-IF
    ADD WL-CK-A TO WL-CK-B
    IF WL-CK-B >= 2147483647  SUBTRACT 2147483647 FROM WL-CK-B  END-IF
END-PERFORM
```

`FUNCTION ORD(ch)` returns the 1-based position of a character in the collating sequence, so `ORD − 1` is the byte value 0…255. The modulus 2,147,483,647 and the add/compare/subtract shape match `tools.weight_format.checksum` exactly, and every intermediate stays below 2³² so `ON SIZE ERROR` never fires. The check passes when `WL-CK-A` = `WL-H-CK-LOW` and `WL-CK-B` = `WL-H-CK-HIGH` (both below 2³¹, read as signed 32-bit via the `REDEFINES`). `docs/weight-format.md` gives the worked examples (`"abc"` → A 295, B 589; the 19,200-byte ramp → the packed value with both checksum fields zeroed) that the checksum property test replays against this COBOL path.

#### Architecture_Constants copybook (`cobol/copy/architecture.cpy`, Requirement 4)

A single copybook holding the expected values, equal to `tools/constants.py` and the header encoding in `tools/weight_format.py` (R4.3). The integer constants are `BINARY-LONG VALUE`; the five f64 constants are stored as their exact 8-byte IEEE-754 patterns so the comparison is bit-for-bit (R4.1):

```cobol
01 WL-EXP.
   05 WL-EXP-TIED-EMBEDDINGS  BINARY-LONG VALUE 1.
   05 WL-EXP-HIDDEN-SIZE      BINARY-LONG VALUE 2048.
   05 WL-EXP-NUM-LAYERS       BINARY-LONG VALUE 16.
   05 WL-EXP-NUM-HEADS        BINARY-LONG VALUE 32.
   05 WL-EXP-NUM-KV-HEADS     BINARY-LONG VALUE 8.
   05 WL-EXP-HEAD-DIM         BINARY-LONG VALUE 64.
   05 WL-EXP-INTERMEDIATE     BINARY-LONG VALUE 8192.
   05 WL-EXP-VOCAB-SIZE       BINARY-LONG VALUE 128256.
   05 WL-EXP-HIDDEN-ACT-CODE  BINARY-LONG VALUE 1.
   05 WL-EXP-ROPE-TYPE-CODE   BINARY-LONG VALUE 1.
   05 WL-EXP-ROPE-ORIG-MAX    BINARY-LONG VALUE 8192.
   05 WL-EXP-BOS-ID           BINARY-LONG VALUE 128000.
   05 WL-EXP-EOS-ID           BINARY-LONG VALUE 128001.
   05 WL-EXP-START-HEADER-ID  BINARY-LONG VALUE 128006.
   05 WL-EXP-END-HEADER-ID    BINARY-LONG VALUE 128007.
   05 WL-EXP-EOT-ID           BINARY-LONG VALUE 128009.
   *> f64 constants as little-endian IEEE-754 byte patterns, compared bit for bit:
   05 WL-EXP-RMS-NORM-EPS   PIC X(8) VALUE X"F168E388B5F8E43E".  *> 1e-5
   05 WL-EXP-ROPE-THETA     PIC X(8) VALUE X"0000000080841E41".  *> 500000.0
   05 WL-EXP-ROPE-FACTOR    PIC X(8) VALUE X"0000000000004040".  *> 32.0
   05 WL-EXP-ROPE-LOW-FREQ  PIC X(8) VALUE X"000000000000F03F".  *> 1.0
   05 WL-EXP-ROPE-HIGH-FREQ PIC X(8) VALUE X"0000000000001040".  *> 4.0
```

The `architecture` check evaluates the fields in header-field order so the "first differing constant" is deterministic (R4.2): `tied_embeddings`, `hidden_size`, `num_layers`, `num_heads`, `num_kv_heads`, `head_dim`, `intermediate_size`, `vocab_size`, `hidden_act_code`, `rope_type_code`, `rope_original_max_pos`, `bos_id`, `eos_id`, `start_header_id`, `end_header_id`, `eot_id`, `rms_norm_eps`, `rope_theta`, `rope_factor`, `rope_low_freq_factor`, `rope_high_freq_factor`. Integer fields compare for equality; each f64 field is compared by overlaying a `PIC X(8)` on the header field (`WL-H-ROPE-THETA` etc.) and comparing it alphanumerically to the stored expected pattern — the COBOL equivalent of the Weight_Reader's `_f64_bits(got) == _f64_bits(want)` (R4.1). On the first mismatch, `WL-DIAG-CONST` names that constant and the loader stops (R4.4–4.5).

The exact hex patterns are not hand-typed trustingly: a tiny Python check in `tests/python/test_weight_loader_arch.py` asserts each `X"…"` literal in the copybook equals `struct.pack("<d", value)` for the matching `tools.constants` value, so the copybook cannot drift from the single source of truth.

#### Canonical_Order table (`cobol/copy/canonical-order.cpy`, Requirement 5)

**Decision: the table is generated into a copybook from `tools/weight_format.py`, keeping one source of truth.** `tools/gen_canonical_cpy.py` imports `canonical_tensors()` and `layout()` and writes `cobol/copy/canonical-order.cpy`: 146 entries, each the 64-byte name as an exact hex literal (text plus NUL padding), `ndim`, and the four dims. Regenerating is a make target (`cobol/copy/canonical-order.cpy` depends on `tools/weight_format.py` and `tools/constants.py`), and `tests/python/test_weight_loader_canonical.py` asserts the committed copybook matches a fresh generation, so the COBOL table can never silently diverge from the Python layout. The directory and data order is index 0 `tok_embeddings`, then the nine tensors of layers 0…15, then index 145 `norm` (`docs/weight-format.md` Canonical_Order).

```cobol
01 WL-CANON.
   05 WL-CANON-ENTRY OCCURS 146 TIMES.
      10 WL-CANON-NAME   PIC X(64).   *> exact 64 bytes incl NUL padding (hex literal)
      10 WL-CANON-NDIM   BINARY-LONG.
      10 WL-CANON-DIM0   BINARY-DOUBLE UNSIGNED.
      10 WL-CANON-DIM1   BINARY-DOUBLE UNSIGNED.
      10 WL-CANON-DIM2   BINARY-DOUBLE UNSIGNED.
      10 WL-CANON-DIM3   BINARY-DOUBLE UNSIGNED.
```

An `OCCURS` with `VALUE` per item is produced by emitting each entry as its own `05 FILLER` group with `VALUE` clauses, then a `REDEFINES` of the whole block as the `OCCURS` table — the generator writes both halves so the table is both initialised and subscriptable. The `canonical_order` check compares each file entry's 64 name bytes to `WL-CANON-NAME(i)`, its `ndim` to `WL-CANON-NDIM(i)`, and its four dims to the canonical dims, failing at the lowest index whose region differs.

#### Query projection path (Requirement 10)

The Query_Projection_Test drives the loader and `BL-GEMV`:

1. `WL-LOAD` the committed Weight_File; on failure report the load error and exit non-zero (R10.5).
2. `WL-TENSOR-PTR "tok_embeddings"` → `E` with dims `[128256, 2048]`; `WL-TENSOR-PTR "layer.0.wq"` → `WQ` with dims `[2048, 2048]`. On either lookup failure, report and exit non-zero (R10.5).
3. Take the first `prompt_ids` token of the Acceptance_Fixture, `t = 128000`. Its embedding row is `E + 4·(t·2048)`: `SET WL-X-PTR TO E`, `SET WL-X-PTR UP BY (t * 2048 * 4)` (the byte offset is held in a `BINARY-DOUBLE UNSIGNED` because `128000·2048·4 ≈ 1.05 × 10⁹` exceeds a 32-bit range), then lay a `COMP-1 OCCURS 2048` record over `WL-X-PTR` and copy it into the working-storage input vector `x`. Reading the row through the loader's pointer (not a separate file read) is what R10.1 requires.
4. `CALL "BL-GEMV" USING WQ x y 2048 2048` — for `WQ` of shape `[out=2048, in=2048]`, `y = WQ·x` is `BL-N = dim0 = 2048` (rows/out) and `BL-K = dim1 = 2048` (cols/in), which the wrapper issues as `sgemv_('T', 2048, 2048, 1, WQ, 2048, x, 1, 0, y, 1)` (`cobol/blas.cob`). `W` is passed as the loader's `USAGE POINTER` straight into `BL-W-PTR` — an address inside the mapping, never a COBOL copy of the 16 MB matrix.
5. Write `y` (2048 `COMP-1` = 8192 raw little-endian bytes, no header) as a Raw_Float32_Dump: a `SEQUENTIAL` file whose single record is the `COMP-1 OCCURS 2048` block redefined as `PIC X(8192)`, one `WRITE`.
6. `compare_dump.py` checks the dump against a **dedicated raw-embedding reference**, *not* the Oracle's `wq` Stage dump, under the Comparison_Tolerance `allclose(rtol=1e-4, atol=2048·1e-6)` (R10.2–10.3). On mismatch the test reports the largest absolute diff, the largest relative diff, and the index of the largest absolute diff, and exits non-zero (R10.4); the tolerance is stated in the test source and is never widened (R10.3).

**Why a dedicated reference, not the `wq` Stage dump.** The Oracle's `wq` Stage computes `WQ · attn_norm(embedding)` — the true layer path, with RMSNorm applied to the embedding row first. The COBOL Query_Projection_Test computes `WQ · (raw embedding row)`, with **no RMSNorm**. Comparing the COBOL result against the `wq` Stage dump would therefore never match, because the two sides feed `WQ` a different input vector. The M3 query-projection gate instead compares against a separate reference that uses the identical raw embedding row and identical `WQ`:

- The reference is numpy `WQ @ E[prompt_ids[0]]`, where `E[prompt_ids[0]]` is the raw `tok_embeddings` row for the first acceptance-prompt id (`<|begin_of_text|>` = 128000) read by the Weight_Reader, and `WQ` is the `layer.0.wq` weight, also read by the Weight_Reader. No RMSNorm is applied on either side.
- A small helper in `tools/oracle.py` (used by the query-projection test harness), e.g. `write_query_projection_reference(weights, out_path)`, reads the same `E[128000]` raw row and the same `WQ` through `open_weights`, computes `WQ @ E[128000]` in float32, and writes the 2048-element result as a `.npy`. The COBOL dump (`WQ · raw embedding` through `BL-GEMV`) is then compared against exactly this `.npy`.
- Because both sides use the identical raw embedding row and the identical `WQ`, this gate isolates the BLAS matrix-vector path (row-major `W·x` via the transpose trick, COBOL `COMP-1` ↔ OpenBLAS `sgemv_`), not the attention semantics. RMSNorm, RoPE, and the rest of the layer are deliberately out of scope here; they are exercised against the Stage dumps in M5.

The `wq` Stage dump (`WQ · attn_norm(embedding)`) is unchanged and remains the M5 layer reference; only the M3 query-projection gate uses this dedicated raw-embedding reference.

### Oracle (`tools/oracle.py`, Requirements 11, 12, 13)

A numpy-float32 reference computed with no inference library at compute time (R11.1). Structure:

- **Weights.** `open_weights(path)` (full validation, payload checksum included) yields read-only `<f4` views. The Oracle reshapes each `[out, in]` linear weight for a right-multiply `y = x·Wᵀ` (equivalently `W·x` per column), matching the COBOL `BL-GEMV` convention and `docs/weight-format.md`. If `open_weights` raises `WeightFormatError`, the Oracle reports the rejection and its reason and computes no stage (R11.6).
- **Embeddings.** `embeddings[p] = tok_embeddings[prompt_ids[p]]` for the P input positions.
- **Transformer_Layer** (one Llama decoder layer, all float32, R11.2):
  - `attn_norm`: RMSNorm with eps 1e-5, `h / sqrt(mean(h²) + eps) · attn_norm_weight`.
  - `wq`, `wk`, `wv`: linear projections → `[P, 2048]`, `[P, 512]`, `[P, 512]`.
  - reshape to heads: 32 query heads, 8 kv heads, `head_dim` 64.
  - `q_rope`, `k_rope`: RoPE with the `rotate_half` convention (element `j` paired with `j+32` inside each 64-wide head) and Llama 3 frequency scaling — base `theta` 500000, `factor` 32.0, `low_freq_factor` 1.0, `high_freq_factor` 4.0, `original_max_position_embeddings` 8192 — computed as the HF `llama3` rope does (wavelength thresholds from low/high factors, smooth interpolation between scaled and unscaled frequencies).
  - `attn_scores`: `q·kᵀ / sqrt(head_dim)` per query head, with GQA (each kv head shared by 4 query heads) and a causal mask applied over the P positions — masked positions (key position > query position) are set to −inf (or a large negative sentinel), so `attn_probs` is 0 there.
  - `attn_probs`: softmax over the key axis in float32.

  **M5 comparison note (masking).** The `attn_scores` Stage holds the scaled `q·kᵀ` with the causal mask applied; its masked upper triangle (key position > query position) is −inf / a large negative sentinel and the corresponding `attn_probs` entries are 0. COBOL in M5 will **not compute the masked entries at all** (it only walks keys up to the query position), so the M5 comparison of `attn_scores` and `attn_probs` SHALL compare only the **causal part** — entries where key position ≤ query position — and SHALL exclude masked positions from any numeric comparison. The Oracle still dumps the **full** matrix (including the masked upper triangle) for inspection; it is the comparison tooling that masks those entries out before comparing, so a −inf/sentinel on one side and an uncomputed entry on the other never enter a numeric diff.
  - `attn_context`: `probs·v`, heads concatenated back to `[P, 2048]`.
  - `wo`: output projection `[P, 2048]`.
  - `attn_residual`: `embeddings + wo`.
  - `ffn_norm`: RMSNorm with the `ffn_norm` weight.
  - `w1` (gate), `w3` (up): `[P, 8192]` each.
  - `swiglu`: `silu(w1) * w3`, with `silu(z) = z · sigmoid(z)`.
  - `w2` (down): `[P, 2048]`.
  - `ffn_residual`: `attn_residual + w2` — the layer-0 output hidden states.
- **Forward_Pass** (R11.3): stack the Transformer_Layer over all 16 layers (layer *i* uses `layer.<i>.*`), then `final_norm` (RMSNorm with `norm`) and `logits = final_norm · tok_embeddingsᵀ`, width 128256, per input position. Accepts 1…2048 positions; runs the 42 `prompt_ids` for the acceptance prompt (R11.4).
- **Determinism** (R11.1): fixed dtype float32, fixed operation order, no RNG, so two runs on the same weights and `prompt_ids` give bit-identical outputs for every emitted value.

**Dump mode** (R12): emit the float32 tensor of every Stage in the Stage_Names list. Exactly 20 `.npy` files — the 18 layer-0 stages (`embeddings`, `attn_norm`, `wq`, `wk`, `wv`, `q_rope`, `k_rope`, `attn_scores`, `attn_probs`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`, `w1`, `w3`, `swiglu`, `w2`, `ffn_residual`) plus the whole-model `final_norm` and `logits` — written float32, C-contiguous, under a `build/` dump directory (default `build/oracle-dump/`), one file per stage named `<stage>.npy` (R12.1–12.3). Writes atomically (temp file then rename, as `tools/atomic.py` already does elsewhere) so a failure leaves no partial `.npy` (R12.5), and never writes under `models/` or `tests/fixtures/` (R12.2). Two runs produce byte-identical files (R12.4).

**Verification mode** (R13): compute the Forward_Pass for the acceptance prompt and obtain, from the Reference_Transformer (Hugging Face `transformers`, float32, eager attention) for the same 42-token prompt, both the final logits and the per-layer hidden states via `output_hidden_states=True` — the 17 states, the input embeddings plus the output of each of the 16 decoder layers (R13.1).

The binding gate is **discrete** (argmax and greedy ids). The float bounds are a secondary, regression-catching check, not a substitute for the discrete gate.

*Discrete gate (binding):*

- **Argmax everywhere** (R13.3): the Oracle's argmax equals the Reference's argmax at every input position; on a mismatch, report each differing position.
- **Greedy ids** (R13.4): greedy decoding from the prompt produces exactly the fixture's `answer_ids` in order, stopping at the fixture stop ids `[128001, 128008, 128009]` (`tools.constants.GENERATION_EOS_IDS`).

*Float bounds (secondary, measured-and-margin):*

- **Per-layer hidden states** (R13.2): compare the Oracle's own hidden state at each of the 17 comparison points (input embeddings, then the output of each of the 16 decoder layers) to the Reference's `hidden_states` at the same point. This catches a small RoPE or attention error that argmax would hide, at the earliest layer it appears. When several layers disagree, the **earliest** layer is reported first (matching the workflow rule to fix the earliest failing stage first).
- **Logits** (R13.2): compare the final logits over all positions and all 128256 vocab entries.

Rather than a guessed constant, each comparison bound is derived from one real measurement (the Measured_And_Margin scheme below). On its first run the verification task measures the actual maximum absolute difference between the Oracle and the Reference_Transformer for the final logits and for the hidden state after every decoder layer, records those numbers, and sets each bound to the measured max abs diff times a stated safety margin (**factor 4**, rounded up to a round number). The test fails if a later run exceeds the recorded bound. On a logits or hidden-state mismatch, report the largest absolute difference with its comparison point (layer index), input position, and vocabulary/hidden index.

**Hard sanity ceiling on the measured diff (1e-3).** The measured max abs diff is only safe to turn into a bound if the Oracle is actually correct; otherwise the measurement silently folds an Oracle bug into the accepted bound and every later run passes against a wrong reference. To stop that, a fixed sanity ceiling of **1e-3** gates the first run. If ANY measured max abs diff — the final logits OR any one of the per-layer hidden states — is greater than 1e-3, the verification task SHALL NOT set or record any bound, SHALL NOT mark verification passed, and SHALL stop and print the measured max abs diff for every comparison point (all 16 decoder-layer hidden states and the final logits) together with the index/position of the largest difference at each point, for the user to inspect before any bound is committed. Only when every measured max abs diff is at or below 1e-3 may the task set each bound to `measured × 4` (rounded up to a round number) and record it in the placeholder table. This 1e-3 ceiling is a correctness gate on the Oracle itself, not a tolerance to be relaxed: a float32 numpy reimplementation of Llama should agree with HF float32 to well under 1e-3 across all positions and all layers, so a measured diff above 1e-3 means an Oracle bug — most likely in RoPE, attention masking, or GQA head grouping — and not a gap to accept. This is consistent with the project rule that the reference is right only until proven otherwise (here the Oracle must prove itself against HF before its numbers are trusted) and with fixing the earliest failing stage first (the per-point printout surfaces the earliest layer that breaches the ceiling).

On any disagreement the Oracle exits non-zero and does not alter the fixture or widen a recorded bound (R13.5); if the Reference logits, the Reference hidden states, or the fixture cannot be obtained, it reports which input was unavailable and exits non-zero (R13.6).

**Measured_And_Margin bounds (populated by the verification task's first run and committed with it).** The concrete numbers below do not exist until the verification task runs against the real weights; the task measures them once, fills in the cells, and commits them with its run. Each `bound` cell is `measured max abs diff × 4`, rounded up to a round number — but only if the first run cleared the hard 1e-3 sanity ceiling above. If any measured max abs diff (any layer hidden state or the final logits) exceeds 1e-3, the task records no bounds and leaves these cells empty: a breach of the ceiling means an Oracle bug to fix, not a bound to commit.

Measured by task 7.1's first run against the real weights for the 42-token acceptance prompt. Every measured max abs diff cleared the 1e-3 sanity ceiling (the largest is the final logits at 8.0 × 10⁻⁵), so the bounds are recorded. `bound = measured × 4`, rounded up to one significant figure; they also live in `tools/oracle.py` `VERIFY_BOUNDS`.

| Comparison point | Measured max abs diff | Bound (= measured × 4, rounded up) |
| --- | --- | --- |
| input embeddings | 0.0 | 0.0 |
| hidden state after layer 0 | 6.68 × 10⁻⁶ | 3 × 10⁻⁵ |
| hidden state after layer 1 | 6.10 × 10⁻⁵ | 3 × 10⁻⁴ |
| … (layers 2–14, each) | 6.10 × 10⁻⁵ | 3 × 10⁻⁴ |
| final norm (after layer 15) | 3.96 × 10⁻⁵ | 2 × 10⁻⁴ |
| final logits | 8.01 × 10⁻⁵ | 4 × 10⁻⁴ |

The input-embeddings state (comparison point 0) is read straight from `tok_embeddings` on both sides and agrees exactly (measured 0.0, bound 0.0 — a bit-exact regression guard, since both sides read the identical float32 weights).

**Hugging Face normalizes the last `output_hidden_states`.** `transformers` returns 17 residual-stream states, but its last one (`hidden_states[16]`) is captured *after* the model's final RMSNorm, not as the raw layer-15 output. So the 17 Oracle-vs-Reference points are: the input embeddings, the raw output of decoder layers 0…14 (HF states 1…15), and then the Oracle's `final_norm` against HF's post-norm state 16 — a like-for-like comparison. This still catches a layer-15 error (it would perturb `final_norm`), and the final logits point then exercises the tied-embedding projection on top. The per-layer row labeled "layer 15" in earlier drafts is this `final norm (after layer 15)` row.

**Why measured-and-margin, not a guessed constant.** Both sides are float32, but they differ in summation order (numpy/BLAS reductions vs. the Reference's kernels) and in the exact RoPE/softmax expression order. Float32 unit roundoff is ε ≈ 1.19 × 10⁻⁷. A dot product of length K accumulates error on the order of √K·ε relative to the operand magnitude; the contraction lengths here are 2048 (attention/output/logits) and 8192 (FFN), so √K·ε ≈ 5 × 10⁻⁶, compounding across 16 layers' residual stream and the final `[128256 × 2048]` logits projection. Rather than pick a single loose constant for all of this, each bound is derived from one real measurement of the actual Oracle-vs-Reference gap at that comparison point, times a safety margin of 4 (rounded up). This is tight enough that a regression at any layer trips the bound, yet has headroom for legitimate float32 reassociation; the margin factor and the measured numbers live in the Oracle source / this design and are not widened to pass (R13.5). The per-layer bounds catch an error at the earliest layer it appears, well before it could perturb an argmax. The argmax-at-every-position and greedy-ids checks remain the binding gate; the float bounds are a guard against numeric drift that argmax would hide.

### Comparison_Tool (`tools/compare_dump.py`, Requirement 14)

A small CLI. Arguments: dump path, `.npy` reference path, optional `--rtol` (default `1e-5`), optional `--atol` (default `1e-8`) (R14.5).

1. Parse tolerances first; if either is negative or not a parseable non-negative real, report the offending value and exit non-zero without reading the arrays (R14.7).
2. Open both paths; on any open/read error, or if the reference is not a valid `.npy`, report which path failed and why and exit non-zero without comparing (R14.6).
3. Read the dump as contiguous little-endian float32 (`np.fromfile(dump, dtype="<f4")`) and the reference with `np.load` (R14.1). If the element counts differ, report both counts and exit non-zero without comparing (R14.2).
4. Flatten both and compare with `np.allclose(actual, expected, rtol, atol)`; exit 0 iff every value is within tolerance (R14.3). On failure, report the largest absolute difference, the largest relative difference, and the flat index of the largest absolute difference, and exit non-zero (R14.4).

### Broken_File_Generator (`tools/break_weights.py`, Requirement 8)

Derives 15 defect files from a valid Weight_File input (the committed `models/cobotron/weights.bin` by default), each differing by exactly one defect and each confirmed by the Weight_Reader to fail its intended check before the COBOL loader is tested against it.

- **Input precondition** (R8.7): if the input is absent, unreadable, or itself fails any Validation_Check (checked with `open_weights(path, verify_payload=False)` — the header-and-directory checks, which is what the defects target), write no output files, leave existing `build/` outputs unchanged, and exit non-zero with a message naming the unmet precondition.
- **Sparse output** (R8.5): each output is a sparse file under `build/` (default `build/broken/`). Only the 19,200 header-and-directory bytes (and any byte a defect must set) are real; the payload is a file hole created by `truncate`/`seek`-to-`file_size`-then-write-nothing (or `os.ftruncate`), so the 15 files together occupy kilobytes, not tens of gigabytes. The committed `models/` file is never modified (R8.5).
- **One defect per check** (R8.1–8.2): 14 defect files, one per check `magic`…`bounds`, plus one `truncated` file cut below 19,200 bytes — 15 files. Each defect violates its target check's precondition while leaving every earlier check satisfiable. Examples: `magic` flips a magic byte; `format_version` sets it to 2; `tensor_count` sets 145; `directory_layout` sets `dir_entry_size` to 127; `file_size` sets the field ≠ actual; `header_checksum` flips one covered byte and does **not** repair the checksum; `architecture` sets `num_heads` to 31; `canonical_order` corrupts entry 7's name; `alignment` sets an entry `data_offset` to a non-multiple of 64; `byte_length` sets an entry length wrong; `overlap` makes two offsets non-increasing; `bounds` sets the last entry's end ≠ `file_size`.
- **Repair dependent fields** (R8.4): because `header_checksum` sits before the directory checks, any defect in bytes 0–19,199 that is *not* itself the `header_checksum` target must recompute and rewrite the Header_Checksum (`tools.weight_format.header_checksum`) so the file reaches and fails exactly its intended check rather than tripping `header_checksum` first. The `file_size`/`bounds` defects likewise adjust only their own field. The sparse payload is all zeros, so a payload-dependent check is never the target (the loader skips `payload_checksum` anyway).
- **Self-confirmation** (R8.3): after writing each file, the generator opens it with `open_weights(..., verify_payload=False)` and asserts the raised `WeightFormatError.check` equals the intended check name (for `truncated`, the first check whose bytes fall past the file length). If any file fails to fail as intended, the generator errors out.
- **Determinism** (R8.6): no randomness; two runs from the same input produce byte-identical files.
- **Cleanup** (R8.8): the Weight_Loader_Test deletes the 15 files after the refusal test runs, so no weight-file copy is left on disk.

### Weight_Loader_Test (`tests/cobol/test-weight-loader.cob` → `build/test-weight-loader`, Requirements 9, 15)

Same pass/fail discipline as the M2 drivers: each case prints nothing on success and a diagnostic line on failure; the driver prints `WEIGHT-LOADER TESTS: all passed` and `STOP RUN` with `MOVE 0 TO RETURN-CODE` only if no case failed.

- **Spot-check** (R9): `WL-LOAD` the committed file, obtain pointers for a fixed set of at least three tensors including at least one 2-D and one 1-D tensor — `tok_embeddings` (2-D), `layer.0.attn_norm` (1-D), `layer.0.wq` (2-D), and `norm` (1-D). Read at least 200 float32 values from predetermined positions through the loader's pointers, including at least one value from the first row and one from the last row of a 2-D tensor and at least one from a 1-D tensor, so offset arithmetic across tensor boundaries is exercised (R9.1, R9.6). Write them in read order as a Raw_Float32_Dump; a companion Python step reads the same positions with the Weight_Reader and `compare_dump.py` checks them as raw 32-bit values byte-for-byte, zero tolerance (R9.2–9.3). On any differing bit it reports the position, loader value, and reference value and exits non-zero (R9.4); a load or lookup failure reports the failing tensor/step and exits non-zero (R9.5).
- **Broken-file refusals** (R7): run `WL-LOAD` against each of the 15 generated files and assert `RETURN-CODE` = −1, `WL-DIAG-CHECK` equals the intended check name, and that a following `WL-TENSOR-PTR` returns `NULL` with a non-success status (R7.5). Delete the 15 files afterward (R8.8).

To stay under a minute per task (R15.9), the spot-check reads a few hundred values, not whole tensors, and the refusal test uses the kilobyte-sized sparse files; neither reads the 4.9 GB payload.

### Query_Projection_Test (`tests/cobol/test-query-projection.cob` → `build/test-query-projection`, Requirement 10)

Drives the query projection path above and compares to the dedicated raw-embedding reference (numpy `WQ @ E[128000]`, no RMSNorm) under the Comparison_Tolerance — not the Oracle's `wq` Stage dump. Prints `QUERY-PROJECTION TESTS: all passed` and exits 0 on pass (R15.7); on tolerance failure reports max abs/rel diff and the index and exits non-zero; on load/lookup failure exits non-zero before projecting (R10.4–10.5).

### Makefile rules (Requirement 15)

New rules mirror the M1/M2 pattern (temp-name-then-rename so a failed `cobc` leaves no stale binary; real prerequisites so only changed inputs rebuild):

```make
build/test-weight-loader: cobol/weight-loader.cob cobol/platform.cob \
                          cobol/copy/weight-loader.cpy cobol/copy/architecture.cpy \
                          cobol/copy/canonical-order.cpy tests/cobol/test-weight-loader.cob
	@mkdir -p $(@D); rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-weight-loader.cob \
	        cobol/weight-loader.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-query-projection: cobol/weight-loader.cob cobol/platform.cob cobol/blas.cob \
                             cobol/copy/weight-loader.cpy cobol/copy/architecture.cpy \
                             cobol/copy/canonical-order.cpy tests/cobol/test-query-projection.cob
	@mkdir -p $(@D); rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-query-projection.cob \
	        cobol/weight-loader.cob cobol/platform.cob cobol/blas.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

cobol/copy/canonical-order.cpy: tools/weight_format.py tools/constants.py tools/gen_canonical_cpy.py
	$(PY) -m tools.gen_canonical_cpy > $@
```

- Compiles with `cobc -x -free -fstatic-call` and `-lopenblas`, no C input (R15.1). A `.cpy` change recompiles only the binaries that `COPY` it, because the copybooks are listed as prerequisites; an unchanged source triggers no recompile or relink (R15.2); a second invocation with nothing changed does zero work and reports up to date (R15.3). A `cobc` failure prints diagnostics, runs nothing, leaves no stale binary, and exits non-zero (R15.4).
- `test-m3` runs the Weight_Loader_Test, the Query_Projection_Test, the Oracle's verification mode, and the broken-file refusal test, exiting 0 iff all did (R15.5); it is the checkpoint target that owns the full Forward_Pass and full Oracle verification (R15.10). Per-task test targets use the smallest input (one token, one layer) and stay under a minute (R15.9); they do not invoke full Forward_Pass or verification (R15.10).
- The gate `test` runs `test-m1`, `test-m2`, and `test-m3`, exiting 0 iff all three suites pass, preserving the earlier milestones in the final gate (R15.8).

## Data Models

### Weight_File layout (read-only, mapped; unchanged from M1)

The file COBOL reads is exactly as `docs/weight-format.md` and `tools/weight_format.py` define it: a 512-byte Weight_Header at offset 0, a 146 × 128-byte Tensor_Directory at offset 512, float32 tensor data from `data_offset` 19,200 to `file_size` 4,943,276,800, each tensor at a multiple of 64 bytes, every multi-byte integer little-endian. The COBOL overlays above (`WL-HEADER`, `WL-DIR-ENTRY`) describe these bytes field-for-field at their native offsets; the generated `canonical-order.cpy` and the hand-mirrored `architecture.cpy` describe the expected values.

### Loader working state (persisted between calls, `WEIGHT-LOADER` not `INITIAL`)

```cobol
WORKING-STORAGE SECTION.
01 WL-LOADED-FLAG   PIC X VALUE "N".          *> "Y" after a passing WL-LOAD
01 WL-MAP-PTR       USAGE POINTER.            *> mapping start from PF-MAP-FILE
01 WL-MAP-LEN       BINARY-DOUBLE UNSIGNED.   *> mapped byte length from PF-MAP-FILE
01 WL-CK-A          BINARY-DOUBLE.            *> checksum sum A
01 WL-CK-B          BINARY-DOUBLE.            *> checksum sum B
01 WL-PARSED.                                 *> directory parsed during a passing load
   05 WL-P-ENTRY OCCURS 146 TIMES.
      10 WL-P-NAME        PIC X(64).          *> entry name bytes (incl NUL padding)
      10 WL-P-NDIM        BINARY-LONG.
      10 WL-P-DIM0        BINARY-DOUBLE UNSIGNED.
      10 WL-P-DIM1        BINARY-DOUBLE UNSIGNED.
      10 WL-P-DATA-OFFSET BINARY-DOUBLE UNSIGNED.
```

`WL-PARSED` is a small table (146 × ~100 bytes); it holds only metadata, never tensor data. `WL-TENSOR-PTR` reads it to form `mapping start + data_offset` and to report dims.

### Oracle Intermediate_Dump set

Twenty `.npy` files under `build/oracle-dump/`, one per Stage_Names identifier, float32 and C-contiguous. Shapes for a P-position prompt: the 2048-wide stages (`embeddings`, `attn_norm`, `wq`, `q_rope`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`, `w2`, `ffn_residual`, `final_norm`) are `[P, 2048]`; `wk`/`wv`/`k_rope` are `[P, 512]`; `w1`/`w3`/`swiglu` are `[P, 8192]`; `attn_scores`/`attn_probs` are `[32, P, P]`; `logits` is `[P, 128256]`. File names map one-to-one to stages, so no two dumps collide.

### Raw_Float32_Dump

A headerless file of contiguous little-endian float32 values, the format COBOL writes (one `WRITE` of a `COMP-1 OCCURS n` block) and `compare_dump.py` reads with `np.fromfile(dtype="<f4")`. The query projection dump is 2048 values (8192 bytes); the spot-check dump is the ≥ 200 read values in read order.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

The prework classified the acceptance criteria. The single-defect refusal property (P2) subsumes the per-check refusal criteria (2.x, 3.4, 4.4, 5.4–5.8, 7.1–7.4) under one universal statement; the tensor-read property (P3) consolidates the pointer-address and spot-check-value criteria, since a correct value at `mapping_start + data_offset + 4·index` implies a correct returned pointer. The Hugging Face verification (R13) and the query-projection gate (R10) are expensive single-input examples where input variation is not meaningful and the general row-major-BLAS-vs-numpy property already lives in M2; they are covered as examples in the Testing Strategy, not as properties.

### Property 1: Header_Checksum matches the Python reference

*For all* byte strings of the 19,200-byte covered range, the Header_Checksum computed by the COBOL loader (with bytes 64–71 and 208–239 read as zero, modulus 2,147,483,647, add/compare/subtract only) equals the value `tools.weight_format.header_checksum` computes for the same bytes, as a 64-bit value and in its split low-half (`A`) and high-half (`B`).

**Validates: Requirements 3.1, 3.2**

### Property 2: The loader refuses any single-defect file and names the failing check

*For all* files that differ from a valid Weight_File by exactly one defect targeting one of the 14 Validation_Checks (`magic`…`bounds`) or the `truncated` case, `WL-LOAD` sets the Result_Code to −1, sets the caller-readable failing-check name to that same check (for `truncated`, the first check whose required bytes fall beyond the mapped length), reads no byte at or beyond the mapped length, and makes no tensor pointer available.

**Validates: Requirements 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 3.4, 4.4, 5.4, 5.5, 5.6, 5.7, 5.8, 7.1, 7.2, 7.3, 7.4, 7.5**

### Property 3: Valid tensor reads are bit-exact and dimensions are correct

*For all* canonical tensors and all valid element positions within them, after a successful `WL-LOAD` the float32 value read through the loader's tensor pointer (at `mapping start + data_offset + 4·index`) is bit-for-bit identical to the Weight_Reader's value at the same position, and the dimensions the loader reports equal that tensor's canonical dimensions (a 2-D tensor reports `dim0` rows and `dim1` columns; a 1-D tensor reports `dim0` and 0).

**Validates: Requirements 6.1, 6.3, 6.4, 9.1, 9.2, 9.3, 9.6**

### Property 4: Unknown or pre-load names are rejected

*For all* names that are not present, byte-for-byte case-sensitively, in the Canonical_Order (including the empty name), and *for all* names requested before a successful `WL-LOAD`, `WL-TENSOR-PTR` sets the caller's pointer to NULL, sets both dimension items to 0, and sets the Result_Code to −1.

**Validates: Requirements 6.5, 6.6**

### Property 5: The Comparison_Tool agrees with numpy allclose

*For all* pairs of equal-length float32 arrays and all non-negative relative and absolute tolerances, the Comparison_Tool exits 0 if and only if `numpy.allclose(actual, expected, rtol, atol)` is true, and when it is false the tool reports the true largest absolute difference, the true largest relative difference, and the flat index of the largest absolute difference.

**Validates: Requirements 14.3, 14.4**

### Property 6: The Comparison_Tool refuses malformed inputs without comparing

*For all* inputs where the dump and reference element counts differ, or a path cannot be opened or read or is not a valid `.npy`, or a supplied tolerance is negative or not a parseable non-negative real, the Comparison_Tool exits with a non-zero status and emits no allclose verdict.

**Validates: Requirements 14.2, 14.6, 14.7**

### Property 7: The Broken_File_Generator is deterministic and self-confirming

*For all* of the 15 defect targets, the file the Broken_File_Generator writes is rejected by the Weight_Reader naming exactly that target check (for `truncated`, the first check whose required bytes fall beyond the file length), and *for all* repeated runs from the same valid input the generator produces byte-identical output files with identical names.

**Validates: Requirements 8.2, 8.3, 8.6**

### Property 8: The Oracle is deterministic

*For all* prompt-id sequences of 1 to 2048 positions, two Oracle runs on the same Weight_File contents and the same prompt ids produce bit-identical float32 values for every emitted stage and byte-identical Intermediate_Dump files.

**Validates: Requirements 11.1, 12.4**

## Error Handling

The loader and tools fail closed: on any error they signal failure and leave outputs in a defined state, never a half-valid one.

- **Mapping failure.** If `PF-MAP-FILE` reports failure (missing file, non-regular, zero-byte, map failed), `WL-LOAD` sets `RETURN-CODE` to −1, performs no check, hands out no pointer, and leaves `WORKING-STORAGE` unchanged (R1.3). The loaded flag stays false, so a later `WL-TENSOR-PTR` returns NULL/−1 (R6.6).
- **Validation failure.** The first failing check sets `RETURN-CODE` to −1 and records `WL-DIAG-CHECK`; `header_checksum` also records the stored and computed values, `architecture` the first differing constant, and the directory checks the lowest offending entry index (R3.4, R4.4, R5.4–5.8, R7.2). No later check runs, no pointer is handed out (R7.1, R7.4, R7.5).
- **Truncated file.** Each read is bounded against `WL-MAP-LEN` first, so a file shorter than the bytes a check needs fails that check and no byte at or beyond the mapped length is touched (R7.3, R3.5). The Platform_Wrapper refuses a zero-byte file, so the smallest mappable input is one byte and `magic` then fails on the length guard.
- **Unmap without a load.** `WL-UNMAP` with no active mapping sets −1 and makes no `PF-UNMAP-FILE` call (R1.5), so a stray unmap cannot release an unrelated mapping.
- **Oracle.** A `WeightFormatError` from `open_weights` stops the Oracle before any stage with the rejection reason (R11.6); a dump directory or file that cannot be written stops the dump with the offending path and leaves no partial `.npy` (atomic temp-then-rename, R12.5); an unavailable Reference_Transformer or fixture is reported by name and exits non-zero (R13.6); any logits/argmax/greedy disagreement exits non-zero without altering the fixture or the tolerance (R13.5).
- **Comparison_Tool.** Bad tolerances, unreadable paths, invalid `.npy`, and count mismatches each exit non-zero before any comparison, reporting the specific cause (R14.2, R14.6, R14.7).
- **Broken_File_Generator.** A missing/unreadable/invalid input writes no files, leaves existing `build/` outputs untouched, and exits non-zero naming the unmet precondition (R8.7); a file that does not fail its intended check under the Weight_Reader is a hard error (R8.3).
- **Build.** A `cobc` failure prints diagnostics to stderr, runs no binary, leaves no stale or partial binary (temp-name-then-rename), and exits non-zero (R15.4).

## Testing Strategy

**Dual approach.** Property-based tests cover the universal properties above; example and integration tests cover the fixed, expensive, or single-input cases. Property-based testing fits here because the loader, checksum, comparison tool, and generator are pure or near-pure functions with large, structured input spaces (byte strings, defect targets, tensor indices, array/tolerance pairs); the Oracle-vs-Hugging-Face check and the query-projection gate are single fixed inputs and are examples.

**Library and configuration.** Property tests use `hypothesis` (already pinned in `requirements.lock`), driving the COBOL paths through thin harnesses built like the M2 property harnesses (`build/blas-harness`, `build/platform-harness`): a small COBOL driver per surface (`build/weight-loader-harness` for checksum, tensor reads, and name lookup) that the Python property test invokes with generated inputs and whose raw output the test checks. Each property test runs a minimum of 100 iterations and is tagged with a comment referencing its design property, format **Feature: m3-weight-loader-oracle, Property {number}: {property_text}**. Each property maps to a single property-based test.

**Two profiles** (per `workflow.md`): a fast profile (~50 examples) runs per task via `COBOTRON_PBT` unset/`fast`; the full profile (≥100 examples, plus the documented fixed cases — the two checksum worked examples, all 15 defect targets, the first/last rows of a 2-D tensor) runs at the M3 checkpoint and the final gate. This matches the M2 `COBOTRON_PBT=full` convention.

**Property tests** (one per property):

| Property | Driver | Generates | Oracle |
| --- | --- | --- | --- |
| P1 checksum | `tests/python/test_weight_loader_checksum.py` + harness | random 19,200-byte buffers, 0xff runs, ramps, docs examples | `header_checksum` |
| P2 refusal | `tests/python/test_weight_loader_refuse.py` | one defect per check + `truncated`, offending index/field varied | Weight_Reader confirms the target; loader RC/`WL-DIAG-CHECK` |
| P3 read fidelity | `tests/python/test_weight_loader_read.py` + harness | random (tensor, index) incl index 0, last, first/last row | Weight_Reader value, canonical dims |
| P4 name lookup | `tests/python/test_weight_loader_name.py` + harness | random non-canonical names, empty, wrong-case, one-byte-off | NULL/0/−1 |
| P5 compare agree | `tests/python/test_compare_dump.py` | random arrays + tolerances straddling the band | `np.allclose` and direct diff computation |
| P6 compare reject | `tests/python/test_compare_dump.py` | count mismatches, bad tolerance strings, bad paths | non-zero exit, no verdict |
| P7 generator | `tests/python/test_break_weights.py` | the 15 targets, two runs | Weight_Reader check name; byte-identical files |
| P8 oracle determinism | `tests/python/test_oracle.py` | random short prompt ids, two runs | byte-identical `.npy` per stage |

**Example and integration tests:**

- **Spot-check** (R9): the `build/test-weight-loader` driver reads ≥ 200 fixed-position values through the loader across `tok_embeddings`, `layer.0.attn_norm`, `layer.0.wq`, and `norm` (first row, last row, 1-D element), dumps them, and a Python step compares byte-for-byte to the Weight_Reader. Prints `WEIGHT-LOADER TESTS: all passed` on success.
- **Broken-file refusal** (R7): `build/test-weight-loader` runs `WL-LOAD` against the 15 generated sparse files, asserts RC −1 and the named check, then deletes them.
- **Query-projection gate** (R10): `build/test-query-projection` computes `q = WQ·x` for the first acceptance token (raw embedding row, no RMSNorm) through `BL-GEMV` and `compare_dump.py` checks it against the dedicated raw-embedding reference (numpy `WQ @ E[128000]`, written by the `tools/oracle.py` helper), not the `wq` Stage dump, under `allclose(rtol=1e-4, atol=2048·1e-6)`. Prints `QUERY-PROJECTION TESTS: all passed` on success.
- **Oracle vs Hugging Face** (R13): verification-mode run on the acceptance prompt — the binding discrete gate is argmax equal at all 42 positions and greedy ids equal `answer_ids` stopping at `[128001, 128008, 128009]`; the secondary float check compares the per-layer hidden states (the 17 `output_hidden_states` points) and the final logits, each against its recorded measured-and-margin bound (measured max abs diff × 4), with the earliest failing layer reported first. A checkpoint/gate example, not per-task (R15.10).
- **Dump-set check** (R12): assert exactly 20 `.npy` files with the Stage_Names identifiers, float32 and C-contiguous, under `build/oracle-dump/`.
- **Build no-op** (R15.2–15.3): a second `make test-m3` with nothing changed does zero compile/link steps and reports up to date.

**Speed discipline** (per `workflow.md`, R15.9–15.10): per-task tests use the smallest input that proves the point — the checksum/read/name harnesses need no payload, the refusal test uses kilobyte sparse files, the per-task Oracle checks use one token and one layer. Full Forward_Pass, full Oracle verification, the sha256/payload checks, and the full property profiles are reserved for the M3 checkpoint (`test-m3`) and the final gate (`test`), which also re-runs M1 and M2. Reading big files uses `head`/`grep`, never whole, and command output is reported as the last lines plus the exit code.

## Design Decisions and Rationale

- **Map and overlay, never copy.** A COBOL item cannot hold 4.9 GB, and copying even one 1 GB tensor into `WORKING-STORAGE` would be pointless. The loader maps once through `PF-MAP-FILE` and lays `LINKAGE` records over the bytes, handing out `mapping start + data_offset` pointers. This is the only workable shape and it matches `docs/weight-format.md`. *Trade-off:* pointers are valid only while the mapping lives, so `WL-TENSOR-PTR` requires an active load and `WL-UNMAP` invalidates every handed-out pointer; the design states this (R6.2) rather than reference-counting, which M3 does not need.
- **Checks 1–14 only; skip the payload checksum.** Hashing 4.9 GB in COBOL would exceed an hour (`docs/weight-format.md`). The header checksum plus the structural checks already refuse truncated, mislabeled, mis-shaped, and stray-edited files; the payload checksum is the Python Weight_Reader's job and is verified when the Oracle opens the file.
- **Native usages for little-endian fields; `PIC 9 COMP` banned.** GnuCOBOL stores `PIC 9 COMP`/`BINARY` big-endian, which would byte-swap every header and directory integer. `BINARY-LONG`/`BINARY-DOUBLE UNSIGNED`/`COMP-2` are native-endian and read the file fields directly on x86-64. This single rule prevents the most likely class of loader bug.
- **f64 constants compared bit for bit via `PIC X(8)`.** The Weight_Reader compares the raw 8 bytes; numeric `COMP-2` equality could differ for `-0.0`/NaN edge cases. Overlaying `PIC X(8)` and comparing alphanumerically matches the reference exactly, and a Python check keeps the hex literals honest against `tools.constants`.
- **Canonical table generated, not hand-written.** 146 names, ndims, and dims are the Python layout's to define. Generating `canonical-order.cpy` from `tools/weight_format.py` (with a test that the committed copybook matches a fresh generation) keeps one source of truth and lets exact 64-byte hex literals carry the NUL padding, which a space-padded COBOL `VALUE` literal could not. *Trade-off:* a generated source file in the tree, accepted because the generator and its check are small and the alternative (hand-maintaining 146 entries with embedded NULs) is error-prone.
- **Diagnostics returned in a group, not by naming convention.** `WL-DIAG` carries the failing check, the offending entry index, the first differing constant, and the stored/computed checksum, so the test driver can assert the exact failure the Broken_File_Generator intended, satisfying R7.2 and making the refusal property (P2) checkable rather than just "it returned −1".
- **Broken files are sparse and self-confirmed.** A file hole keeps each defect file at kilobytes, so the 15-file refusal suite costs no real disk; confirming each file against the Weight_Reader before the COBOL test runs means a generator bug surfaces as a generator error, not a false loader pass. The committed `models/` file is never touched, and the files are deleted after the test.
- **Measured-and-margin float bounds and per-layer hidden-state checks, with argmax/greedy as the binding gate.** Instead of a guessed constant, each float bound is the measured Oracle-vs-Reference max abs diff at that comparison point times a safety margin of 4 (rounded up), recorded on the verification task's first run and committed with it; the test fails if a later run exceeds its recorded bound. Comparing the hidden state after every decoder layer (via the Reference's `output_hidden_states=True`) catches a small RoPE or attention error at the earliest layer it appears — reported earliest-first — rather than only when it finally perturbs the logits. The argmax-at-every-position and greedy-ids checks remain the binding gate that certifies the reference; the float bounds are a secondary regression guard. No recorded bound is widened to pass (R13.5).
- **All model math stays in COBOL.** The one matrix product in M3 runs through `BL-GEMV` (OpenBLAS), exactly as the roadmap allows; nothing is delegated to Python or C at inference time. The Oracle is an offline reference only, never called by the runtime.
