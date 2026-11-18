# Tokenizer file format (`models/cobotron/tokenizer.bin`)

This document describes the binary file that `tools/convert_tokenizer.py` writes from the checkpoint's `tokenizer.json`, and that the COBOL tokenizer (M4) and the Python Tokenizer_Reader read. It is written so that the COBOL reader can be built from this page alone. The source of truth for every offset is `tools/tokenizer_format.py` (`HEADER_FIELDS` and the `*_ENTRY_FIELDS`, `CLASS_HEAD_FIELDS` and `CLASS_RANGE_FIELDS` tables); `tests/python/test_format_docs.py` checks that the tables below agree with it. The character class probes come from `tools/classprobe.py` (`PROBES`, `CROSS_CHECKS`).

The file holds everything a hand-written byte-level BPE tokenizer needs, already decoded to raw bytes:

- the bytes of all 128,256 tokens (128,000 Regular_Tokens with ids 0 to 127,999 and 256 Special_Tokens with ids 128,000 to 128,255);
- an index of the Regular_Tokens sorted by their bytes, for byte-string to id lookup;
- a 256-entry table from a single byte to its token id;
- the merge list with ranks, sorted for binary search by pair;
- the Special_Token texts, the Pretokenizer_Regex, and the `ignore_merges` flag;
- range tables for the Unicode character classes that the Pretokenizer_Regex uses.

For M1 the file is 7,899,992 bytes, with 280,147 merges, a longest token of 128 bytes and a 115-byte Pretokenizer_Regex. `make convert` prints its SHA-256 (`2733ec33f2cc96d259fe80496dcbc8b77281e7a2a9395044d66d063752a2e2f6` for the pinned checkpoint), and `make inspect-tokenizer` prints every header field.

## Layout

A 512-byte header at offset 0, then 18 sections in this fixed order (the `SECTIONS` tuple):

```text
id_table
sorted_index
byte_table
merge_table
special_table
regex
token_bytes
class_letter
class_number
class_whitespace
contraction_d
contraction_e
contraction_l
contraction_m
contraction_r
contraction_s
contraction_t
contraction_v
```

### Alignment

Each section starts at the next multiple of 64 bytes after the end of the previous one (the first at 512, right after the header). Gaps are filled with zero bytes. The file ends exactly at the end of the last section, with no padding after it. A reader must not assume that a section ends where the next one starts: always use the `<section>_length` field. For example `regex` ends at 7,054,259 and `token_bytes` starts at 7,054,272, so 13 zero bytes lie between them.

All numbers in the file are little-endian, the native byte order of x86-64. Every offset in the file, in the header and inside entries, is counted in bytes from the start of the file, not from the start of a section.

## Type legend

| Type | Bytes | Signedness | Endianness | GnuCOBOL USAGE (tech.md mapping) |
| --- | --- | --- | --- | --- |
| `bytes[n]` | n | n/a | n/a | `PIC X(n)` |
| `i32` | 4 | signed two's complement, values 0 to 2,147,483,647 in these files | LE | `BINARY-LONG` |
| `u32` | 4 | unsigned, values below 2^31 in these files | LE | `BINARY-LONG` (safe because every value is below 2^31) |
| `u64` | 8 | unsigned | LE | `BINARY-DOUBLE UNSIGNED` |
| `f64` | 8 | IEEE 754 binary64 | LE | `COMP-2` |
| `f32` | 4 | IEEE 754 binary32 (tensor data only) | LE | `COMP-1` |

`bytes[n]` is a raw byte array of length n; byte order does not apply to it. The legend is shared with `docs/weight-format.md`. The Tokenizer_File uses only `bytes[n]`, `u32` and `u64`.

`tech.md` has no mapping for an unsigned 32-bit integer. Every `u32` value in this file (ids, ranks, counts, code points, flags) is below 2^31: the largest is the highest code point, 0x10FFFF = 1,114,111. A signed `BINARY-LONG` therefore reads each of them correctly. GnuCOBOL also accepts `BINARY-LONG UNSIGNED`, which would work too, but the project sticks to the `tech.md` mapping.

COBOL note: `BINARY-LONG` and `BINARY-DOUBLE` are stored in the machine's native byte order, so on x86-64 they read these little-endian fields directly. Do not describe these fields as `PIC 9(n) COMP` or `BINARY`: GnuCOBOL stores those big-endian, and the values would come out byte-swapped.

