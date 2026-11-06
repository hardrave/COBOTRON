# Design Document: M4 Tokenizer and Chat Template

## Overview

M4 turns the acceptance prompt into token ids in pure COBOL and turns ids back into bytes, matching Hugging Face `tokenizers` id-for-id. It reads the converted `models/cobotron/tokenizer.bin` (the M1 artifact, byte layout in `docs/tokenizer-format.md`) and never calls an operating-system symbol except through the M2 Platform_Wrapper. No floating-point math appears, so no BLAS.

**COBOL half (the runtime):**

1. **`cobol/tokenizer-init.cob`** (program-id `TOKENIZER-INIT`, data prefix `TK-`) maps `tokenizer.bin` through `PF-MAP-FILE`, runs the nine Validation_Checks in fixed order before any table is trusted, records the parsed header into the shared state, and exposes `TK-UNLOAD` to release the mapping through `PF-UNMAP-FILE`.
2. **`cobol/tokenizer-encode.cob`** (program-id `TOKENIZER-ENCODE`, prefix `TK-`) decodes UTF-8 input strictly, splits it with the hand-written Pretokenizer scanner that reproduces the seven regex alternatives, and runs byte-level BPE (with the `ignore_merges` whole-piece shortcut) on each pretoken. It emits only Regular_Token ids.
3. **`cobol/tokenizer-decode.cob`** (program-id `TOKENIZER-DECODE`, prefix `TK-`) turns a single id or a list of ids into the exact bytes the file stores for them.
4. **`cobol/tokenizer-chat.cob`** (program-id `TOKENIZER-CHAT`, prefix `TK-`) assembles the Llama 3.2 Instruct prompt as a list of ids, with the date pinned to the Acceptance_Fixture, routing all message text through `TOKENIZER-ENCODE` and taking every special id from the file, and checking the 2048-token Context_Budget before emitting.

Three new copybooks:

- **`cobol/copy/tokenizer.cpy`** — the Result_Code constants, the shared loaded-state record (EXTERNAL), the LINKAGE overlays for the header and every section, and the caller-side argument records (like the M2/M3 `platform.cpy`/`weight-loader.cpy`).
- **`cobol/copy/tokenizer-fixture.cpy`** — generated from `tests/fixtures/tokenizer-cases.json`: the 24 cases' text bytes, lengths, expected ids and a has-special-literal flag, for the COBOL Tokenizer_Test.
- **`cobol/copy/acceptance-ids.cpy`** — generated from `tests/fixtures/acceptance.json`: the acceptance question text and its 42 `prompt_ids`.

**Python half (reference, tooling, parity):**

5. **`tools/tokenizer_format.py`** gains an additive, opt-in layer for the two COBOL-added checks (`sorted_index_order`, `class_tables`) so the M4 tooling can self-confirm their defect files. The seven-check M1 contract — `open_tokenizer`, the `READER_CHECKS` tuple, `_check`, and the M1 "Tokenizer_Reader check order" doc block — is frozen and untouched; the two new checks run only when a caller opts into the new path (see Design Decisions), so the M1 suite stays green by construction.
6. **`tools/break_tokenizer.py`** — the Broken_File_Generator: at least ten defect files under `build/`, one per Validation_Check plus `truncated`, each confirmed by the Tokenizer_Reader before COBOL is tested against it, deleted after the refusal test.
7. The Python parity tests — Parity_Test, Sweep_Test and Alternative_Probe_Test — drive the COBOL encoder through a small file-based CLI and compare to `tokenizers` 0.21.0 loaded from the checkpoint `tokenizer.json`; the acceptance check computes the SHA-256 of that `tokenizer.json` against the fixture (COBOL does no hashing).

**Tests and gate:**

8. **`tests/cobol/test-tokenizer.cob`** → `build/test-tokenizer`, printing `TOKENIZER TESTS: all passed`.
9. **`tests/cobol/tok-cli.cob`** → `build/tok-cli`, the file-based encode/decode/chat/check CLI Python feeds strings to and reads ids back from.
10. **`tests/cobol/tokenizer-harness.cob`** → `build/tokenizer-harness`, exposing UTF-8 decode, class/contraction membership and merge-pair lookup for the property tests.
11. Make rules `test-tokenizer`, `test-m4` (checkpoint), and the gate `test` (M1+M2+M3+M4), with real dependencies so only a changed `.cob` recompiles and nothing reconverts.

The milestone gate (`roadmap.md`): id-for-id parity with `tokenizers` on the fixtures and a random sweep; a byte-exact decode round trip; and the acceptance prompt producing the fixture's 42 ids.

### Research findings that shape the design

Settled in the cited artifacts; load-bearing for the interfaces below.

- **The whole file is mapped once and read through a pointer, never copied.** `tokenizer.bin` is under 8 MB; `PF-MAP-FILE` returns a `USAGE POINTER` to byte 0 and the mapped length, and every section is reached by `SET ADDRESS OF` a `LINKAGE SECTION` record `TO ptr` after `SET ptr UP BY <offset>`. This is exactly the Weight_Loader pattern and the "Reading the file from COBOL" outline of `docs/tokenizer-format.md`. Offsets are held in `BINARY-DOUBLE UNSIGNED` because the header stores them as `u64`.
- **Multi-byte integers are little-endian native usages, never `PIC 9 COMP`/`BINARY`.** `u32` → `BINARY-LONG` (every value in this file is below 2³¹, the largest being code point 0x10FFFF), `u64` → `BINARY-DOUBLE UNSIGNED`, `bytes[n]` → `PIC X(n)`. GnuCOBOL stores `PIC 9 COMP`/`BINARY` big-endian and would byte-swap the field (`docs/tokenizer-format.md` type legend, `foreign-calls.md`).
- **Byte values come from `FUNCTION ORD(ch) - 1`.** `ORD` returns the 1-based collating position; subtracting 1 gives 0…255. The default native collating sequence (never changed in this project) compares `PIC X` bytes as unsigned values, which the Sorted_Index and Merge_Table searches require.
- **Different-length byte strings must not be compared directly.** A COBOL compare of two alphanumerics of different length pads the shorter with spaces (0x20), which would misorder a string against its prefix. The Sorted_Index comparison compares `min(len_a, len_b)` bytes with reference modification `ITEM(1:n)` and, on an equal prefix, compares the two lengths — the shorter sorts first (`docs/tokenizer-format.md`, "Sorted_Index ordering").
- **The BPE merge choice is the Merge_Table rank rule, not a lowest-id shortcut.** A pair is mergeable only when `(left, right)` is found by binary search in the Merge_Table; among mergeable pairs the lowest rank wins, leftmost on a tie, replaced by that entry's `result`. The Sorted_Index is used only for the `ignore_merges` whole-piece lookup, never to choose a merge (`docs/tokenizer-format.md`, "Merge_Table sort key"; Requirement 6.8).
- **The Pretokenizer is a hand-written scanner, no regex engine.** `\p{L}`, `\p{N}`, `\s` and the eight contraction letters are answered by binary search over the file's range tables, CR/LF/space/apostrophe are compared as literal code points, and the seven alternatives are tried left to right taking the first match (`docs/tokenizer-format.md`, "Pretokenizer_Regex"). The verified `\s+(?!\S)` give-back and the alt-5-before-6/7 rule for whitespace runs ending in CR/LF are pinned against the Reference_Tokenizer (Requirement 5.7, 5.8).
- **Special ids never come out of BPE and user text never becomes a special id.** No merge result is a Special_Token id; the chat template inserts special ids itself from the file, and a user typing `<|eot_id|>` is encoded as the Regular_Token ids of its bytes (`docs/tokenizer-format.md`, "Special_Tokens"; Requirement 7).
- **The COBOL-added checks need a Python verifier, added without disturbing the M1 reader.** `open_tokenizer` runs seven checks today; the two defect files for `sorted_index_order` and `class_tables` can only be self-confirmed (Requirement 14.3) if Python can run those checks too. But two M1 tests are coupled to the exact seven-check `READER_CHECKS` tuple: `tests/python/test_format_docs.py` pins the "Tokenizer_Reader check order" doc block to equal `tf.READER_CHECKS` exactly, and `tests/python/test_tokenizer_reader.py` Property 15 builds its corrupted-file coverage from `READER_CHECKS` (`READER_CHECKS[:4]` and `enumerate(READER_CHECKS)`). Growing the tuple in place would break both. So M4 keeps `READER_CHECKS`, `open_tokenizer` and `_check` frozen and adds the two checks as a separate opt-in layer (`COBOL_EXTRA_CHECKS` plus a `verify_cobol_checks` entry point, see Design Decisions); the generator and the M4 Python tests call that additive path, while the COBOL `TOKENIZER-INIT` runs all nine checks in its own fixed order. The baseline M1 suite is currently green (`make test-m1` exits 0), and the M4 task that touches this file must re-run it and confirm `M1 TESTS: all passed` before it is done.

## Architecture