## Tokenizer_File header (512 bytes)

The "M1" values in the Meaning column are those of the pinned checkpoint; a reader takes them from the file, not from this page.

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 8 | bytes[8] | n/a | magic | ASCII `COBOTTOK` |
| 8 | 4 | u32 | LE | format_version | 1 |
| 12 | 4 | u32 | LE | section_count | 18 |
| 16 | 8 | u64 | LE | header_size | 512 |
| 24 | 8 | u64 | LE | file_size | total bytes (M1: 7,899,992) |
| 32 | 8 | u64 | LE | max_token_bytes | longest Token_Bytes over all 128,256 ids (M1: 128) |
| 40 | 4 | u32 | LE | token_count | 128256 |
| 44 | 4 | u32 | LE | regular_count | 128000 |
| 48 | 4 | u32 | LE | special_count | 256 |
| 52 | 4 | u32 | LE | merge_count | number of merges (M1: 280,147) |
| 56 | 4 | u32 | LE | ignore_merges | 1 if `model.ignore_merges` is true, else 0 (M1: 1) |
| 60 | 4 | u32 | LE | bos_id | 128000 |
| 64 | 4 | u32 | LE | eos_id | 128001 |
| 68 | 4 | u32 | LE | start_header_id | 128006 |
| 72 | 4 | u32 | LE | end_header_id | 128007 |
| 76 | 4 | u32 | LE | eot_id | 128009 |
| 80 | 8 | u64 | LE | id_table_offset | from the start of the file, a multiple of 64 (M1: 512) |
| 88 | 8 | u64 | LE | id_table_length | bytes (M1: 2,052,096) |
| 96 | 8 | u64 | LE | sorted_index_offset | from the start of the file, a multiple of 64 (M1: 2,052,608) |
| 104 | 8 | u64 | LE | sorted_index_length | bytes (M1: 512,000) |
| 112 | 8 | u64 | LE | byte_table_offset | from the start of the file, a multiple of 64 (M1: 2,564,608) |
| 120 | 8 | u64 | LE | byte_table_length | bytes (M1: 1,024) |
| 128 | 8 | u64 | LE | merge_table_offset | from the start of the file, a multiple of 64 (M1: 2,565,632) |
| 136 | 8 | u64 | LE | merge_table_length | bytes (M1: 4,482,352) |
| 144 | 8 | u64 | LE | special_table_offset | from the start of the file, a multiple of 64 (M1: 7,048,000) |
| 152 | 8 | u64 | LE | special_table_length | bytes (M1: 6,144) |
| 160 | 8 | u64 | LE | regex_offset | from the start of the file, a multiple of 64 (M1: 7,054,144) |
| 168 | 8 | u64 | LE | regex_length | bytes (M1: 115) |
| 176 | 8 | u64 | LE | token_bytes_offset | from the start of the file, a multiple of 64 (M1: 7,054,272) |
| 184 | 8 | u64 | LE | token_bytes_length | bytes (M1: 838,768) |
| 192 | 8 | u64 | LE | class_letter_offset | from the start of the file, a multiple of 64 (M1: 7,893,056) |
| 200 | 8 | u64 | LE | class_letter_length | bytes (M1: 5,192) |
| 208 | 8 | u64 | LE | class_number_offset | from the start of the file, a multiple of 64 (M1: 7,898,304) |
| 216 | 8 | u64 | LE | class_number_length | bytes (M1: 1,080) |
| 224 | 8 | u64 | LE | class_whitespace_offset | from the start of the file, a multiple of 64 (M1: 7,899,392) |
| 232 | 8 | u64 | LE | class_whitespace_length | bytes (M1: 88) |
| 240 | 8 | u64 | LE | contraction_d_offset | from the start of the file, a multiple of 64 (M1: 7,899,520) |
| 248 | 8 | u64 | LE | contraction_d_length | bytes (M1: 24) |
| 256 | 8 | u64 | LE | contraction_e_offset | from the start of the file, a multiple of 64 (M1: 7,899,584) |
| 264 | 8 | u64 | LE | contraction_e_length | bytes (M1: 24) |
| 272 | 8 | u64 | LE | contraction_l_offset | from the start of the file, a multiple of 64 (M1: 7,899,648) |
| 280 | 8 | u64 | LE | contraction_l_length | bytes (M1: 24) |
| 288 | 8 | u64 | LE | contraction_m_offset | from the start of the file, a multiple of 64 (M1: 7,899,712) |
| 296 | 8 | u64 | LE | contraction_m_length | bytes (M1: 24) |
| 304 | 8 | u64 | LE | contraction_r_offset | from the start of the file, a multiple of 64 (M1: 7,899,776) |
| 312 | 8 | u64 | LE | contraction_r_length | bytes (M1: 24) |
| 320 | 8 | u64 | LE | contraction_s_offset | from the start of the file, a multiple of 64 (M1: 7,899,840) |
| 328 | 8 | u64 | LE | contraction_s_length | bytes (M1: 32) |
| 336 | 8 | u64 | LE | contraction_t_offset | from the start of the file, a multiple of 64 (M1: 7,899,904) |
| 344 | 8 | u64 | LE | contraction_t_length | bytes (M1: 24) |
| 352 | 8 | u64 | LE | contraction_v_offset | from the start of the file, a multiple of 64 (M1: 7,899,968) |
| 360 | 8 | u64 | LE | contraction_v_length | bytes (M1: 24) |
| 368 | 144 | bytes[144] | n/a | reserved | zero |