```mermaid
flowchart TB
  subgraph runtime[COBOL runtime - M4]
    INIT[cobol/tokenizer-init.cob<br/>TOKENIZER-INIT<br/>TK-LOAD / TK-UNLOAD]
    ENC[cobol/tokenizer-encode.cob<br/>TOKENIZER-ENCODE<br/>TK-ENCODE]
    DEC[cobol/tokenizer-decode.cob<br/>TOKENIZER-DECODE<br/>TK-DECODE]
    CHAT[cobol/tokenizer-chat.cob<br/>TOKENIZER-CHAT<br/>TK-CHAT]
    CPY[copy/tokenizer.cpy<br/>Result codes, EXTERNAL state,<br/>overlays, caller records]
    INIT -. COPY .-> CPY
    ENC -. COPY .-> CPY
    DEC -. COPY .-> CPY
    CHAT -. COPY .-> CPY
    CHAT -->|TK-ENCODE message text| ENC
  end
  subgraph wrappers[M2 wrapper - the only FFI bridge]
    PF[cobol/platform.cob<br/>PF-MAP-FILE PF-UNMAP-FILE]
  end
  INIT -->|mmap len SIZE 8| PF
  subgraph file[models/cobotron/tokenizer.bin - mapped, read-only]
    HDR[512-byte header]
    SEC[18 sections: id_table, sorted_index,<br/>byte_table, merge_table, special_table,<br/>regex, token_bytes, class_*, contraction_*]
  end
  INIT -. SET ADDRESS OF over mapped bytes .-> file
  ENC -. reads tables through shared pointer .-> file
  DEC -. reads token_bytes .-> file
  subgraph tests[M4 tests and drivers]
    TT[test-tokenizer.cob<br/>round trip + acceptance]
    CLI[tok-cli.cob<br/>encode/decode/chat/check]
    HARN[tokenizer-harness.cob<br/>utf8 / class / merge probes]
  end
  TT --> INIT
  CLI --> INIT
  HARN --> INIT
  subgraph py[Python reference, tooling, parity - M4]
    RDR[(tools/tokenizer_format.py<br/>open_tokenizer: 7 M1 checks frozen<br/>+ verify_cobol_checks: 2 opt-in)]
    BRK[tools/break_tokenizer.py<br/>>=10 defect files]
    PAR[tests/python parity / sweep /<br/>alt-probe / acceptance sha256]
    HF[[tokenizers 0.21.0 from tokenizer.json]]
  end
  BRK --> RDR
  PAR --> HF
  PAR -->|feeds strings, reads ids| CLI
  BRK -->|>=10 files| CLI
  RDR -. same file; 7 frozen + 2 opt-in = 9 .-> file
```

### Files added in M4

```text
cobol/tokenizer-init.cob             Tokenizer_Init   (TOKENIZER-INIT, prefix TK-)
cobol/tokenizer-encode.cob           Tokenizer_Encode (TOKENIZER-ENCODE, prefix TK-)
cobol/tokenizer-decode.cob           Tokenizer_Decode (TOKENIZER-DECODE, prefix TK-)
cobol/tokenizer-chat.cob             Chat_Template    (TOKENIZER-CHAT, prefix TK-)
cobol/copy/tokenizer.cpy             Result codes, EXTERNAL state, overlays, caller records
cobol/copy/tokenizer-fixture.cpy     generated 24 cases (text/len/ids/special flag)
cobol/copy/acceptance-ids.cpy        generated acceptance question + 42 prompt_ids
tools/break_tokenizer.py             Broken_File_Generator: >=10 defect files under build/
tools/gen_tokenizer_fixture_cpy.py   generator for tokenizer-fixture.cpy
tools/gen_acceptance_ids_cpy.py      generator for acceptance-ids.cpy
tests/cobol/test-tokenizer.cob       Tokenizer_Test -> build/test-tokenizer
tests/cobol/tok-cli.cob              encode/decode/chat/check CLI -> build/tok-cli
tests/cobol/tokenizer-harness.cob    property harness -> build/tokenizer-harness
tests/python/test_tokenizer_parity.py        Parity_Test (fixtures)
tests/python/test_tokenizer_sweep.py         Sweep_Test (random, seeded)
tests/python/test_tokenizer_altprobe.py      Alternative_Probe_Test
tests/python/test_tokenizer_roundtrip.py     decode round-trip property
tests/python/test_tokenizer_nospecial.py     no-special-id property
tests/python/test_tokenizer_utf8.py          strict UTF-8 property
tests/python/test_tokenizer_classes.py       class/contraction membership property
tests/python/test_tokenizer_merges.py        merge-pair lookup property
tests/python/test_tokenizer_refuse.py        single-defect refusal property
tests/python/test_break_tokenizer.py         generator determinism / self-confirmation
tests/python/test_acceptance_prompt.py       acceptance ids + tokenizer.json sha256
docs/tokenizer-format.md             new M4 subsection for the 2 COBOL-added checks; M1 check-order block left unchanged
```

The FFI rule holds: only `platform.cob` calls a library symbol; `TOKENIZER-INIT` reaches it by entry name, and the other three programs never touch glibc. The CLI and harness read and write their small input/id files with ordinary COBOL sequential I/O (handled by libcob, not a direct glibc `CALL`), so the FFI audit stays satisfied; only the 8 MB tokenizer file is mapped, and only through `PF-MAP-FILE`.

### Build and process conventions (reused from M1/M2/M3)

- Compile flags are the project's: `COBFLAGS := -x -free -fstatic-call -I cobol/copy`, no C source among the inputs (Requirement 15.1).
- Each test binary prints its success line only when every case passed and exits 0; on any failure it prints one line per failing case, omits the success line, and exits non-zero.
- Every COBOL operation returns its Result_Code in `RETURN-CODE`; a driver does `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN` so no stray value leaks into the exit status (`foreign-calls.md`).
- The shared loaded state lives in an `EXTERNAL` record, so it survives across the separately compiled `TOKENIZER-*` programs in one run unit without being passed on every call (see Components and Interfaces).

## Components and Interfaces

Two calling layers, as in M2/M3. The **caller layer** is COBOL-to-COBOL: a driver `CALL`s an entry name with arguments `BY REFERENCE` and reads the Result_Code from `RETURN-CODE`. The **FFI layer** is the M2 wrapper calling C. Only `TOKENIZER-INIT` reaches the FFI layer, and only through `PF-MAP-FILE`/`PF-UNMAP-FILE`.

COBOL type legend (from `tech.md`, reused from `docs/tokenizer-format.md`):

| COBOL USAGE | C type | Bytes | Used for |
| --- | --- | --- | --- |
| `BINARY-LONG` | `int` | 4, native-endian | `u32` file fields (ids, ranks, counts, code points, flags — all below 2³¹), ids and counts to callers |
| `BINARY-DOUBLE UNSIGNED` | `uint64_t`/`size_t` | 8, native-endian | `u64` fields, section offsets and lengths, mapped length, byte offsets into the mapping |
| `USAGE POINTER` | `void *` | 8 | mapping start, section addresses |
| `PIC X(n)` | `char[n]` | n | magic, token bytes, regex bytes, input/output byte buffers |

A `PIC 9(n) COMP`/`BINARY` field is big-endian in GnuCOBOL and is never laid over a file field.

### Shared state and the EXTERNAL record (`cobol/copy/tokenizer.cpy`)

The four `TOKENIZER-*` programs are separately compiled but run in one process. They share the mapping and the parsed header through a single record declared with the COBOL `EXTERNAL` clause.

**COBOL note (EXTERNAL):** a data item with `EXTERNAL` is one instance of storage shared by every separately compiled program in the run unit that describes it with the same name and layout — the COBOL equivalent of a shared global. `TOKENIZER-INIT` writes it on a successful load; `TOKENIZER-ENCODE`, `TOKENIZER-DECODE` and `TOKENIZER-CHAT` read it. This is how the mapped-state copybook is "passed" between init and the others: it is not passed on each call, it is shared. Each program re-establishes its own `LINKAGE` overlays from the shared pointer with `SET ADDRESS OF` at the top of every entry.

```cobol
01  TK-SHARED EXTERNAL.
    05  TK-LOADED-FLAG      PIC X VALUE "N".        *> "Y" after a passing TK-LOAD
    05  TK-MAP-PTR          USAGE POINTER.          *> mapping start from PF-MAP-FILE
    05  TK-MAP-LEN          BINARY-DOUBLE UNSIGNED. *> mapped byte length
    *> header values copied out once at load (small scalars, not table data):
    05  TK-MERGE-COUNT      BINARY-LONG.
    05  TK-IGNORE-MERGES    BINARY-LONG.
    05  TK-MAX-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.
    05  TK-BOS-ID           BINARY-LONG.
    05  TK-EOS-ID           BINARY-LONG.
    05  TK-START-HEADER-ID  BINARY-LONG.
    05  TK-END-HEADER-ID    BINARY-LONG.
    05  TK-EOT-ID           BINARY-LONG.
    *> section byte offsets from the start of the mapping (u64):
    05  TK-OFF-ID-TABLE     BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-SORTED       BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-BYTE-TABLE   BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-MERGE        BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-SPECIAL      BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-REGEX        BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-CLASS        BINARY-DOUBLE UNSIGNED OCCURS 11.  *> letter..contraction_v
    05  TK-LEN-CLASS        BINARY-DOUBLE UNSIGNED OCCURS 11.
```

Only small scalars and offsets are copied into `TK-SHARED`; no section's data is copied (Requirement 1.2). The 11 class/contraction sections are indexed in their fixed file order (`class_letter`, `class_number`, `class_whitespace`, then `contraction_d/e/l/m/r/s/t/v`).

### Result codes (`cobol/copy/tokenizer.cpy`)

The exact integers, fixed here and placed in the copybook. 0 is success; each error is a distinct small positive integer in the glossary's order.

```cobol
78  TK-OK                  VALUE 0.   *> success
78  TK-ERR-IO              VALUE 1.   *> PF-MAP-FILE failed for the path
78  TK-ERR-FORMAT          VALUE 2.   *> a Validation_Check failed (failing check also reported)
78  TK-ERR-NOT-INIT        VALUE 3.   *> encode/decode/chat (or unload) with no active load
78  TK-ERR-OUTPUT-SMALL    VALUE 4.   *> caller ids/bytes buffer too small for the result
78  TK-ERR-BAD-UTF8        VALUE 5.   *> input not well-formed UTF-8 (offset reported)
78  TK-ERR-BAD-ID          VALUE 6.   *> a decode id outside 0..128255
78  TK-ERR-PIECE-TOO-LONG  VALUE 7.   *> a pretoken exceeds the encoder working-buffer bound
78  TK-ERR-BAD-ARG         VALUE 8.   *> null pointer, negative length, oversized input
78  TK-ERR-BUDGET          VALUE 9.   *> assembled chat prompt exceeds the 2048 Context_Budget
```

(`78` is a COBOL named constant: a compile-time literal with no storage, the natural fit for these codes.) The caller reads the numeric Result_Code from `RETURN-CODE`; the diagnostic group records which named check or offset is at fault.

### Buffer bounds (`cobol/copy/tokenizer.cpy`)

```cobol
78  TK-MAX-INPUT-BYTES   VALUE 1048576.   *> 1 MiB input byte cap (oversized -> TK-ERR-BAD-ARG)
78  TK-MAX-CP            VALUE 1048576.   *> code points per input (<= byte count)
78  TK-PIECE-MAX         VALUE 65536.     *> bytes in one pretoken (over -> TK-ERR-PIECE-TOO-LONG)
78  TK-TOKEN-CAP         VALUE 128.       *> max_token_bytes; TK-TOKEN is PIC X(128)
```

- **`TK-TOKEN PIC X(TK-TOKEN-CAP)`** holds any token's bytes; a successful load asserts the header `max_token_bytes` is ≤ 128 (part of the `entry_counts` check) so the buffer always suffices.
- **The pretoken byte working buffer is `TK-PIECE-MAX`.** A single pretoken longer than 64 KiB (an adversarial unbroken run) returns `TK-ERR-PIECE-TOO-LONG`; real Llama pretokens are far smaller. The BPE working arrays (one id per byte, then shrinking) are sized to this bound.
- **The whole-input buffers are `TK-MAX-INPUT-BYTES`.** Input over 1 MiB returns `TK-ERR-BAD-ARG`. These two bounds are deliberately distinct so both the oversized-input and the too-long-pretoken paths are reachable and testable.
- **The ids output buffer** is caller-sized: the caller passes a capacity; a produced id count beyond it returns `TK-ERR-OUTPUT-SMALL` with the required count reported. Decode's byte output is the same: over capacity returns `TK-ERR-OUTPUT-SMALL` with the required length.

### LINKAGE overlays (little-endian native usages)

Laid over the mapping with `SET ADDRESS OF ... TO ptr` (the base, or the base moved `UP BY` a section offset). Field offsets are exactly those of `docs/tokenizer-format.md`.

```cobol
LINKAGE SECTION.
01  TK-HEADER.
    05  TK-H-MAGIC            PIC X(8).                 *> 0
    05  TK-H-FORMAT-VERSION   BINARY-LONG.              *> 8   u32
    05  TK-H-SECTION-COUNT    BINARY-LONG.              *> 12  u32
    05  TK-H-HEADER-SIZE      BINARY-DOUBLE UNSIGNED.   *> 16  u64
    05  TK-H-FILE-SIZE        BINARY-DOUBLE UNSIGNED.   *> 24  u64
    05  TK-H-MAX-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.   *> 32  u64
    05  TK-H-TOKEN-COUNT      BINARY-LONG.              *> 40  u32
    05  TK-H-REGULAR-COUNT    BINARY-LONG.              *> 44  u32
    05  TK-H-SPECIAL-COUNT    BINARY-LONG.              *> 48  u32
    05  TK-H-MERGE-COUNT      BINARY-LONG.              *> 52  u32
    05  TK-H-IGNORE-MERGES    BINARY-LONG.              *> 56  u32
    05  TK-H-BOS-ID           BINARY-LONG.              *> 60  u32
    05  TK-H-EOS-ID           BINARY-LONG.              *> 64  u32
    05  TK-H-START-HEADER-ID  BINARY-LONG.              *> 68  u32
    05  TK-H-END-HEADER-ID    BINARY-LONG.              *> 72  u32
    05  TK-H-EOT-ID           BINARY-LONG.              *> 76  u32
    05  TK-H-SECTIONS.                                  *> 80: 18 (offset,length) u64 pairs
        10  TK-H-SEC OCCURS 18.
            15  TK-H-SEC-OFFSET  BINARY-DOUBLE UNSIGNED.
            15  TK-H-SEC-LENGTH  BINARY-DOUBLE UNSIGNED.
    05  TK-H-RESERVED         PIC X(144).               *> 368

01  TK-ID-TABLE.
    05  TK-ID-ENTRY OCCURS 128256.
        10  TK-ID-OFFSET      BINARY-DOUBLE UNSIGNED.   *> u64, start of token bytes
        10  TK-ID-LENGTH      BINARY-DOUBLE UNSIGNED.   *> u64, length >= 1

01  TK-SORTED-INDEX.
    05  TK-SORTED-ID          BINARY-LONG OCCURS 128000.

01  TK-BYTE-TABLE.
    05  TK-BYTE-ID            BINARY-LONG OCCURS 256.

01  TK-MERGE-TABLE.
    05  TK-MERGE-ENTRY OCCURS 1 TO 400000 DEPENDING ON TK-MERGE-COUNT.
        10  TK-M-LEFT         BINARY-LONG.
        10  TK-M-RIGHT        BINARY-LONG.
        10  TK-M-RANK         BINARY-LONG.
        10  TK-M-RESULT       BINARY-LONG.

01  TK-SPECIAL-TABLE.
    05  TK-SP-ENTRY OCCURS 256.
        10  TK-SP-ID          BINARY-LONG.
        10  TK-SP-RESERVED    PIC X(4).
        10  TK-SP-OFFSET      BINARY-DOUBLE UNSIGNED.
        10  TK-SP-LENGTH      BINARY-DOUBLE UNSIGNED.

01  TK-TOKEN                  PIC X(128).               *> one token's bytes, use (1:TK-ID-LENGTH)

01  TK-CLASS-SECTION.                                   *> a class_* or contraction_* section
    05  TK-CL-RANGE-COUNT     BINARY-LONG.              *> u32 head
    05  TK-CL-RESERVED        PIC X(4).
    05  TK-CL-RANGE OCCURS 1 TO 1024 DEPENDING ON TK-CL-RANGE-COUNT.
        10  TK-CL-START       BINARY-LONG.              *> u32 code point
        10  TK-CL-END         BINARY-LONG.              *> u32 code point (inclusive)
```

- COBOL `OCCURS` is 1-based: token id *i* is `TK-ID-ENTRY(i + 1)`, byte value *b* is `TK-BYTE-ID(b + 1)`, Sorted_Index position *k* is `TK-SORTED-ID(k + 1)`.
- `TK-MERGE-ENTRY` and `TK-CL-RANGE` use `OCCURS … DEPENDING ON` with an upper bound; these are overlays over mapped bytes, so no storage is allocated — the `DEPENDING ON` item only bounds subscript checking. The merge upper bound 400000 gives headroom over the pinned 280,147.
- To read a token's bytes: `SET ADDRESS OF TK-TOKEN TO TK-MAP-PTR`, `SET ADDRESS OF TK-TOKEN UP BY TK-ID-OFFSET(i+1)`, then use `TK-TOKEN(1:TK-ID-LENGTH(i+1))` only.
- A binary-search midpoint uses `COMPUTE MID = (LO + HI) / 2` into an integer (COBOL truncates without `ROUNDED`).

### `TOKENIZER-INIT` (`cobol/tokenizer-init.cob`, Requirements 1, 2, 3)

Two secondary `ENTRY` points (plus the unused primary). Each `ENTRY "name" USING …` declares a linkable symbol (real only under `-fstatic-call`); its `USING` items are `LINKAGE` records the caller's `BY REFERENCE` arguments overlay. Every `ENTRY` ends with `GOBACK`, and helper paragraphs follow all entries — the ordering that crashed `PF-MAP-FILE` in M2 if violated (`foreign-calls.md`).

Caller-side records (`cobol/copy/tokenizer.cpy`):

```cobol
01  TK-PATH-PTR   USAGE POINTER.           *> in: addr of a NUL-terminated path
01  TK-DIAG.                               *> out: valid when RETURN-CODE = TK-ERR-FORMAT
    05  TK-DIAG-CHECK   PIC X(20).         *>   failing check name, e.g. "sorted_index_order"
    05  TK-DIAG-SECTION PIC X(20).         *>   section at fault (class_tables), else spaces
    05  TK-DIAG-INDEX   BINARY-LONG.       *>   first offending entry/range index, else -1
```

**`TK-LOAD` — Load_Operation.** `CALL "TK-LOAD" USING TK-PATH-PTR TK-DIAG`.