Section k of the `SECTIONS` list (k from 0 to 17) has its offset at header byte 80 + 16k and its length at 88 + 16k. Every numeric field starts at a multiple of its own size. The five special ids are those of `tools/constants.py`; `eos_id` is `<|end_of_text|>`. The generation loop's stop ids (128001, 128008, 128009) come from `generation_config.json`, not from this file.

## Sections

| Section | Entry structure | Entry size | Entries | Section length |
| --- | --- | --- | --- | --- |
| `id_table` | Id table entry | 16 | 128,256, in id order | 16 × 128,256 = 2,052,096 |
| `sorted_index` | Sorted index entry | 4 | 128,000 | 4 × 128,000 = 512,000 |
| `byte_table` | Byte table entry | 4 | 256, in byte value order | 1,024 |
| `merge_table` | Merge table entry | 16 | `merge_count` | 16 × `merge_count` |
| `special_table` | Special token entry | 24 | 256, ids 128,000 to 128,255 in order | 6,144 |
| `regex` | none (raw bytes) | n/a | n/a | `regex_length` |
| `token_bytes` | none (raw bytes) | n/a | n/a | sum of all 128,256 token lengths |
| `class_*` and `contraction_*` | Class table head, then Class ranges | 8 + 8n | n ranges | 8 + 8 × `range_count` |

Entry i of a fixed-size table (counting from 0) starts at file byte `<section>_offset + entry_size × i`.

### Id table entry (16 bytes)

Entry i describes token id i, for every id 0 to 128,255, Special_Tokens included.

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 8 | u64 | LE | offset | start of the id's Token_Bytes, from the start of the file |
| 8 | 8 | u64 | LE | length | length of the Token_Bytes, at least 1 |

The Token_Bytes of id i are file bytes `[offset, offset + length)`; they always lie inside `token_bytes`. Examples from the M1 file: id 0 (`!`) has offset 7,054,272 and length 1; id 220 (a single space) has offset 7,054,492 and length 1; id 128,000 (`<|begin_of_text|>`) has offset 7,885,583 and length 17.

### Sorted index entry (4 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | id | Regular_Token id, in unsigned byte-wise order of Token_Bytes |

The 128,000 entries list every Regular_Token id exactly once (no Special_Tokens), ordered by the token's bytes as described in "Sorted_Index ordering" below. The M1 file starts with ids 188, 189, 190, 191, 192 (the single bytes 0x00 to 0x04) and ends with ids 185, 186, 187 (the single bytes 0xFD to 0xFF).

### Byte table entry (4 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | id | id of the Regular_Token whose bytes are the single byte b |

Entry b (0 to 255) is the id of the one-byte token for byte value b. Every byte value has one, so BPE can always start from single bytes. Example: entry 32 (space) is id 220; entry 0 is id 188.

### Merge table entry (16 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | left | id of the left part |
| 4 | 4 | u32 | LE | right | id of the right part |
| 8 | 4 | u32 | LE | rank | zero-based position in the `tokenizer.json` merge list |
| 12 | 4 | u32 | LE | result | id of the concatenation |

The entries are sorted by (left, right), not by rank; see "Merge_Table sort key" below. Left, right and result are always Regular_Token ids, and the Token_Bytes of left followed by those of right are exactly the Token_Bytes of result. The ranks are 0 to `merge_count` − 1, each used once. In the M1 file the first entry is (left 0, right 0, rank 6790, result 3001), and the rank-0 merge is (220, 220) → 256: two spaces.

### Special token entry (24 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | id | Special_Token id |
| 4 | 4 | u32 | LE | reserved | zero |
| 8 | 8 | u64 | LE | offset | start of the text inside `token_bytes`, from the start of the file |
| 16 | 8 | u64 | LE | length | length of the UTF-8 text |

Entry j is id 128,000 + j. Its `offset` and `length` equal those in the Id table entry of the same id. Example: entry 0 is id 128,000, text `<|begin_of_text|>`, offset 7,885,583, length 17. Entries 1, 6, 7 and 9 are `<|end_of_text|>`, `<|start_header_id|>`, `<|end_header_id|>` and `<|eot_id|>`.

### Class table head (8 bytes)

Each of the 11 class sections (`class_letter` to `contraction_v`) starts with this head, followed directly by `range_count` Class ranges.

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | range_count | number of ranges that follow |
| 4 | 4 | u32 | LE | reserved | zero |

### Class range (8 bytes)

Range i of a class section starts at file byte `<section>_offset + 8 + 8 × i`.

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 4 | u32 | LE | start | first code point of the range |
| 4 | 4 | u32 | LE | end | last code point of the range (inclusive) |

The ranges of one section are sorted by `start`, each `start` is at most its `end`, and each `start` is greater than the previous range's `end` + 1, so ranges neither overlap nor touch. Every code point in a range is a Unicode scalar value (0 to 0x10FFFF, without the surrogates 0xD800 to 0xDFFF). The letter, number and whitespace tables share no code point.

## Variable-length sections

There are three. None has a terminator byte or separator; a reader always takes the length from a table.

| Data | Where | Encoding | Length from |
| --- | --- | --- | --- |
| Token_Bytes of a Regular_Token | inside `token_bytes` | raw bytes, exactly as the BPE produces them; may be partial UTF-8 or any byte 0x00 to 0xFF | the Id table entry `length` of the id |
| Special_Token text | inside `token_bytes`, after all Regular_Tokens | UTF-8 of the `tokenizer.json` `content`, with no escaping | the Special token entry `length`, equal to the Id table entry `length` of that id |
| Pretokenizer_Regex | the `regex` section | UTF-8 of the `Split` pattern (all ASCII for M1) | the header field `regex_length` |

`token_bytes` holds the Token_Bytes of ids 0 to 128,255 back to back in id order, so the section length is the sum of all 128,256 lengths (838,768 for M1). The longest entry, `max_token_bytes` (128 for M1), bounds every token and every Special_Token text, so a reader can size one buffer for any token. Token_Bytes are raw bytes: the GPT-2 byte-to-unicode characters of `tokenizer.json` (for example `Ġ` for a space) are already decoded, so the COBOL tokenizer never needs that table. The `regex` section is stored for verification; the COBOL pretokenizer implements the pattern by hand and does not interpret it.

## Sorted_Index ordering

The Sorted_Index orders the Regular_Tokens by their Token_Bytes under unsigned byte-wise comparison. To compare two byte strings a and b:

1. Walk both from the first byte. At the first position where they differ, the string whose byte has the lower value (0 to 255, unsigned) sorts first.
2. If one string runs out first, every byte so far being equal, it is a proper prefix of the other and sorts first. For example `ab` sorts before `ab` followed by 0x00, and `a` sorts before `ab`.

No two Regular_Tokens have the same bytes, so the order is strict. This is the order of Python `sorted()` on `bytes` and of C `memcmp` followed by a length comparison.

**Byte-string to id lookup.** To find the id of a byte string s (or learn that no Regular_Token has those bytes), binary-search the Sorted_Index: keep a low and a high position (0 and 127,999), look at the middle entry, fetch that id's Token_Bytes through the Id table, compare with s by the rule above, and halve the range. At most 17 comparisons are needed, since 2^17 > 128,000.

COBOL note: a COBOL comparison of two alphanumeric items of different lengths pads the shorter one with spaces (0x20) before comparing, so it would put `a` followed by 0x00 before `a`. Do not compare two tokens of different lengths directly. Compare the first min(length a, length b) bytes with reference modification (`ITEM(1:n)`, the COBOL substring notation, 1-based), and if those are equal, compare the lengths. With the default (native) collating sequence, which this project never changes, GnuCOBOL compares the bytes as unsigned values, as rule 1 requires.