1. If a mapping from a previous `TK-LOAD` is still active, release it first (idempotent re-load).
2. `CALL "PF-MAP-FILE" USING TK-PATH-PTR TK-MAP-PTR TK-MAP-LEN RETURNING …`. If it reports failure, set `RETURN-CODE` to `TK-ERR-IO`, run no check, leave `TK-LOADED-FLAG` "N", return (R1.3). The wrapper already maps the whole file via `SIZE 8` lengths (R1.1).
3. Run the nine Validation_Checks in order (next section). The first failure sets `TK-DIAG-CHECK` (and `TK-DIAG-SECTION`/`TK-DIAG-INDEX` where applicable), sets `RETURN-CODE` to `TK-ERR-FORMAT`, leaves the flag "N", and returns without running any later check (R2.1).
4. On all nine passing, copy the header scalars and the section offsets into `TK-SHARED`, set `TK-LOADED-FLAG` "Y", clear `TK-DIAG`, set `RETURN-CODE` to `TK-OK` (R2.9, R3.5).

All reads are through `SET ADDRESS OF` over the mapping; no section data is copied into `WORKING-STORAGE` (R1.2).

**`TK-UNLOAD` — Unload_Operation.** `CALL "TK-UNLOAD"`. If a mapping is active, `CALL "PF-UNMAP-FILE" USING TK-MAP-PTR TK-MAP-LEN` with the exact pointer and length recorded by `TK-LOAD`, clear the flag, set `RETURN-CODE` to `TK-OK` (R1.4). If none is active, set `RETURN-CODE` to `TK-ERR-NOT-INIT` and make no `PF-UNMAP-FILE` call (R1.5).

**Not-initialised guard.** `TK-ENCODE`, `TK-DECODE` and `TK-CHAT` each check `TK-LOADED-FLAG` first; if not "Y", they set `RETURN-CODE` to `TK-ERR-NOT-INIT`, produce no output, and read no mapping (R1.6).

#### The nine Validation_Checks, in fixed order

The loader stops at the first failure, sets `RETURN-CODE` to `TK-ERR-FORMAT`, records `TK-DIAG-CHECK`, and returns. Before each read it bounds the needed byte range against `TK-MAP-LEN`, so a truncated file fails the first check whose bytes fall past the mapped length and no byte at or beyond `TK-MAP-LEN` is read.

| # | Check | Loader logic (fails ⇒ `TK-DIAG-CHECK` = the name) | Requirement |
| --- | --- | --- | --- |
| 1 | `magic` | `TK-MAP-LEN` ≥ 8 and `TK-H-MAGIC` = `"COBOTTOK"` | R2.2 |
| 2 | `format_version` | `TK-H-FORMAT-VERSION` = 1 | R2.3 |
| 3 | `header_size` | `TK-MAP-LEN` ≥ 512, `TK-H-HEADER-SIZE` = 512 | R2.4 |
| 4 | `file_size` | `TK-H-FILE-SIZE` = `TK-MAP-LEN` | R2.5 |
| 5 | `section_bounds` | every `TK-H-SEC-OFFSET` ≥ 512; every `offset + length` ≤ `file_size`; the last section ends exactly at `file_size`; `TK-DIAG-INDEX` = first failing section | R2.6 |
| 6 | `section_overlap` | the 18 offsets, read in fixed order, are non-decreasing and no section's end exceeds the next section's start (no shared byte); `TK-DIAG-INDEX` = the later section | R2.7 |
| 7 | `entry_counts` | `token_count` = 128256, `regular_count` = 128000, `special_count` = 256, `max_token_bytes` ≤ 128, and each fixed-size section length equals entries × entry size (`id_table` 16·128256, `sorted_index` 4·128000, `byte_table` 1024, `merge_table` 16·`merge_count`, `special_table` 6144) | R2.8 |
| 8 | `sorted_index_order` | for every adjacent Sorted_Index pair, the earlier token's bytes sort strictly before the later's by unsigned byte-wise compare (shorter first on an equal prefix); `TK-DIAG-INDEX` = first out-of-order position | R3.1, R3.2 |
| 9 | `class_tables` | each of the 11 class/contraction sections is present, and within each, every range has `start` ≤ `end` and `start` > previous `end` + 1; `TK-DIAG-SECTION`/`TK-DIAG-INDEX` = the first offending section and range | R3.3, R3.4 |

Checks 1–7 read only the header (check 7 also the section-length fields). Check 8 walks the 128,000 Sorted_Index entries, fetching each token's bytes through the id table and comparing adjacent pairs with the `min`-length rule. Check 9 walks the 11 sections' ranges. On all nine passing, the Sorted_Index, Byte_Table, class and contraction tables are available for lookups (R3.5).

**Byte-string comparison (checks 8 and the `ignore_merges` lookup).** Compare `TK-TOKEN-A(1:na)` with `TK-TOKEN-B(1:nb)` over `n = min(na, nb)` bytes via reference modification; on an equal prefix the shorter length sorts first. Never compare two different-length `PIC X` items directly — COBOL space-pads the shorter and would misorder a string against its prefix (`docs/tokenizer-format.md`).

### `TOKENIZER-ENCODE` (`cobol/tokenizer-encode.cob`, Requirements 4, 5, 6, 7)

Caller-side records:

```cobol
01  TK-ENC-IN       PIC X(1048576).        *> in: input bytes (TK-MAX-INPUT-BYTES)
01  TK-ENC-IN-LEN   BINARY-LONG.           *> in: input byte count (>= 0)
01  TK-ENC-IDS      BINARY-LONG OCCURS 2048. *> out: produced ids (caller buffer)
01  TK-ENC-CAP      BINARY-LONG.           *> in: capacity of TK-ENC-IDS
01  TK-ENC-COUNT    BINARY-LONG.           *> out: number of ids produced (or required, if small)
01  TK-ENC-DIAG.
    05  TK-ENC-OFFSET BINARY-LONG.         *> out: byte offset of a bad-UTF8 sequence, else -1
```

`CALL "TOKENIZER-ENCODE" … ` via entry `TK-ENCODE USING TK-ENC-IN TK-ENC-IN-LEN TK-ENC-IDS TK-ENC-CAP TK-ENC-COUNT TK-ENC-DIAG`.

1. Guard: not loaded → `TK-ERR-NOT-INIT`; `TK-ENC-IN-LEN` < 0 or > `TK-MAX-INPUT-BYTES` → `TK-ERR-BAD-ARG` (R1.6).
2. **UTF8_Decode (Requirement 4).** Walk the input bytes left to right, decoding each code point by the strict rules: reject an overlong encoding, a code point in U+D800…U+DFFF, a code point above U+10FFFF, and a truncated or ill-formed continuation. On any failure set `TK-ERR-BAD-UTF8`, set `TK-ENC-OFFSET` to the offending byte offset, produce no ids (R4.2–4.4). On success the code points are in a working array in input order, each decoded exactly once (R4.1, R4.5).
3. **Pretokenize (Requirement 5).** Walk the code-point array; at each position `TK-NEXT-PRETOKEN` returns the end of the next pretoken by trying the seven alternatives in order (below). Each pretoken is a contiguous code-point slice; every input code point lands in exactly one pretoken (R5.1, R5.10).
4. **BPE each pretoken (Requirement 6).** Convert the slice back to its UTF-8 bytes into the pretoken byte buffer (over `TK-PIECE-MAX` → `TK-ERR-PIECE-TOO-LONG`), then run `TK-BPE-PIECE` (below), appending its ids.
5. If the running id count exceeds `TK-ENC-CAP`, finish counting and return `TK-ERR-OUTPUT-SMALL` with `TK-ENC-COUNT` = the required count (R: output buffer). Otherwise set `TK-ENC-COUNT` and `RETURN-CODE` = `TK-OK` (R6.7). Every emitted id is a Regular_Token id 0…127999 (R7.1); a special-token literal in the input is encoded as its byte ids like any other text (R7.2, R7.3).

#### Class and contraction membership

`TK-IS-LETTER(cp)`, `TK-IS-NUMBER(cp)`, `TK-IS-SPACE(cp)` binary-search the matching class section for the last range whose `start` ≤ cp; the code point is a member when that range exists and cp ≤ its `end` (R5.2). `\S` and the negated bracket classes are the complements. `TK-IN-CONTR(letter, cp)` does the same over the relevant `contraction_*` section, so case folding (including U+017F for `s`) matches the reference engine (R5.3). CR (U+000D), LF (U+000A), space (U+0020) and apostrophe (U+0027) are compared as literal code-point values.

#### `TK-NEXT-PRETOKEN` — the seven alternatives, in order

Given start position `p`, try each alternative; the first that matches ≥ 1 code point sets the pretoken end. The order is fixed 1→7 (R5.1):

1. **`(?i:'s|'t|'re|'ve|'m|'ll|'d)`** — code point `p` is apostrophe (U+0027) and the following code point(s) form one contraction. Classify the code point at `p+1` by its contraction set and match the corresponding form, requiring the second letter for `'re`/`'ve` (an `e` member after `r`/`v`) and `'ll` (an `l` member after `l`). Matches 2 or 3 code points; if the apostrophe is not followed by a valid contraction, the alternative fails (R5.3).
2. **`[^\r\n\p{L}\p{N}]?\p{L}+`** — an optional single leading code point that is not CR, not LF, not a letter and not a number, then one or more letters consumed maximally. Requires at least one letter (R5.4).
3. **`\p{N}{1,3}`** — one, two or three number code points; never a fourth even if more numbers follow (R5.5).
4. **` ?[^\s\p{L}\p{N}]+[\r\n]*`** — an optional single space (U+0020), then one or more code points that are not whitespace, letter or number, then zero or more CR/LF code points (R5.6).
5. **`\s*[\r\n]+`** — zero or more whitespace code points ending in one or more CR/LF. Tried before alternatives 6 and 7: whenever a whitespace run ends in CR or LF, this alternative takes it, so `"a  \n  b"` → `["a", "  \n", " ", " b"]` and `"hello\r\nworld"` → `["hello", "\r\n", "world"]` (R5.7).
6. **`\s+(?!\S)`** — a maximal whitespace run, except that when a non-whitespace code point follows the run, the last whitespace code point is given back (left unconsumed) to attach to the next pretoken; at end of input the whole run is consumed. Verified against the Reference_Tokenizer: `"   a"` → `["  ", " a"]`, `"a   b"` → `["a", "  ", " b"]`, `"a   "` → `["a", "   "]`, `"word    "` → `["word", "    "]` (R5.8).
7. **`\s+`** — the remaining whitespace run, taken only when 1–6 did not match at a whitespace position (R5.9).