## Merge_Table sort key

The Merge_Table is sorted strictly increasing by left id, then by right id, both compared as unsigned integers. The rank is not part of the key. Each (left, right) pair occurs at most once.

**Pair lookup.** BPE asks: "can tokens x and y, next to each other, merge, and with which rank?" Binary-search the Merge_Table for left = x and right = y, comparing left first and right only when the lefts are equal. At most 19 comparisons are needed for 280,147 entries (2^19 > 280,147). If found, the entry gives the rank and the result id; if not, the pair never merges.

**BPE on one pretoken** (what M4 implements, matching the Hugging Face BPE model with `ignore_merges` as described below):

1. Start from the pretoken's bytes, one token per byte, each id taken from the Byte_Table.
2. Look up every adjacent pair. Among the pairs that exist in the Merge_Table, take the one with the lowest rank; when the same lowest rank occurs at several positions, take the leftmost.
3. Replace that pair by its result id and repeat step 2. Stop when no adjacent pair is in the Merge_Table.

The remaining ids are the pretoken's tokens.

## `ignore_merges`

The header field `ignore_merges` is 1 when `model.ignore_merges` is true in `tokenizer.json`, which it is for Llama 3. It means: before running BPE on a pretoken, look up the pretoken's whole byte string in the Sorted_Index. If its bytes equal the Token_Bytes of a Regular_Token, emit that one id and skip BPE for this pretoken. Only when the lookup fails does BPE run. The flag matters because BPE on its own does not always end with the single whole-word token, even when that token exists. With the flag 0, BPE would always run.

## Special_Tokens

Special_Tokens never come out of BPE: no merge result is a Special_Token id. In the input, Hugging Face finds the Special_Token texts first (as literal strings) and splits the text around them; only the text between them goes through the pretokenizer and BPE. The chat template of M4 is built from these Special_Tokens. The Special token entries give the literal text of each id, for that matching and for the detokenizer.

### Chat template entries (`TK-CHAT`, `TK-CHAT-SYS`)

`cobol/tokenizer-chat.cob` (program `TOKENIZER-CHAT`) assembles a chat prompt from one user question. It exposes two entries that share one assembly path (`CH-ASSEMBLE`) and differ only in the system message:

- `TK-CHAT` uses the pinned default Llama system message.
- `TK-CHAT-SYS` (added in M6) uses a caller-supplied `--system` message. Its `USING` list is `TK-CHAT-Q TK-CHAT-Q-LEN TK-SYS TK-SYS-LEN TK-CHAT-IDS TK-CHAT-CAP TK-CHAT-COUNT TK-CHAT-DIAG` — the two extra records `TK-SYS` (`PIC X(1048576)`, the message bytes) and `TK-SYS-LEN` sit ahead of `TK-CHAT`'s id buffer; the rest is `TK-CHAT`'s list unchanged. It reuses `TK-CHAT`'s result codes.

Both assemble the same framing: `<|begin_of_text|>`, then the system / user / assistant header blocks (`<|start_header_id|>` id, role word, `<|end_header_id|>` id), the system and user blocks ending in `<|eot_id|>`, and the assistant block opening with `"\n\n"` and no `<|eot_id|>` (the model continues). The system-block body is exactly

```text
"\n\n" + S + "\n\n"
```

where `S` is the system message text. For `TK-CHAT`, `S` is the pinned default `"Cutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024"` (the dates are literals; the host clock is never read). For `TK-CHAT-SYS`, `S` is the caller's `--system` text. `S` is routed through `TK-ENCODE` like every other text run, so a Special_Token literal inside `S` becomes Regular_Token ids, never a special id.

Because the two entries share `CH-ASSEMBLE` and differ only in `S`, feeding the exact default `S` through `TK-CHAT-SYS` reproduces `TK-CHAT`'s ids byte for byte (the M6 `build/test-chat-sys` parity test pins this). `TK-CHAT-SYS` is purely additive: the two new `TK-SYS` / `TK-SYS-LEN` records allocate no storage, the existing records are byte-identical, and the M4 framing, acceptance ids, and tokenizer fixtures are unchanged.

## Pretokenizer_Regex

The `Split` step of `tokenizer.json` uses this pattern (`EXPECTED_PATTERN` in `tools/tokenizer_format.py`; shown exactly, with single backslashes, as the file stores it):

```text
(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
```

The converter refuses a `tokenizer.json` whose pattern differs from this one, and the `regex` section holds the same 115 bytes. The regex engine tries the alternatives from left to right at each position and takes the first one that matches; the pieces it matches are the pretokens, and no text is dropped. The alternatives, in order:

1. `(?i:'s|'t|'re|'ve|'m|'ll|'d)`: an apostrophe (U+0027) followed by a contraction, case-insensitively.
2. `[^\r\n\p{L}\p{N}]?\p{L}+`: an optional single character that is not CR, LF, a letter or a number, then one or more letters.
3. `\p{N}{1,3}`: one to three numbers.
4. ` ?[^\s\p{L}\p{N}]+[\r\n]*`: an optional space, one or more characters that are not whitespace, letters or numbers, then any CR and LF characters.
5. `\s*[\r\n]+`: any whitespace ending in CR or LF characters.
6. `\s+(?!\S)`: whitespace not followed by a non-whitespace character (it gives back the last whitespace character when a non-whitespace character follows).
7. `\s+`: any other whitespace.

### What each table answers

The pattern refers to three Unicode classes, four literal code points and eight contraction letters. The COBOL pretokenizer decodes its UTF-8 input into code points and answers every construct with these tables and literals:

| Table or literal | Construct in the regex | Members in the M1 file |
| --- | --- | --- |
| `class_letter` | `\p{L}` | 648 ranges, 131,756 code points |
| `class_number` | `\p{N}` | 134 ranges, 1,791 code points |
| `class_whitespace` | `\s`, and `\S` as its complement | 10 ranges, 25 code points |
| U+000D CR | literal `\r` | compared directly |
| U+000A LF | literal `\n` | compared directly |
| U+0020 space | literal space in ` ?` | compared directly |
| U+0027 apostrophe | literal `'` in the contraction group | compared directly |
| `contraction_d` | letter `d` of `'d` under `(?i:` | 2 code points: D, d |
| `contraction_e` | letter `e` of `'re` and `'ve` under `(?i:` | 2 code points: E, e |
| `contraction_l` | both letters `l` of `'ll` under `(?i:` | 2 code points: L, l |
| `contraction_m` | letter `m` of `'m` under `(?i:` | 2 code points: M, m |
| `contraction_r` | letter `r` of `'re` under `(?i:` | 2 code points: R, r |
| `contraction_s` | letter `s` of `'s` under `(?i:` | 3 code points: S, s, U+017F (LATIN SMALL LETTER LONG S) |
| `contraction_t` | letter `t` of `'t` under `(?i:` | 2 code points: T, t |
| `contraction_v` | letter `v` of `'ve` under `(?i:` | 2 code points: V, v |

The negated classes are complements of unions of these: `[^\r\n\p{L}\p{N}]` is "not CR, not LF, not in `class_letter`, not in `class_number`", and `[^\s\p{L}\p{N}]` is "not in `class_whitespace`, `class_letter` or `class_number`". CR and LF are members of `class_whitespace`; the regex also names them as literals, which the pretokenizer compares directly. So no further tables are needed. A contraction such as `'re` matches an apostrophe, then a member of `contraction_r`, then a member of `contraction_e`; `'ll` needs two members of `contraction_l`.

The tables are measured from the regex engine of the pinned Hugging Face `tokenizers` package, not from Python's `unicodedata`, so they follow that engine's Unicode version and case folding. That is why `contraction_s` contains U+017F: the engine's case-insensitive `s` matches the long s.

**Membership in COBOL.** To test whether code point c is in a table: binary-search the ranges for the last range whose `start` ≤ c. c is a member if such a range exists and c ≤ its `end`. With 648 ranges, `class_letter` needs at most 10 comparisons.

### Probe strings

The converter measures each table by running probe strings for every one of the 1,112,064 Unicode scalar values c through the `tokenizers` engine (`PROBES` in `tools/classprobe.py`). Two engines are used:

- *full*: the pre-tokenizer loaded from `tokenizer.json`. Each returned piece is mapped back from the GPT-2 byte-level characters to bytes and decoded as UTF-8.
- *single alternative*: `pre_tokenizers.Split(Regex("(?i:" + alt + ")"), behavior="removed")`, where `alt` is one contraction alternative taken from the verified pattern. If nothing is left after the split, the alternative matched the whole probe.

In the probe strings below, `+` joins strings and c is the probed code point.