Because every non-empty input matches at least one alternative at every position and no alternative consumes zero code points once chosen, the scanner drops no input (R5.10).

#### `TK-BPE-PIECE` — byte-level BPE on one pretoken (Requirement 6)

1. **`ignore_merges` shortcut.** If `TK-IGNORE-MERGES` = 1, binary-search the Sorted_Index for the whole pretoken byte string (the `min`-length comparison above). If a Regular_Token has exactly those bytes, emit that one id and return — no merge step (R6.1).
2. Otherwise start one token per byte, each id from `TK-BYTE-ID(byte + 1)` (R6.2).
3. **Choose the next merge.** For each adjacent pair `(left, right)`, binary-search the Merge_Table by `(left, right)` — compare `left` first, `right` only when lefts are equal — returning rank and result when present, absence otherwise (R6.5). Among present pairs, pick the lowest rank, leftmost on a tie; replace that pair with its `result` id (R6.3).
4. Repeat step 3 until no adjacent pair is present in the Merge_Table, then emit the remaining ids in order (R6.4). The Sorted_Index is never consulted to choose a merge (R6.6, R6.8).

### `TOKENIZER-DECODE` (`cobol/tokenizer-decode.cob`, Requirement 8)

Caller-side records:

```cobol
01  TK-DEC-IDS     BINARY-LONG OCCURS 2048. *> in: ids to decode (a single id is count 1)
01  TK-DEC-COUNT   BINARY-LONG.             *> in: number of ids
01  TK-DEC-OUT     PIC X(65536).            *> out: decoded bytes
01  TK-DEC-CAP     BINARY-LONG.             *> in: capacity of TK-DEC-OUT
01  TK-DEC-LEN     BINARY-LONG.             *> out: decoded byte count (or required, if small)
01  TK-DEC-DIAG.
    05  TK-DEC-BAD-ID BINARY-LONG.          *> out: first out-of-range id, else -1
```

Entry `TK-DECODE USING TK-DEC-IDS TK-DEC-COUNT TK-DEC-OUT TK-DEC-CAP TK-DEC-LEN TK-DEC-DIAG`.

**Decision: a single entry handles both the single-id and the list case** — a single id is a list of count 1 (R8.1, R8.2). Logic: guard not-loaded (`TK-ERR-NOT-INIT`). For each id in order: if outside 0…128255, set `TK-ERR-BAD-ID`, `TK-DEC-BAD-ID` = that id, produce no output (R8.3). Otherwise append that id's Token_Bytes read through the id table (`TK-TOKEN(1:TK-ID-LENGTH)`), with no separator (R8.2). A Special_Token id (128000…128255) yields its literal UTF-8 text exactly as stored (R8.5). If the running length exceeds `TK-DEC-CAP`, finish counting and return `TK-ERR-OUTPUT-SMALL` with `TK-DEC-LEN` = required length. Otherwise set `TK-DEC-LEN`, `RETURN-CODE` = `TK-OK`. Decoding the ids that `TOKENIZER-ENCODE` produced for a well-formed input without a special literal reproduces that input byte for byte (R8.4), because every byte entered BPE as a single-byte token and each token's bytes are the file's stored bytes.

### `TOKENIZER-CHAT` (`cobol/tokenizer-chat.cob`, Requirements 9, 10)

Caller-side records:

```cobol
01  TK-CHAT-Q      PIC X(1048576).          *> in: user question bytes
01  TK-CHAT-Q-LEN  BINARY-LONG.             *> in: question byte count
01  TK-CHAT-IDS    BINARY-LONG OCCURS 2048. *> out: assembled prompt ids
01  TK-CHAT-CAP    BINARY-LONG.             *> in: capacity of TK-CHAT-IDS
01  TK-CHAT-COUNT  BINARY-LONG.             *> out: prompt id count (or required count)
01  TK-CHAT-DIAG.
    05  TK-CHAT-REQUIRED BINARY-LONG.       *> out: required count on TK-ERR-BUDGET/OUTPUT-SMALL
    05  TK-CHAT-BUDGET   BINARY-LONG.       *> out: the Context_Budget (2048)
```

Entry `TK-CHAT USING TK-CHAT-Q TK-CHAT-Q-LEN TK-CHAT-IDS TK-CHAT-CAP TK-CHAT-COUNT TK-CHAT-DIAG`.

The template assembles the Llama 3.2 Instruct prompt into a working id list, inserting special ids directly from the file and routing every text segment through `TOKENIZER-ENCODE` (R9.1, R9.4, R9.5). The fixed text segments it holds, in order:

1. `TK-BOS-ID` (`<|begin_of_text|>`, from the file).
2. `TK-START-HEADER-ID`, encode(`"system"`), `TK-END-HEADER-ID`, encode(`"\n\nCutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024\n\n"`), `TK-EOT-ID`.
3. `TK-START-HEADER-ID`, encode(`"user"`), `TK-END-HEADER-ID`, encode(`"\n\n"` + the question bytes), `TK-EOT-ID`.
4. `TK-START-HEADER-ID`, encode(`"assistant"`), `TK-END-HEADER-ID`, encode(`"\n\n"`).

The knowledge cutoff `"December 2023"` and today's date `"26 Jul 2024"` are pinned string literals, taken from the Acceptance_Fixture; the host clock is never read (R9.2). The question text is routed through `TOKENIZER-ENCODE`, so a special-token literal in the question becomes Regular_Token ids, never a special id (R9.4).

**Budget then output-size (Requirement 10).** After assembling, count the total ids. If the count exceeds 2048, set `TK-ERR-BUDGET`, `TK-CHAT-REQUIRED` = the count, `TK-CHAT-BUDGET` = 2048, return no ids (R10.1, R10.2). Otherwise, if the count exceeds `TK-CHAT-CAP`, return `TK-ERR-OUTPUT-SMALL` with the required count; else copy the ids to `TK-CHAT-IDS`, set `TK-CHAT-COUNT`, `RETURN-CODE` = `TK-OK` (R10.3). For the question `"What is the capital of Poland?"` the assembled ids equal the fixture's 42 `prompt_ids` id for id (R9.3, verified by the Tokenizer_Test and the acceptance check).

**Why this reproduces the 42 ids.** The segment boundaries place `<|begin_of_text|>` (128000), the three `<|start_header_id|>`/`<|end_header_id|>` (128006/128007) header blocks, two `<|eot_id|>` (128009), and the role words `system`/`user`/`assistant` and newline/body text each encoded by BPE. Encoding `"\n\n"` gives id 271, `"system"` gives 9125, `"user"` 882, `"assistant"` 78191, and the system body and the question encode to the fixture's interior ids — the whole assembled list is the fixture's `prompt_ids`.

### The parity CLI (`tests/cobol/tok-cli.cob` → `build/tok-cli`)

Python needs to feed the COBOL encoder strings and read ids back. **Decision: a file-based CLI**, so arbitrary bytes (multi-byte UTF-8, embedded NULs, newlines) survive without shell or argv limits, and no new glibc call is needed — the tokenizer file is mapped through `PF-MAP-FILE`, while the small input/id files use ordinary COBOL sequential I/O. Argument shape (paths in argv):

- `tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>` — read `<in-bytes>` as raw bytes into the input buffer, `TK-ENCODE`, write the ids to `<out-ids>` as little-endian `int32` (one `BINARY-LONG` per id, which Python reads with `np.fromfile(dtype="<i4")`). On an encode error, write no ids and exit non-zero, printing `ERR <code-name> <offset>` to stderr.
- `tok-cli decode <tokenizer.bin> <in-ids> <out-bytes>` — read `int32` ids from `<in-ids>`, `TK-DECODE`, write the raw decoded bytes to `<out-bytes>`.
- `tok-cli chat <tokenizer.bin> <in-question> <out-ids>` — read the question bytes, `TK-CHAT`, write the 42-style id list as `int32`.
- `tok-cli check <tokenizer.bin>` — `TK-LOAD` only, print `OK` or `FORMAT <check>` / `IO` to stdout, exit 0 on load success and non-zero otherwise. The refusal test uses this against each broken file.

An empty input file is a valid encode input (length 0 → no ids). The CLI `TK-LOAD`s at start and `TK-UNLOAD`s before exit, and sets `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN`.

### The property harness (`tests/cobol/tokenizer-harness.cob` → `build/tokenizer-harness`)

A thin driver, built like the M2/M3 harnesses, that exposes the internal lookups for the property tests. It reads probe requests from an input file and writes results to an output file:

- `membership` — for each code point, the four-bit result of `TK-IS-LETTER` / `TK-IS-NUMBER` / `TK-IS-SPACE` and the eight contraction memberships, for the class-table property (P5).
- `merge` — for each `(left, right)` pair, the rank and result from the Merge_Table binary search, or an absent marker, for the merge-lookup property (P6).
- `utf8` — for each byte string, `TK-OK` or `TK-ERR-BAD-UTF8` with the offset, plus the decoded code points on success, for the strict-UTF-8 property (P4).

### Tokenizer_Test (`tests/cobol/test-tokenizer.cob` → `build/test-tokenizer`, Requirements 12, 13, 15)

Same pass/fail discipline as the M2/M3 drivers: silence on a passing case, a diagnostic line on a failing one, the success line and `STOP RUN` with `MOVE 0 TO RETURN-CODE` only if nothing failed. It `TK-LOAD`s the committed `tokenizer.bin` once and uses the generated fixture copybooks (no JSON parsing in COBOL).

- **Encode + round trip (Requirement 12).** For each of the 24 `tokenizer-fixture.cpy` cases: encode the case text and check the ids equal the fixture ids; for cases without a special-token literal, decode those ids and check the bytes equal the text byte for byte (R12.1); decode the fixture's expected ids directly and check they equal the text bytes (R12.2). On any mismatch, report the case, expected and actual in hex, and fail (R12.3).
- **Acceptance prompt (Requirement 13).** Run `TK-CHAT` on the `acceptance-ids.cpy` question `"What is the capital of Poland?"` and compare to the 42 `prompt_ids`; on the first differing position report expected and produced id and fail (R13.1–13.3). The COBOL driver does no hashing (R13.4 is the Python acceptance test's job).
- Prints `TOKENIZER TESTS: all passed` and exits 0 on success (R15.6).

Loading the real file (the 128,000-entry `sorted_index_order` walk) plus 24 short encodes and one chat assembly runs in a few seconds, well under the per-task minute (R15.7).

### Broken_File_Generator (`tools/break_tokenizer.py`, Requirement 14)

Derives at least ten defect files from a valid Tokenizer_File (the committed `models/cobotron/tokenizer.bin` by default), each differing by exactly one defect, each confirmed by the Tokenizer_Reader to fail its intended check before COBOL is tested against it.

- **Input precondition.** The generator opens the input with `open_tokenizer` (the seven frozen M1 checks) and then runs `verify_cobol_checks` (the two opt-in checks) on the parsed data. If the input is absent, unreadable, or fails any of those nine checks, write no files, leave existing `build/` outputs unchanged, and exit non-zero naming the unmet precondition.
- **One defect per check (R14.1, R14.2).** Nine defect files, one per check `magic`…`class_tables`, plus a `truncated` file cut below the 512-byte header — ten files. Each defect violates its target check's precondition while leaving every earlier check in the fixed order satisfiable. Examples: `magic` flips a magic byte; `format_version` sets it to 2; `header_size` sets the field to 256; `file_size` sets the field ≠ actual; `section_bounds` points the last section past `file_size`; `section_overlap` makes two section ranges share a byte; `entry_counts` sets `regular_count` to 127999; `sorted_index_order` swaps two adjacent Sorted_Index entries so one pair is out of order; `class_tables` makes one `class_letter` range `start` exceed its `end`.
- **Output location (R14.5).** Each file is written under `build/` (default `build/broken-tok/`); the committed `models/` file is never modified or overwritten. The tokenizer file is under 8 MB, so a full copy per defect is cheap (tens of MB total), and the refusal test deletes them afterward.
- **Self-confirmation (R14.3).** After writing each file, the generator checks it through the additive path: `open_tokenizer` for a defect targeting one of the seven frozen checks, or `verify_cobol_checks` for a `sorted_index_order`/`class_tables` defect, and asserts the raised `TokenizerFormatError.check` equals the intended check name (for `truncated`, the first check whose bytes fall past the file length). Both raise the same `TokenizerFormatError` type, now accepting the two new check names. A file that does not fail as intended is a hard error.
- **Determinism (R14.6).** No randomness; two runs from the same input produce byte-identical files.

### Makefile rules (Requirement 15)

New rules mirror the M1/M2/M3 pattern — temp-name-then-rename so a failed `cobc` leaves no stale binary, real prerequisites so only changed inputs rebuild:

```make
TOK_SOURCES := cobol/tokenizer-init.cob cobol/tokenizer-encode.cob \
               cobol/tokenizer-decode.cob cobol/tokenizer-chat.cob cobol/platform.cob
TOK_COPY    := cobol/copy/tokenizer.cpy

cobol/copy/tokenizer-fixture.cpy: tests/fixtures/tokenizer-cases.json tools/gen_tokenizer_fixture_cpy.py
	$(PY) -m tools.gen_tokenizer_fixture_cpy > $@
cobol/copy/acceptance-ids.cpy: tests/fixtures/acceptance.json tools/gen_acceptance_ids_cpy.py
	$(PY) -m tools.gen_acceptance_ids_cpy > $@

build/test-tokenizer: $(TOK_SOURCES) $(TOK_COPY) \
                      cobol/copy/tokenizer-fixture.cpy cobol/copy/acceptance-ids.cpy \
                      tests/cobol/test-tokenizer.cob
	@mkdir -p $(@D); rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-tokenizer.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/tok-cli: $(TOK_SOURCES) $(TOK_COPY) tests/cobol/tok-cli.cob
	@mkdir -p $(@D); rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tok-cli.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/tokenizer-harness: $(TOK_SOURCES) $(TOK_COPY) tests/cobol/tokenizer-harness.cob
	@mkdir -p $(@D); rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tokenizer-harness.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@
```

- Compiles with `cobc -x -free -fstatic-call -I cobol/copy`, no C input (R15.1). A `.cpy` change recompiles only the binaries that `COPY` it; an unchanged source triggers no recompile or relink (R15.2); a second invocation with nothing changed does zero work and reports up to date (R15.3). A `cobc` failure prints diagnostics, runs nothing, leaves no stale binary, exits non-zero (R15.4).
- `test-tokenizer` builds and runs `build/test-tokenizer` plus the fast profile of the per-task property tests (R15.7); it is the per-task gate, under a minute, and does not run the full sweep or acceptance.
- `test-m4` is the checkpoint: it builds `build/test-tokenizer`, `build/tok-cli`, `build/tokenizer-harness`, then runs the Tokenizer_Test, the full-profile Parity_Test, Sweep_Test, Alternative_Probe_Test, the broken-file refusal test, and the Python acceptance test (tokenizer.json SHA-256 + 42 ids), exiting 0 iff all did (R15.5, R15.8 scope for M4).
- The gate `test` runs `test-m1`, `test-m2`, `test-m3`, and `test-m4`, exiting 0 iff all four suites pass (R15.8).

## Data Models

### Tokenizer_File layout (read-only, mapped; unchanged from M1)

Exactly as `docs/tokenizer-format.md` defines: a 512-byte header at offset 0, then 18 sections in the fixed order, each starting at the next multiple of 64 after the previous one ends, the file ending exactly at the last section, every multi-byte integer little-endian. The COBOL overlays above (`TK-HEADER`, `TK-ID-TABLE`, `TK-SORTED-INDEX`, `TK-BYTE-TABLE`, `TK-MERGE-TABLE`, `TK-SPECIAL-TABLE`, `TK-CLASS-SECTION`) describe these bytes field-for-field at their native offsets; no COBOL item holds a copy of a section.

### Shared loaded state (`TK-SHARED`, EXTERNAL)

The record above: a loaded flag, the mapping pointer and length, the header scalars the encoder/decoder/chat need (`merge_count`, `ignore_merges`, `max_token_bytes`, the five special ids) and the 18 section offsets (with the 11 class/contraction lengths). Written once by `TK-LOAD`, read by the other programs, released by `TK-UNLOAD`. It carries only metadata — never token, merge or class data, which stay in the mapping.

### Generated fixture copybooks

- `cobol/copy/tokenizer-fixture.cpy`: 24 entries, each the case text as a `PIC X` hex literal with its byte length, the expected id count and ids, and a has-special-literal flag; emitted as `VALUE` groups plus a `REDEFINES` as an `OCCURS 24` table, the M3 generated-copybook idiom. A Python test asserts the committed copybook matches a fresh generation from `tokenizer-cases.json`.
- `cobol/copy/acceptance-ids.cpy`: the acceptance question text, its byte length, and the 42 `prompt_ids`, generated from `acceptance.json`, with the same committed-matches-generated test.

### Id-stream file (CLI and harness I/O)

A headerless file of contiguous little-endian `int32` values: the ids `tok-cli` writes for `encode`/`chat` and reads for `decode`, which Python reads and writes with `np.fromfile`/`ndarray.tofile(dtype="<i4")`. The byte files are raw bytes with no framing.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

The prework classified every acceptance criterion. The encoder-parity property (P1) subsumes the pretokenizer alternatives (R5.1, R5.4–5.10) and the BPE rules (R6.1–6.4, R6.6–6.8) and the fixture/sweep parity (R11.1–11.3): a wrong boundary, a wrong merge choice, a wrong `ignore_merges` result or a dropped code point all surface as unequal ids against the reference. The class-membership (P5), merge-lookup (P6), strict-UTF-8 (P4), round-trip (P2) and no-special-id (P3) properties isolate the pieces a bare id-divergence would not localise. The single-defect refusal property (P7) subsumes every per-check refusal criterion under one statement; the generator property (P8) is the generator's own guarantee. The acceptance prompt, budget threshold, unload/not-init guards, the SHA-256 check and the build criteria are single-input examples, edges or smoke checks, covered in the Testing Strategy.

### Property 1: The COBOL encoder matches the Reference_Tokenizer

*For all* input strings — the 24 fixture cases and at least three hundred seeded random strings spanning ASCII, multi-byte UTF-8, whitespace, digit runs, Polish diacritics and emoji — the ids produced by `TOKENIZER-ENCODE` equal, id for id and in order, the ids the Reference_Tokenizer (`tokenizers` 0.21.0 from the checkpoint `tokenizer.json`) produces for the same string, and when they differ the test reports the input, the expected ids and the COBOL ids without adjusting the expected ids.

**Validates: Requirements 5.1, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 6.1, 6.2, 6.3, 6.4, 6.6, 6.7, 6.8, 7.2, 7.3, 11.1, 11.2, 11.3, 11.6, 11.7**

### Property 2: Decode is the left inverse of encode, byte for byte

*For all* well-formed UTF-8 strings that contain no Special_Token literal, decoding the ids `TOKENIZER-ENCODE` produced for that string yields bytes identical to the original input, and *for all* id lists (single id or many) the decoded output is the concatenation of each id's stored Token_Bytes in order with no separator.

**Validates: Requirements 8.1, 8.2, 8.4, 12.1**

### Property 3: Encoding text never emits a Special_Token id

*For all* input strings, including strings that contain Special_Token literals such as `<|eot_id|>` or `<|begin_of_text|>`, every id `TOKENIZER-ENCODE` emits lies in the Regular_Token range 0 to 127,999 and none lies in the Special_Token range 128,000 to 128,255.

**Validates: Requirements 7.1, 7.2, 7.3**

### Property 4: UTF-8 decoding is strict and reports the offending offset

*For all* sequences of Unicode scalar values, their minimal UTF-8 encoding is accepted and decoded by `TOKENIZER-ENCODE` to exactly those code points in order; and *for all* byte strings that are overlong, contain a surrogate (U+D800–U+DFFF) or a code point above U+10FFFF, or are truncated or carry an out-of-range continuation byte, `TOKENIZER-ENCODE` sets `TK-ERR-BAD-UTF8`, produces no ids, and reports the byte offset of the offending sequence.

**Validates: Requirements 4.1, 4.2, 4.3, 4.4, 4.5**

### Property 5: Class and contraction membership equals the file tables

*For all* Unicode scalar values c, the COBOL binary-search membership of c in `class_letter`, `class_number`, `class_whitespace` and each of the eight `contraction_*` tables equals membership computed by a direct linear scan of that section's ranges in the file (so case folding, including U+017F for `s`, matches the reference tables).

**Validates: Requirements 5.2, 5.3**

### Property 6: The Merge_Table binary search equals a linear scan

*For all* pairs of Regular_Token ids `(left, right)`, the rank and result the COBOL Merge_Table binary search returns (comparing `left` first and `right` only when the lefts are equal), or its absent verdict, equal the rank and result a linear scan of the Merge_Table returns for the same pair.

**Validates: Requirements 6.3, 6.5**

### Property 7: The loader refuses any single-defect file and names the failing check

*For all* files that differ from a valid Tokenizer_File by exactly one defect targeting one of the nine Validation_Checks (`magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`, `sorted_index_order`, `class_tables`) or the `truncated` case, `TK-LOAD` sets the Result_Code to `TK-ERR-FORMAT`, names that same check as the first failure in the fixed order (for `truncated`, the first check whose required bytes fall beyond the mapped length), reads no byte at or beyond the mapped length, leaves the tokenizer not loaded, and a following encode returns `TK-ERR-NOT-INIT`.

**Validates: Requirements 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 3.1, 3.2, 3.3, 3.4, 14.2, 14.4**

### Property 8: The Broken_File_Generator is deterministic and self-confirming

*For all* of the ten defect targets, the file the Broken_File_Generator writes is rejected by the Tokenizer_Reader naming exactly that target check (for `truncated`, the first check whose required bytes fall beyond the file length), and *for all* repeated runs from the same valid input the generator produces byte-identical output files with identical names.

**Validates: Requirements 14.1, 14.3, 14.6**

## Error Handling

The programs and tools fail closed: on any error they signal failure and leave outputs in a defined state, never a half-valid one.

- **Mapping failure.** If `PF-MAP-FILE` reports failure (missing file, non-regular, zero-byte, map failed), `TK-LOAD` sets `RETURN-CODE` to `TK-ERR-IO`, runs no check, leaves `TK-LOADED-FLAG` "N" and `TK-SHARED` otherwise unchanged (R1.3). A later encode/decode/chat then returns `TK-ERR-NOT-INIT` (R1.6).
- **Validation failure.** The first failing check sets `RETURN-CODE` to `TK-ERR-FORMAT` and records `TK-DIAG-CHECK`; `sorted_index_order` also records the first out-of-order index, `class_tables` the offending section and range index. No later check runs and the state stays not loaded (R2.1, R3.2, R3.4, R14.4).
- **Truncated file.** Each read is bounded against `TK-MAP-LEN` first, so a file shorter than a check's bytes fails that check and no byte at or beyond the mapped length is touched; the Platform_Wrapper refuses a zero-byte file, so the smallest mappable input is one byte and `magic` then fails on the length guard.
- **Unload without a load.** `TK-UNLOAD` with no active mapping sets `TK-ERR-NOT-INIT` and makes no `PF-UNMAP-FILE` call (R1.5), so a stray unmap cannot release an unrelated mapping.
- **Encode errors.** Oversized or negative input length → `TK-ERR-BAD-ARG`; malformed UTF-8 → `TK-ERR-BAD-UTF8` with the byte offset and no ids (R4.2–4.4); a pretoken over `TK-PIECE-MAX` → `TK-ERR-PIECE-TOO-LONG`; an ids buffer smaller than the produced count → `TK-ERR-OUTPUT-SMALL` with the required count. Every error path produces no partial id list the caller could mistake for a result.
- **Decode errors.** An id outside 0…128255 → `TK-ERR-BAD-ID` with the offending id and no output (R8.3); a bytes buffer smaller than the decoded length → `TK-ERR-OUTPUT-SMALL` with the required length.
- **Chat errors.** An assembled prompt over 2048 → `TK-ERR-BUDGET` with the required count and the budget, no ids (R10.2); over the caller capacity but within budget → `TK-ERR-OUTPUT-SMALL` with the required count.
- **Broken_File_Generator.** A missing/unreadable/invalid input writes no files, leaves existing `build/` outputs untouched, and exits non-zero naming the unmet precondition; a file that does not fail its intended check under the reader is a hard error (R14.3).
- **Build.** A `cobc` failure prints diagnostics to stderr, runs no binary, leaves no stale or partial binary (temp-name-then-rename), and exits non-zero (R15.4).

## Testing Strategy

**Dual approach.** Property-based tests cover the universal properties above; example and integration tests cover the fixed, single-input and build cases. PBT fits here because the encoder, decoder, UTF-8 decoder, class/merge searches, loader and generator are pure or near-pure functions over large, structured input spaces (byte strings, code points, id pairs, defect targets). The acceptance prompt, the budget threshold, the unload/not-init guards and the SHA-256 check are single fixed inputs and are examples.

**Library and configuration.** Property tests use `hypothesis` (pinned in `requirements.lock`), driving the COBOL paths through the thin drivers built like the M2/M3 harnesses: `build/tok-cli` (encode/decode/chat/check over files) and `build/tokenizer-harness` (membership, merge lookup, UTF-8 decode). Each property test runs a minimum of 100 iterations in the full profile and is tagged with a comment referencing its design property, format **Feature: m4-tokenizer-chat-template, Property {number}: {property_text}**. Each property maps to a single property-based test. The Reference_Tokenizer is `tokenizers` 0.21.0 loaded from the checkpoint `tokenizer.json`, with special-token splitting disabled so a special literal in text is compared as Regular_Token ids (R7.2).

**Two profiles** (per `workflow.md`): a fast profile (~50 examples) runs per task via `COBOTRON_PBT=fast`; the full profile (≥100 examples, plus the documented fixed cases — all 24 fixture pretokens, the seven alternative probes, all ten defect targets) runs at the M4 checkpoint and the final gate, matching the M2/M3 `COBOTRON_PBT` convention.

**Property tests** (one per property):

| Property | Driver | Generates | Oracle |
| --- | --- | --- | --- |
| P1 parity | `tests/python/test_tokenizer_parity.py`, `_sweep.py` + `build/tok-cli` | the 24 fixtures; ≥300 seeded random strings across the required categories | `tokenizers` 0.21.0 ids |
| P2 round trip | `tests/python/test_tokenizer_roundtrip.py` + `build/tok-cli` | well-formed UTF-8 strings without special literals; single/multi id lists | `decode(encode(x)) == x` |
| P3 no special id | `tests/python/test_tokenizer_nospecial.py` + `build/tok-cli` | random strings incl. special-token literals | every id ≤ 127999 |
| P4 strict UTF-8 | `tests/python/test_tokenizer_utf8.py` + `build/tokenizer-harness` | minimal encodings; overlong, surrogate, over-range, truncated, bad continuation | accept+code points / `TK-ERR-BAD-UTF8` + offset |
| P5 class membership | `tests/python/test_tokenizer_classes.py` + `build/tokenizer-harness` | random and boundary code points over 0…0x10FFFF | linear scan of the file ranges |
| P6 merge lookup | `tests/python/test_tokenizer_merges.py` + `build/tokenizer-harness` | random id pairs incl. present pairs and near-miss neighbours | linear scan of the Merge_Table |
| P7 refusal | `tests/python/test_tokenizer_refuse.py` + `build/tok-cli check` | one defect per check + `truncated`, offending index varied | reader names the target; COBOL names the same, not loaded |
| P8 generator | `tests/python/test_break_tokenizer.py` | the ten targets, two runs | reader check name; byte-identical files |

**Example and integration tests:**

- **Encode + round trip + acceptance (R12, R13):** `build/test-tokenizer` loads the committed file, checks each fixture case's encode ids and non-special round trip, decodes the fixture ids directly to bytes, and runs `TK-CHAT` on the acceptance question comparing to the 42 `prompt_ids`. Prints `TOKENIZER TESTS: all passed` on success (R15.6).
- **Alternative probes (R11.5):** `tests/python/test_tokenizer_altprobe.py` encodes the documented probe per alternative (`"it's"`/`"They'Ll"`, `"(hello"`, `"12"`/`"2024"`, `"!!!"`/`" ..."`, `"a  \n  b"`/`"hello\r\nworld"`, `"   a"`/`"a   b"`, `"a   "`/`"word    "`) through `build/tok-cli` and the reference, reporting which alternative's probe diverged on a mismatch.
- **Acceptance SHA-256 + ids (R13.4):** `tests/python/test_acceptance_prompt.py` computes the SHA-256 of the checkpoint `tokenizer.json`, asserts it equals `checkpoint_sha256["tokenizer.json"]` (`6b9e4e7fb171f92fd137b777cc2714bf87d11576700a1dcd7a399e7bbe39537b`), then compares `build/tok-cli chat` ids to the fixture's 42 `prompt_ids`. COBOL performs no hashing.
- **Special-id decode (R8.5):** decode each of `<|begin_of_text|>`, `<|end_of_text|>`, `<|start_header_id|>`, `<|end_header_id|>`, `<|eot_id|>` and compare to its literal text.
- **Budget threshold (R10.2):** `TK-CHAT` on a question long enough to push the assembled prompt past 2048 ids; assert `TK-ERR-BUDGET`, the required count and budget, and no ids.
- **Not-init and unload guards (R1.3–1.6):** encode/decode/chat before a load and unload before a load each return `TK-ERR-NOT-INIT`; a missing path returns `TK-ERR-IO`.
- **Cleanup and hygiene (R14.5):** after the refusal test, `build/broken-tok/` is empty and `models/cobotron/tokenizer.bin` is unchanged.
- **Build no-op (R15.2–15.3):** a second `make test-tokenizer` with nothing changed does zero compile/link steps and reports up to date; a deliberate syntax error leaves no stale binary and exits non-zero (R15.4).

**Speed discipline** (per `workflow.md`, R15.7): per-task tests use the smallest input that proves the point — the membership/merge/UTF-8 harness probes need no full model run, the per-task parity/round-trip runs use the fast profile, and `build/test-tokenizer` loads the real file once (a few seconds) for the 24 short cases and one chat assembly. The full parity sweep, all alternative probes, the full property profiles, the broken-file suite and the acceptance SHA-256 are reserved for the M4 checkpoint (`test-m4`) and the final gate (`test`), which also re-runs M1, M2 and M3. Big files are read with `head`/`grep`, and command output is reported as the last lines plus the exit code.

## Design Decisions and Rationale

- **Map and overlay, never copy.** The 8 MB file is mapped once through `PF-MAP-FILE` and read through `LINKAGE` overlays; even though it would fit in storage, overlaying keeps one source of bytes, matches the Weight_Loader, and lets the id/merge/token lookups index the mapped tables directly. *Trade-off:* pointers are valid only while the mapping lives, so every program checks `TK-LOADED-FLAG` and `TK-UNLOAD` invalidates them.
- **Shared state in an EXTERNAL record, not passed per call.** The four programs share the mapping and parsed header through `TK-SHARED EXTERNAL` — one storage instance across the run unit. This avoids threading a large state record through every `CALL` and is the idiomatic COBOL "shared global". *Trade-off:* the programs must run in one process (they do); a future multi-tokenizer need would move this to a passed handle, which M4 does not need.
- **Native usages for little-endian fields; `PIC 9 COMP` banned.** GnuCOBOL stores `PIC 9 COMP`/`BINARY` big-endian, which would byte-swap every header, id, rank and code point. `BINARY-LONG`/`BINARY-DOUBLE UNSIGNED`/`PIC X(n)` read the file fields directly on x86-64. This single rule prevents the most likely class of reader bug.
- **The Merge_Table rank rule, not a lowest-id shortcut.** The merge choice is the Hugging Face BPE mechanism (lowest Merge_Table rank, leftmost on a tie) and matches the reference by construction; the M1 check that a lowest-result-id shortcut happened to agree is a coincidence, not a licence to use it (R6.8). The Sorted_Index is used only for the `ignore_merges` whole-piece lookup.
- **Hand-written scanner with the verified give-back and alt-5 precedence.** The seven alternatives are tried in order with membership answered by binary search over the file tables; the `\s+(?!\S)` give-back and the alt-5-before-6/7 rule for CR/LF-terminated runs are pinned against the Reference_Tokenizer, not inferred, so `"a  \n  b"`, `"   a"`, `"a   "` and `"word    "` split exactly as the reference does.
- **A file-based CLI for parity.** `build/tok-cli` exchanges bytes and `int32` ids through files, so arbitrary input (multi-byte UTF-8, NULs, newlines) survives, no new glibc call is needed, and Python reads ids with `np.fromfile`. *Trade-off:* a temp file per invocation instead of a pipe, accepted because the fixtures and sweep are small and the file path keeps the FFI surface at just `PF-MAP-FILE`.
- **Generated fixture copybooks.** The 24 cases and the 42 acceptance ids are generated into copybooks from the JSON fixtures (with a committed-matches-generated test), so the COBOL Tokenizer_Test needs no JSON parser and the fixtures stay the single source of truth — the same idiom as M3's `canonical-order.cpy`.
- **The two COBOL-added checks are additive, not an in-place extension of the M1 reader.** `open_tokenizer` runs seven checks today, and two M1 tests are coupled to the exact `READER_CHECKS` tuple: `test_format_docs.py` pins the doc's "Tokenizer_Reader check order" block to equal `tf.READER_CHECKS`, and `test_tokenizer_reader.py` Property 15 derives its coverage from `READER_CHECKS` (`READER_CHECKS[:4]`, `enumerate(READER_CHECKS)`). Growing the tuple in place would fail both. So M4 freezes the M1 contract and adds the two checks beside it:
  - `open_tokenizer`, `READER_CHECKS` (the seven), `_check`, and the doc's M1 check-order block stay byte-for-byte unchanged — `test_format_docs.py` and `test_tokenizer_reader.py` Property 15 are untouched and M1 stays green by construction.
  - A new `COBOL_EXTRA_CHECKS = ("sorted_index_order", "class_tables")` tuple and a `verify_cobol_checks(data)` function run the two additional checks on an already-parsed, already-valid file, raising the same `TokenizerFormatError` type with the new check names. The Broken_File_Generator and the M4 Python tests call this additive path to self-confirm the two new defect files (R14.3); COBOL `TOKENIZER-INIT` still runs all nine checks in its own fixed order.
  - `TokenizerFormatError`'s allowed-name validation is widened to accept the two new names (it currently rejects any name outside `READER_CHECKS`) without altering `READER_CHECKS` itself.
  - The two new checks are documented in a *separate* M4 subsection of `docs/tokenizer-format.md`, not inside the M1 check-order block that `test_format_docs.py` pins.
  - **Gate note:** the M4 task that touches `tools/tokenizer_format.py` must re-run `make test-m1` and confirm `M1 TESTS: all passed` (exit 0) before it is considered done. The M1 baseline is currently green, verified exit 0.
  *Trade-off:* a second entry point rather than one unified check list, accepted because it keeps the frozen M1 contract and still lets the reference confirm both new defect files; a COBOL-only check the reference could not confirm would leave two defect files unverified.
- **Distinct input and pretoken bounds.** The whole-input cap (`TK-MAX-INPUT-BYTES`, 1 MiB) and the per-pretoken cap (`TK-PIECE-MAX`, 64 KiB) are separate so both the oversized-input (`TK-ERR-BAD-ARG`) and too-long-pretoken (`TK-ERR-PIECE-TOO-LONG`) paths are reachable and testable; real single-turn questions are far under both.
- **The random sweep cannot disagree on a Unicode-version mismatch, by construction.** The Sweep_Test compares COBOL against `tokenizers==0.21.0` live (`requirements.lock` pins that version). The file's `\p{L}`/`\p{N}`/`\s` and contraction ranges were probed in M1 from that same pinned `tokenizers` engine via `tools/classprobe.py`, which measures every Unicode scalar through the engine loaded from `tokenizer.json` — not from Python's `unicodedata`. Because the range tables COBOL reads and the sweep's reference engine come from the one pinned version, a random code point cannot split differently due to a Unicode-version difference between the table builder and the oracle: they agree by construction. This is why the sweep is safe to run against live `tokenizers` rather than a frozen id dump.
- **No clock, no hashing in COBOL.** The chat template holds the pinned date strings and never reads the host clock (R9.2); the tokenizer.json SHA-256 that ties the loaded file to the pinned source is the Python acceptance test's job (R13.4). COBOL stays focused on the tokenization itself.