| Table | Probe | Engine | c is a member if |
| --- | --- | --- | --- |
| `class_letter` | `"a" + c` | full | the first piece is `"a" + c` |
| `class_number` | `"1" + c` | full | the first piece is `"1" + c` |
| `class_whitespace` | `"\t\t" + c` | full | the only piece is `"\t\t" + c` |
| `contraction_d` | `"'" + c` | `(?i:'d)` | everything is removed |
| `contraction_m` | `"'" + c` | `(?i:'m)` | everything is removed |
| `contraction_s` | `"'" + c` | `(?i:'s)` | everything is removed |
| `contraction_t` | `"'" + c` | `(?i:'t)` | everything is removed |
| `contraction_r` | `"'" + c + "e"` | `(?i:'re)` | everything is removed |
| `contraction_v` | `"'" + c + "e"` | `(?i:'ve)` | everything is removed |
| `contraction_e` | `"'r" + c` and `"'v" + c` | `(?i:'re)` and `(?i:'ve)` | both are removed |
| `contraction_l` | `"'" + c + "l"` and `"'l" + c` | `(?i:'ll)` for both | both are removed |

For `e` and `l`, which occur in two positions, both probes must agree for every c; if they disagree anywhere, the converter fails instead of writing a file.

Why the full probes work:

- `"a" + c`: alternative 2 matches at position 0 and extends over c only when c is a letter. No earlier alternative can match at `a`.
- `"1" + c`: `\p{N}{1,3}` takes c only when c is a number. The letter alternative cannot start at a digit.
- `"\t\t" + c`: one piece holding both tabs and c can only come from `\s*[\r\n]+` or `\s+(?!\S)`, and both require c to be whitespace. Alternative 4 allows only a leading space, not a tab, and alternative 2 allows at most one prefix character.

Why single alternatives are needed for the contraction letters: the full pre-tokenizer returns the piece `"'" + c` whichever of `s`, `t`, `m` or `d` matched, and the shape `'?e` for either `r` or `v`. So it can only observe the unions of those sets. A single-alternative pattern runs in the same engine with the same flag and attributes each match to one letter.

### Cross-check probes

The class agreement test (`tests/python/test_class_tables.py`) also runs these probes through the full pre-tokenizer (`CROSS_CHECKS` in `tools/classprobe.py`) and checks that the code points it observes equal the set predicted from the per-letter tables, a union where a row lists several letters. The converter does not use them.

- `cross_s|t|m|d`, predicts s ∪ t ∪ m ∪ d: probes `"'" + c + "a"` and `"'" + c + "\n"`; c is observed when the pieces are `["'" + c, "a"]` and `["'" + c, "\n"]`.
- `cross_r|v`, predicts r ∪ v: probe `"'" + c + "ea"`; pieces `["'" + c + "e", "a"]`.
- `cross_e_after_r`, predicts e: probe `"'r" + c + "a"`; pieces `["'r" + c, "a"]`.
- `cross_e_after_v`, predicts e: probe `"'v" + c + "a"`; pieces `["'v" + c, "a"]`.
- `cross_l_first`, predicts l: probe `"'" + c + "la"`; pieces `["'" + c + "l", "a"]`.
- `cross_l_second`, predicts l: probe `"'l" + c + "a"`; pieces `["'l" + c, "a"]`.

The first row needs both probes. A punctuation c gives `'c` and `a` for the first probe, but `'c\n` as one piece for the second, because alternative 4 takes the newline. A letter outside the sets gives the single piece `'ca` for the first probe.

## Tokenizer_Reader check order

`open_tokenizer` in `tools/tokenizer_format.py` runs these checks in this order (`READER_CHECKS`) and stops at the first failure. Its error names the check and, where one is affected, the section, for example `entry_counts (merge_table): …`.

```text
magic
format_version
header_size
file_size
section_bounds
section_overlap
entry_counts
```

| # | Check | Fails when | Section reported |
| --- | --- | --- | --- |
| 1 | magic | the file is shorter than 8 bytes, or bytes 0 to 7 are not `COBOTTOK` | none |
| 2 | format_version | not 1 | none |
| 3 | header_size | not 512, or the file is shorter than 512 bytes | none |
| 4 | file_size | the `file_size` field is not the size of the file on disk | none |
| 5 | section_bounds | a section starts inside the header or ends past `file_size` | the section |
| 6 | section_overlap | two sections share a byte | the later section |
| 7 | entry_counts | `token_count`, `regular_count` or `special_count` is wrong, or a section length does not match its entry count (the "Section length" column above) | the section |

The M4 COBOL reader can run the same seven checks before it uses any table.

## Reading the file from COBOL (M4 outline)

The whole file is under 8 MB. The reader maps it with `mmap` through `cobol/platform.cob`, as the Weight_Loader does, and gets a `USAGE POINTER` (a C `void *`) to byte 0. It then lays COBOL record descriptions over the mapped bytes with `SET ADDRESS OF`, which points a `LINKAGE SECTION` item at a given address instead of allocating storage for it. `SET ptr UP BY n` advances a pointer by n bytes, so the address of section s is the base pointer moved up by `s_offset`.

A sketch of the descriptions (names are illustrative):

```cobol
       LINKAGE SECTION.
       01  TK-HEADER.
           05  TK-MAGIC              PIC X(8).
           05  TK-FORMAT-VERSION     BINARY-LONG.
           05  TK-SECTION-COUNT      BINARY-LONG.
           05  TK-HEADER-SIZE        BINARY-DOUBLE UNSIGNED.
           05  TK-FILE-SIZE          BINARY-DOUBLE UNSIGNED.
      *>   ... one item per row of the header table, in order ...
       01  TK-ID-TABLE.
           05  TK-ID-ENTRY OCCURS 128256.
               10  TK-ID-OFFSET      BINARY-DOUBLE UNSIGNED.
               10  TK-ID-LENGTH      BINARY-DOUBLE UNSIGNED.
       01  TK-SORTED-INDEX.
           05  TK-SORTED-ID          BINARY-LONG OCCURS 128000.
       01  TK-BYTE-TABLE.
           05  TK-BYTE-ID            BINARY-LONG OCCURS 256.
       01  TK-TOKEN                  PIC X(128).
```

- COBOL tables (`OCCURS`) are numbered from 1. Token id i is `TK-ID-ENTRY (i + 1)`, byte value b is `TK-BYTE-ID (b + 1)`, and Sorted_Index position k is `TK-SORTED-ID (k + 1)`.
- The Merge_Table length depends on `merge_count`, so describe it with `OCCURS 1 TO n DEPENDING ON` an item holding the count, or with a fixed upper bound that is at least `merge_count` (it is only an overlay; no storage is allocated in the LINKAGE SECTION).
- To read the Token_Bytes of an id, set the address of `TK-TOKEN` to the base pointer moved up by `TK-ID-OFFSET`, then use only `TK-TOKEN (1:TK-ID-LENGTH)`. `PIC X(128)` is enough because `max_token_bytes` is 128; check that field at start-up.
- To get the value of one byte, use `FUNCTION ORD (byte) - 1`: `ORD` returns the 1-based position of a character in the character set, so subtracting 1 gives 0 to 255.
- In a binary search, `COMPUTE MID = (LO + HI) / 2` into an integer item drops the fraction (COBOL truncates unless `ROUNDED` is written), which is what a midpoint needs.
- The `regex` section has no NUL terminator. The COBOL tokenizer does not need it, but anything that passes it to C must copy it into a buffer and add a NUL byte (`X"00"`).
## COBOL reader extra checks (M4)

After the seven `READER_CHECKS` above, the COBOL reader runs two further checks before it uses any table. `verify_cobol_checks` in `tools/tokenizer_format.py` runs the same two from Python on an already-parsed, already-valid file (the Broken_File_Generator and its tests target them by name). Their names are the `COBOL_EXTRA_CHECKS` tuple; they are not part of `READER_CHECKS`, so the M1 check order above is unchanged.

| Check | Fails when | Section reported |
| --- | --- | --- |
| sorted_index_order | an adjacent Sorted_Index pair is not strictly increasing by Token_Bytes under the unsigned, shorter-first byte-wise rule of "Sorted_Index ordering" above | `sorted_index` |
| class_tables | one of the eleven class/contraction sections is absent, or a range has `start` greater than `end`, or a `start` is not greater than the previous range's `end` + 1 (overlapping or touching) | the section |

The two checks assume the seven earlier checks have passed, so the sections exist with their stated entry counts. `sorted_index_order` reuses the comparison of "Sorted_Index ordering" (a prefix sorts before a longer string sharing it); `class_tables` reuses the range invariants of the "Class range" structure. The builder always produces a file that passes both; the checks guard against a hand-edited or corrupted file.
