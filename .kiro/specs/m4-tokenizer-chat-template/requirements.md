# Requirements Document

## Introduction

M4 of the COBOTRON roadmap. M4 delivers the Llama 3 tokenizer in pure COBOL, reading `models/cobotron/tokenizer.bin` (the file M1 converts, documented in `docs/tokenizer-format.md`) and producing, id-for-id, the same tokens as Hugging Face `tokenizers`. It is the last piece before the COBOL forward pass (M5) can be fed a real prompt.

The milestone is three COBOL programs plus the chat template that drives them:

1. A **Tokenizer_Init** program that memory-maps `tokenizer.bin` through the M2 Platform_Wrapper and validates every structural fact in the file before any other program trusts it: the magic, the format version, the token and section counts, section offsets that do not overlap and do not run past the end of the file, the Sorted_Index actually being in sorted order, the Unicode class and contraction tables being present and well-formed, and the mapped file ending exactly where its last section ends. The file is under 8 MB, so it is mapped once and read through a pointer, never copied into COBOL storage.
2. A **Tokenizer_Encode** program that turns UTF-8 text into token ids. It decodes the input strictly as UTF-8, splits it into pretokens with a hand-written scanner that reproduces the Llama 3 pretokenizer regex exactly (no regex engine), and runs byte-level BPE on each pretoken. It never emits a Special_Token id: special ids come only from the chat template, never from encoding user text.
3. A **Tokenizer_Decode** program that turns token ids back into bytes, accepting either a single id or a list of ids, and producing the exact bytes the ids stand for.
4. A **Chat_Template** that assembles the Llama 3.2 Instruct prompt as a list of token ids, with the system date pinned exactly as in `tests/fixtures/acceptance.json`, checking the 2048-token context budget before it emits anything, and reproducing the 42 `prompt_ids` of the Acceptance_Fixture exactly.

Milestone gate (from `roadmap.md`): id-for-id parity with Hugging Face `tokenizers` on the M1 fixtures and on a random sweep of a few hundred strings; a byte-exact round trip for decode; and the acceptance prompt producing the 42 ids in the fixture.

Facts that shape the requirements (from `docs/tokenizer-format.md`, `tools/tokenizer_format.py`, `tools/constants.py`, `tools/classprobe.py`, and the M1/M2 artifacts):

- The Tokenizer_File is a 512-byte header at offset 0 followed by 18 sections in a fixed order, each section starting at the next multiple of 64 after the previous one ends, with the file ending exactly at the end of the last section. All numbers are little-endian. For the pinned checkpoint the file is 7,899,992 bytes with 280,147 merges and a longest token of 128 bytes.
- The Python `tools.tokenizer_format.open_tokenizer` runs seven named checks in a fixed order and stops at the first failure: `magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`. The COBOL Tokenizer_Init runs these same seven checks, and additionally confirms that the Sorted_Index is in the order the file claims and that the eleven class and contraction tables are present and internally ordered, because the COBOL encoder relies on both.
- The file holds everything a byte-level BPE tokenizer needs already decoded to raw bytes: the bytes of all 128,256 tokens (128,000 Regular_Tokens with ids 0 to 127,999 and 256 Special_Tokens with ids 128,000 to 128,255), a Sorted_Index of the Regular_Tokens in unsigned byte-wise order for byte-string-to-id lookup, a 256-entry Byte_Table from a single byte to its token id, a Merge_Table of (left id, right id, rank, result id) entries sorted by (left id, right id) for pair lookup, the Special_Token texts, the Pretokenizer_Regex, the `ignore_merges` flag, and range tables for the Unicode letter, number and whitespace classes and the eight contraction letters.
- The Pretokenizer_Regex the file stores and the scanner must reproduce is, exactly: `(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+`. The engine tries the seven alternatives left to right at each position and takes the first that matches; the matched pieces are the pretokens and no input byte is dropped.
- `ignore_merges` is 1 for Llama 3: before running BPE on a pretoken, its whole byte string is looked up in the Sorted_Index, and if a Regular_Token has exactly those bytes, that one id is emitted and BPE is skipped for that pretoken.
- Special_Tokens never come out of BPE; no merge result is a Special_Token id. The chat template is built from the Special_Token ids directly.
- Reaching glibc is only through `cobol/platform.cob`; the FFI audit enforces this. Tokenizer_Init maps the file through `PF-MAP-FILE`/`PF-UNMAP-FILE` and calls no operating-system symbol directly. M4 touches no floating-point math, so it needs no BLAS.
- The Acceptance_Fixture `tests/fixtures/acceptance.json` pins the chat-formatted prompt, its 42 `prompt_ids`, the greedy `answer_ids`, the `date_string` "26 Jul 2024", and the tokenizer SHA-256. The M1 fixture `tests/fixtures/tokenizer-cases.json` holds 24 encode cases with their ids and pretoken boundaries across ASCII, Polish, emoji, whitespace, numbers, code, contractions and special-token categories.

Out of scope for M4: the COBOL transformer layer and the stacking of all 16 layers (M5); the generation loop, sampler and command line (M6); performance work (M7); and streaming output and the TUI (M8). M4 proves that COBOL turns the acceptance prompt into the fixture's 42 ids and turns ids back into bytes, and that it matches the reference tokenizer on the fixtures and a random sweep.

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step, already carrying the M1, M2 and M3 targets.
- **Tokenizer_File**: `models/cobotron/tokenizer.bin`, the converted tokenizer whose byte layout is `docs/tokenizer-format.md`.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`), the only program allowed to call glibc, exposing `PF-MAP-FILE` and `PF-UNMAP-FILE` among others.
- **Tokenizer_Init**: the new COBOL program `cobol/tokenizer-init.cob` (program-id `TOKENIZER-INIT`, data names prefixed `TK-`) that maps the Tokenizer_File through the Platform_Wrapper, validates it, and makes the mapping and its header available to the encoder, decoder and chat template. It calls no operating-system symbol directly.
- **Tokenizer_Encode**: the new COBOL program `cobol/tokenizer-encode.cob` (program-id `TOKENIZER-ENCODE`, data names prefixed `TK-`) that turns a UTF-8 byte string into a list of Regular_Token ids.
- **Tokenizer_Decode**: the new COBOL program `cobol/tokenizer-decode.cob` (program-id `TOKENIZER-DECODE`, data names prefixed `TK-`) that turns a single token id or a list of token ids into the bytes those ids stand for.
- **Chat_Template**: the M4 capability that assembles the Llama 3.2 Instruct prompt for a single user question as an ordered list of token ids, using the Special_Token ids and the pinned system date.
- **Load_Operation**: the Tokenizer_Init operation that maps and fully validates a Tokenizer_File given its path, leaving the file mapped and its header and tables available on success.
- **Unload_Operation**: the Tokenizer_Init operation that releases the mapping created by a matching successful Load_Operation.
- **Validation_Check**: one of the Tokenizer_Init checks. The first seven, in the fixed order the Tokenizer_Reader uses, are `magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`. M4 adds `sorted_index_order` (the Sorted_Index is strictly increasing under unsigned byte-wise comparison) and `class_tables` (the eleven class and contraction sections are present and each is internally ordered), run after `entry_counts`.
- **Tokenizer_Reader**: the existing Python reader `tools.tokenizer_format.open_tokenizer`, which maps and validates the Tokenizer_File and exposes its tables, the reference the COBOL checks mirror.
- **Regular_Token**: a token with id 0 to 127,999, whose bytes are stored in the file and may be any byte values, possibly partial UTF-8.
- **Special_Token**: a token with id 128,000 to 128,255, whose text is a literal UTF-8 string such as `<|begin_of_text|>` or `<|eot_id|>`, never produced by BPE.
- **Sorted_Index**: the file's list of all 128,000 Regular_Token ids ordered by their bytes under unsigned byte-wise comparison, used for byte-string-to-id lookup by binary search.
- **Byte_Table**: the file's 256-entry table mapping each byte value 0 to 255 to the id of the one-byte Regular_Token for that byte.
- **Merge_Table**: the file's list of merges, each entry a (left id, right id, rank, result id) tuple, sorted by (left id, right id) under unsigned comparison for binary search, as documented in `docs/tokenizer-format.md`. The rank is the zero-based position of the merge in the checkpoint's merge list; a lower rank means an earlier, higher-priority merge.
- **Merge_Priority**: the rule that decides which adjacent pair in a pretoken merges next. An adjacent pair is mergeable only when its (left id, right id) is present in the Merge_Table; among the mergeable pairs, the one with the lowest Merge_Table rank wins, the leftmost such pair winning a tie. The winning pair is replaced by that Merge_Table entry's result id. This is the Hugging Face BPE rule. The Sorted_Index is not consulted to choose merges.
- **BPE_Operation**: the encoding of one pretoken. If `ignore_merges` is 1 and the pretoken's whole byte string is a Regular_Token (found in the Sorted_Index), that one id is emitted and no merge step runs. Otherwise the pretoken is started as one single-byte token per byte (ids from the Byte_Table) and adjacent pairs are merged by Merge_Priority until no adjacent pair is present in the Merge_Table.
- **Pretokenizer**: the hand-written COBOL scanner that splits a UTF-8 code-point sequence into pretokens by reproducing the Pretokenizer_Regex, using the file's Unicode class and contraction tables and the literal code points CR (U+000D), LF (U+000A), space (U+0020) and apostrophe (U+0027).
- **Pretokenizer_Regex**: the pattern `(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+`, stored verbatim in the file's `regex` section, whose seven alternatives the Pretokenizer tries left to right.
- **Class_Table**: one of the file's `class_letter`, `class_number` and `class_whitespace` sections, each a head count followed by sorted non-overlapping code-point ranges, answering `\p{L}`, `\p{N}` and `\s` respectively.
- **Contraction_Table**: one of the file's eight `contraction_d`, `contraction_e`, `contraction_l`, `contraction_m`, `contraction_r`, `contraction_s`, `contraction_t`, `contraction_v` sections, each a head count followed by sorted ranges, giving the code points the `(?i:` contraction group matches for that letter.
- **UTF8_Decode**: the strict decoding of an input byte string into Unicode code points, rejecting overlong encodings, code points in the surrogate range U+D800 to U+DFFF, code points above U+10FFFF, and byte sequences that are truncated or otherwise not well-formed UTF-8.
- **Context_Budget**: the fixed limit of 2,048 token ids on the assembled chat prompt.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, holding the chat-formatted prompt, its 42 `prompt_ids`, the greedy `answer_ids`, the pinned `date_string` "26 Jul 2024", and the tool versions.
- **Tokenizer_Cases_Fixture**: `tests/fixtures/tokenizer-cases.json`, holding the 24 M1 encode cases with input text, expected ids and expected pretoken boundaries.
- **Reference_Tokenizer**: Hugging Face `tokenizers` version 0.21.0 loaded from the checkpoint's `tokenizer.json`, the reference the parity tests check COBOL against.
- **Result_Code**: the value a COBOL operation leaves in RETURN-CODE, drawn from a named set of codes. The design and copybook fix the exact integers; 0 is success and each error is a distinct small positive integer. The names are: `TK-OK` (0, success); `TK-ERR-IO` (the file could not be mapped or opened, that is `PF-MAP-FILE` failed); `TK-ERR-FORMAT` (a Validation_Check failed, with the failing named check also reported); `TK-ERR-NOT-INIT` (encode, decode or the chat template was called before a successful Load_Operation, or after an Unload_Operation); `TK-ERR-OUTPUT-SMALL` (the caller's output buffer for ids or bytes is too small to hold the result); `TK-ERR-BAD-UTF8` (the input is not well-formed UTF-8: overlong, surrogate, above U+10FFFF, or truncated); `TK-ERR-BAD-ID` (a decode id is outside 0 to 128,255); `TK-ERR-PIECE-TOO-LONG` (a pretoken exceeds the encoder's working-buffer bound); `TK-ERR-BAD-ARG` (a null pointer, a negative length, or another malformed argument); `TK-ERR-BUDGET` (the assembled chat prompt exceeds the 2,048-token Context_Budget).
- **Tokenizer_Test**: the COBOL test driver `tests/cobol/test-tokenizer.cob`, built to `build/test-tokenizer`, that exercises init, encode, decode and the chat template over the committed fixtures. On success it prints `TOKENIZER TESTS: all passed` and exits with status 0.
- **Parity_Test**: the Python test that encodes the Tokenizer_Cases_Fixture strings with the COBOL encoder and with the Reference_Tokenizer and requires id-for-id equality.
- **Sweep_Test**: the Python test that encodes a few hundred randomly generated strings with the COBOL encoder and with the Reference_Tokenizer and requires id-for-id equality.
- **Alternative_Probe_Test**: the test that encodes at least one dedicated probe string per Pretokenizer_Regex alternative with the COBOL encoder and the Reference_Tokenizer, so a divergence in the random sweep can be traced to the specific alternative whose probe fails.
- **Broken_File_Generator**: the Python program that writes Tokenizer_File copies under `build/`, each differing from a valid file by exactly one defect targeting one Validation_Check, for the refusal test; the copies are deleted after the refusal test runs.

## Requirements

### Requirement 1: Map the Tokenizer_File through the Platform_Wrapper

**User Story:** As the model runtime, I want Tokenizer_Init to map the tokenizer file through the existing platform wrapper, so that the tables are available through a pointer without being copied into COBOL storage and without the tokenizer touching glibc directly.

#### Acceptance Criteria

1. WHEN the Load_Operation is called with the path of a valid Tokenizer_File, THE Tokenizer_Init SHALL obtain the mapping by calling the `PF-MAP-FILE` entry of the Platform_Wrapper, passing the file's full byte length, and SHALL NOT call any operating-system or library symbol directly.
2. WHEN the Load_Operation maps the Tokenizer_File, THE Tokenizer_Init SHALL read the header, the sections, and every table through the returned pointer using `SET ADDRESS OF` a LINKAGE SECTION item, and SHALL NOT copy any section's data into WORKING-STORAGE.
3. IF the `PF-MAP-FILE` call reports failure for the given path, THEN THE Tokenizer_Init SHALL set the Result_Code to `TK-ERR-IO`, perform no Validation_Check, and leave the tokenizer state marked as not loaded.
4. WHEN the Unload_Operation is invoked after a successful Load_Operation, THE Tokenizer_Init SHALL release the mapping by calling the `PF-UNMAP-FILE` entry of the Platform_Wrapper with the exact pointer and byte length recorded by the matching Load_Operation.
5. IF the Unload_Operation is invoked when no matching successful Load_Operation is currently mapped, THEN THE Tokenizer_Init SHALL set the Result_Code to `TK-ERR-NOT-INIT` and SHALL NOT call `PF-UNMAP-FILE`.
6. IF Tokenizer_Encode, Tokenizer_Decode or the Chat_Template is invoked when no successful Load_Operation is currently mapped, THEN THE invoked program SHALL set the Result_Code to `TK-ERR-NOT-INIT`, produce no output, and SHALL NOT read the mapping.

### Requirement 2: Validate the Tokenizer_File header and sections

**User Story:** As the model runtime, I want Tokenizer_Init to validate the header and section layout before any table is trusted, so that a truncated, mislabeled or corrupt file is refused rather than read as garbage.

#### Acceptance Criteria

1. WHEN the Load_Operation runs, THE Tokenizer_Init SHALL run the Validation_Checks in the fixed order `magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`, `sorted_index_order`, `class_tables`, each assuming every earlier check passed, and SHALL stop at the first check that fails, running no later check.
2. IF the file is shorter than 8 bytes, OR the first 8 bytes of the file are not the ASCII bytes `COBOTTOK`, THEN THE Tokenizer_Init SHALL fail the `magic` check, set the Result_Code to `TK-ERR-FORMAT`, and name `magic` as the failing check.
3. IF the `format_version` field is not 1, THEN THE Tokenizer_Init SHALL fail the `format_version` check, set the Result_Code to `TK-ERR-FORMAT`, and name `format_version` as the failing check.
4. IF the file is shorter than 512 bytes, OR the `header_size` field is not 512, THEN THE Tokenizer_Init SHALL fail the `header_size` check, set the Result_Code to `TK-ERR-FORMAT`, and name `header_size` as the failing check.
5. IF the `file_size` field is not equal to the mapped length of the file, THEN THE Tokenizer_Init SHALL fail the `file_size` check, set the Result_Code to `TK-ERR-FORMAT`, and name `file_size` as the failing check.
6. IF any section's offset starts inside the 512-byte header, OR any section ends past the `file_size`, OR the last section does not end exactly at the `file_size`, THEN THE Tokenizer_Init SHALL fail the `section_bounds` check, set the Result_Code to `TK-ERR-FORMAT`, and name `section_bounds` as the failing check.
7. IF any two sections share a byte, OR the section offsets read in the fixed section order are not non-decreasing, THEN THE Tokenizer_Init SHALL fail the `section_overlap` check, set the Result_Code to `TK-ERR-FORMAT`, and name `section_overlap` as the failing check.
8. IF the `token_count` field is not 128,256, OR the `regular_count` field is not 128,000, OR the `special_count` field is not 256, OR any section's length does not equal its entry count times its entry size, THEN THE Tokenizer_Init SHALL fail the `entry_counts` check, set the Result_Code to `TK-ERR-FORMAT`, and name `entry_counts` as the failing check.
9. WHEN all nine Validation_Checks pass, THE Tokenizer_Init SHALL set the Result_Code to `TK-OK`, report no failing check, and mark the tokenizer state as loaded.

### Requirement 3: Validate the Sorted_Index order and the class tables

**User Story:** As the model runtime, I want Tokenizer_Init to confirm that the sorted index is actually sorted and that the Unicode tables are present and ordered, so that the encoder's binary searches and class lookups are safe to run.

#### Acceptance Criteria

1. WHEN the Load_Operation reaches the `sorted_index_order` check, THE Tokenizer_Init SHALL confirm that, for every adjacent pair of entries in the Sorted_Index, the earlier entry's Token_Bytes sort strictly before the later entry's Token_Bytes under unsigned byte-wise comparison with the shorter string first on a tie of the common prefix.
2. IF any adjacent pair in the Sorted_Index is out of that order, THEN THE Tokenizer_Init SHALL fail the `sorted_index_order` check, set the Result_Code to `TK-ERR-FORMAT`, name `sorted_index_order` as the failing check, and report the index of the first out-of-order entry.
3. WHEN the Load_Operation reaches the `class_tables` check, THE Tokenizer_Init SHALL confirm that each of the eleven Class_Table and Contraction_Table sections (`class_letter`, `class_number`, `class_whitespace`, `contraction_d`, `contraction_e`, `contraction_l`, `contraction_m`, `contraction_r`, `contraction_s`, `contraction_t`, `contraction_v`) is present and that within each section every range has its start no greater than its end and each range's start is greater than the previous range's end plus one.
4. IF any of the eleven sections is absent or has a range whose start exceeds its end or whose start is not greater than the previous range's end plus one, THEN THE Tokenizer_Init SHALL fail the `class_tables` check, set the Result_Code to `TK-ERR-FORMAT`, name `class_tables` as the failing check, and report which section and range index is at fault.
5. WHEN the `sorted_index_order` and `class_tables` checks pass, THE Tokenizer_Init SHALL make the Sorted_Index, the Byte_Table, the Class_Tables and the Contraction_Tables available to the encoder for lookups.

### Requirement 4: Decode input bytes strictly as UTF-8

**User Story:** As the model runtime, I want the encoder to decode its input strictly as UTF-8, so that malformed input is refused rather than turned into wrong tokens.

#### Acceptance Criteria

1. WHEN Tokenizer_Encode receives an input byte string, THE Tokenizer_Encode SHALL decode the bytes into a sequence of Unicode code points by the UTF8_Decode rules before pretokenizing.
2. IF the input contains an overlong encoding (a code point encoded in more bytes than the minimum), THEN THE Tokenizer_Encode SHALL set the Result_Code to `TK-ERR-BAD-UTF8`, produce no token ids, and report the byte offset of the offending sequence.
3. IF the input contains a byte sequence that decodes to a code point in the surrogate range U+D800 to U+DFFF or above U+10FFFF, THEN THE Tokenizer_Encode SHALL set the Result_Code to `TK-ERR-BAD-UTF8`, produce no token ids, and report the byte offset of the offending sequence.
4. IF the input ends in the middle of a multi-byte sequence, OR a continuation byte is missing or out of range, THEN THE Tokenizer_Encode SHALL set the Result_Code to `TK-ERR-BAD-UTF8`, produce no token ids, and report the byte offset of the offending sequence.
5. WHEN the input is well-formed UTF-8, THE Tokenizer_Encode SHALL decode every code point exactly once, preserving input order, and SHALL set the Result_Code to `TK-OK` for the decoding step.

### Requirement 5: Pretokenize by reproducing the regex with a hand-written scanner

**User Story:** As the model runtime, I want the pretokenizer to split text exactly as the Llama 3 regex does, without a regex engine, so that pretoken boundaries match the reference tokenizer.

#### Acceptance Criteria

1. THE Pretokenizer SHALL split a code-point sequence by trying the seven alternatives of the Pretokenizer_Regex at each position in the fixed order 1 through 7 and taking the first alternative that matches, consuming its matched code points as one pretoken, without using any regex engine.
2. WHEN the Pretokenizer tests an alternative that references `\p{L}`, `\p{N}` or `\s`, THE Pretokenizer SHALL decide membership by binary-searching the corresponding Class_Table for the last range whose start is at most the code point and treating the code point as a member when that range exists and the code point is at most its end, and SHALL treat `\S` and the negated classes as the complements of those memberships.
3. WHEN the Pretokenizer tests alternative 1, `(?i:'s|'t|'re|'ve|'m|'ll|'d)`, THE Pretokenizer SHALL match an apostrophe (U+0027) followed by the code points of one contraction (`s`, `t`, `re`, `ve`, `m`, `ll`, or `d`), each contraction letter matched through its Contraction_Table so that case folding matches the reference engine including U+017F for the letter `s`.
4. WHEN the Pretokenizer tests alternative 2, `[^\r\n\p{L}\p{N}]?\p{L}+`, THE Pretokenizer SHALL match an optional single leading code point that is not CR, not LF, not a letter and not a number, followed by one or more letters, consuming the letters maximally.
5. WHEN the Pretokenizer tests alternative 3, `\p{N}{1,3}`, THE Pretokenizer SHALL match one, two or three number code points, consuming at most three and no more even when further number code points follow.
6. WHEN the Pretokenizer tests alternative 4, ` ?[^\s\p{L}\p{N}]+[\r\n]*`, THE Pretokenizer SHALL match an optional single space (U+0020), then one or more code points that are not whitespace, not a letter and not a number, then zero or more CR or LF code points.
7. WHEN the Pretokenizer tests alternative 5, `\s*[\r\n]+`, THE Pretokenizer SHALL match zero or more whitespace code points ending in one or more CR (U+000D) or LF (U+000A) code points, and SHALL take this alternative before alternatives 6 and 7 whenever the whitespace run ends in CR or LF, so that `"a  \n  b"` splits as `["a", "  \n", " ", " b"]` and `"hello\r\nworld"` splits as `["hello", "\r\n", "world"]`.
8. WHEN the Pretokenizer tests alternative 6, `\s+(?!\S)`, THE Pretokenizer SHALL match a maximal run of whitespace code points EXCEPT that, when a non-whitespace code point follows the run, the Pretokenizer SHALL give back (leave unconsumed) the final whitespace code point of the run so that it attaches to the next pretoken, and when nothing follows the run (end of input) the Pretokenizer SHALL consume the entire run; this give-back behavior, verified against the pinned Reference_Tokenizer, splits `"   a"` as `["  ", " a"]`, `"a   b"` as `["a", "  ", " b"]`, `"a   "` (end of input) as `["a", "   "]`, and `"word    "` (end of input) as `["word", "    "]`.
9. WHEN alternatives 1 through 6 do not match at a position that begins a whitespace run, THE Pretokenizer SHALL match alternative 7, `\s+`, consuming the remaining whitespace run.
10. WHEN the Pretokenizer finishes, THE Pretokenizer SHALL have assigned every input code point to exactly one pretoken, dropping no input and producing the same pretoken boundaries as the `pretokens_hex` of each Tokenizer_Cases_Fixture case.

### Requirement 6: Encode each pretoken with byte-level BPE

**User Story:** As the model runtime, I want BPE run on each pretoken the tiktoken way, so that the ids match the reference tokenizer id for id.

#### Acceptance Criteria

1. WHERE `ignore_merges` is 1 and a pretoken's whole byte string is found in the Sorted_Index as a Regular_Token, THE BPE_Operation SHALL emit that single Regular_Token id for the pretoken and SHALL NOT run any merge step for it.
2. WHEN the BPE_Operation runs merges for a pretoken, THE BPE_Operation SHALL start the pretoken as one single-byte token per input byte, taking each id from the Byte_Table.
3. WHEN the BPE_Operation chooses the next merge, THE BPE_Operation SHALL treat an adjacent pair as mergeable only when its (left id, right id) is present in the Merge_Table, SHALL select among the mergeable pairs the one with the lowest Merge_Table rank, choosing the leftmost such pair on a tie, and SHALL replace that pair with that Merge_Table entry's result id.
4. WHEN no adjacent pair's (left id, right id) is present in the Merge_Table, THE BPE_Operation SHALL stop merging and emit the remaining ids in order as the pretoken's tokens.
5. WHEN the BPE_Operation looks up an adjacent pair in the Merge_Table, THE BPE_Operation SHALL binary-search the Merge_Table by (left id, right id), comparing left id first and right id only when the left ids are equal, so that the search returns the pair's rank and result id when present and reports absence otherwise.
6. WHEN Tokenizer_Encode looks up a whole pretoken's byte string in the Sorted_Index for the `ignore_merges` step or Tokenizer_Init validates the Sorted_Index order, THE lookup SHALL binary-search the Sorted_Index comparing the common prefix byte by byte as unsigned values and, on an equal prefix, comparing the lengths, so that a shorter string sorts before a longer one sharing its prefix; the Sorted_Index SHALL NOT be used to choose which adjacent pair merges.
7. WHEN Tokenizer_Encode finishes a well-formed input, THE Tokenizer_Encode SHALL produce the concatenation of each pretoken's ids in input order and set the Result_Code to `TK-OK`.
8. THE BPE_Operation SHALL choose merges by the Merge_Table rank rule because that is the Hugging Face BPE mechanism and matches the Reference_Tokenizer by construction; a Python check found that the lowest-result-id shortcut happened to agree with the rank rule over all 128,000 regular tokens plus 2,000 random pretokens with zero disagreements, but the rank rule is specified because it matches by construction rather than by that coincidence.

### Requirement 7: Never emit a Special_Token id from encoding text

**User Story:** As the model runtime, I want encoding of user text to never produce a special id, so that a user typing a special token string cannot inject a control token into the prompt.

#### Acceptance Criteria

1. THE Tokenizer_Encode SHALL emit only Regular_Token ids in the range 0 to 127,999 and SHALL NOT emit any Special_Token id in the range 128,000 to 128,255.
2. WHEN the input text contains a Special_Token literal such as `<|eot_id|>` or `<|begin_of_text|>`, THE Tokenizer_Encode SHALL encode that literal as the Regular_Token ids of its bytes through the ordinary Pretokenizer and BPE_Operation, producing the same ids the Reference_Tokenizer produces for that text with special-token splitting disabled.
3. WHEN Tokenizer_Encode processes the Tokenizer_Cases_Fixture `special-tokens` cases, THE Tokenizer_Encode SHALL produce ids id-for-id equal to those cases' expected ids, in which the special-token literals appear as their Regular_Token byte ids and not as Special_Token ids.

### Requirement 8: Decode token ids back to bytes

**User Story:** As the model runtime, I want a decoder that turns ids back into the exact bytes they stand for, so that generated tokens can be rendered and the round trip can be verified.

#### Acceptance Criteria

1. WHEN Tokenizer_Decode is given a single token id in the range 0 to 128,255, THE Tokenizer_Decode SHALL output the Token_Bytes the file stores for that id, byte for byte.
2. WHEN Tokenizer_Decode is given a list of token ids, THE Tokenizer_Decode SHALL output the concatenation of each id's Token_Bytes in list order with no separator added.
3. IF Tokenizer_Decode is given an id outside the range 0 to 128,255, THEN THE Tokenizer_Decode SHALL set the Result_Code to `TK-ERR-BAD-ID`, produce no output bytes, and report the offending id.
4. WHEN Tokenizer_Decode is given the ids produced by Tokenizer_Encode for a well-formed UTF-8 input that contains no Special_Token literal, THE Tokenizer_Decode SHALL output bytes identical to that input.
5. WHEN Tokenizer_Decode is given a Special_Token id, THE Tokenizer_Decode SHALL output that Special_Token's literal UTF-8 text as stored in the file.

### Requirement 9: Assemble the chat prompt with the pinned date

**User Story:** As the model runtime, I want the chat template to build the Llama 3.2 Instruct prompt as token ids with the fixture's date, so that the acceptance prompt reproduces the fixture's 42 ids exactly.

#### Acceptance Criteria

1. WHEN the Chat_Template is given a single user question as text, THE Chat_Template SHALL assemble the prompt token ids as the `<|begin_of_text|>` id, a system header block, a system message holding the pinned knowledge-cutoff and today-date text, the user header block with the question's encoded ids, and the assistant header block opening the reply, using the Special_Token ids directly from the file and the Tokenizer_Encode output for the message text.
2. THE Chat_Template SHALL use the system date exactly as the Acceptance_Fixture pins it, with today's date the string "26 Jul 2024" and the knowledge cutoff "December 2023", and SHALL NOT read the host clock.
3. WHEN the Chat_Template is given the question "What is the capital of Poland?", THE Chat_Template SHALL produce token ids equal, id for id and in order, to the 42 `prompt_ids` of the Acceptance_Fixture.
4. WHEN the Chat_Template encodes the user's question text, THE Chat_Template SHALL route that text through Tokenizer_Encode, so that any Special_Token literal in the question becomes Regular_Token ids and never a Special_Token id.
5. WHEN the Chat_Template emits a Special_Token id, THE Chat_Template SHALL take that id only from the file's Special_Token table and only at the template's own header, begin and end positions.

### Requirement 10: Enforce the context budget

**User Story:** As the model runtime, I want the chat template to check the 2048-token budget before emitting, so that an over-long prompt is refused rather than silently truncated.

#### Acceptance Criteria

1. WHEN the Chat_Template assembles a prompt, THE Chat_Template SHALL count the total token ids the assembled prompt would contain before returning any id to the caller.
2. IF the assembled prompt would contain more than 2,048 token ids, THEN THE Chat_Template SHALL set the Result_Code to `TK-ERR-BUDGET`, return no prompt ids, and report the required count and the Context_Budget.
3. WHEN the assembled prompt contains at most 2,048 token ids, THE Chat_Template SHALL return the full ordered list of prompt ids and set the Result_Code to `TK-OK`.

### Requirement 11: Parity with the Reference_Tokenizer on fixtures and a random sweep

**User Story:** As the developer, I want the COBOL encoder checked against Hugging Face tokenizers on the fixtures and on random strings, so that the milestone gate proves id-for-id parity.

#### Acceptance Criteria

1. WHEN the Parity_Test runs, THE Parity_Test SHALL encode every case of the Tokenizer_Cases_Fixture with the COBOL encoder and with the Reference_Tokenizer and SHALL pass only when the two id lists are equal, id for id and in order, for every case.
2. WHEN the Sweep_Test runs, THE Sweep_Test SHALL generate at least three hundred random strings spanning ASCII, multi-byte UTF-8, whitespace, digits and punctuation, encode each with the COBOL encoder and with the Reference_Tokenizer, and SHALL pass only when the two id lists are equal for every generated string.
3. WHEN the Sweep_Test generates its random strings, THE Sweep_Test SHALL include strings covering each of these categories: apostrophe contractions in mixed case including `'S`, `'Ll` and the long-s form `'ſ` (U+017F); mixes of CR, LF and CR-LF together with whitespace runs longer than four code points; runs of digits longer than three; Polish text with diacritics such as `ł`, `ą`, `ż` and `ś`; and emoji that are multi-byte and multi-code-point sequences.
4. WHEN the Sweep_Test generates its random strings, THE Sweep_Test SHALL use a fixed seed so that two runs generate the same strings and the test is reproducible.
5. WHEN the Alternative_Probe_Test runs, THE Alternative_Probe_Test SHALL encode at least one dedicated probe string that exercises each of the seven Pretokenizer_Regex alternatives in isolation with both the COBOL encoder and the Reference_Tokenizer, using `"it's"` and `"They'Ll"` for alternative 1, `"(hello"` for alternative 2, `"12"` and `"2024"` for alternative 3, `"!!!"` and `" ..."` for alternative 4, `"a  \n  b"` and `"hello\r\nworld"` for alternative 5, `"   a"` and `"a   b"` for alternative 6, and `"a   "` and `"word    "` for alternative 7, and SHALL report which alternative's probe diverged when the two id lists differ.
6. IF the COBOL encoder's ids differ from the Reference_Tokenizer's ids for any fixture case, generated string or alternative probe, THEN THE Parity_Test, Sweep_Test or Alternative_Probe_Test SHALL report the input, the expected ids and the COBOL ids, SHALL NOT pass, and SHALL exit with a non-zero status, and the developer SHALL fix the COBOL encoder rather than alter a fixture.
7. WHEN the Parity_Test, Sweep_Test and Alternative_Probe_Test compare ids, THE tests SHALL treat the Reference_Tokenizer output as correct and SHALL NOT adjust expected ids to match the COBOL output.

### Requirement 12: Byte-exact decode round trip

**User Story:** As the developer, I want the decode round trip checked byte for byte, so that the gate proves ids map back to the original bytes.

#### Acceptance Criteria

1. WHEN the Tokenizer_Test runs the round trip, THE Tokenizer_Test SHALL, for every Tokenizer_Cases_Fixture case whose text contains no Special_Token literal, encode the text and then decode the resulting ids and SHALL pass only when the decoded bytes equal the original input bytes exactly.
2. WHEN the Tokenizer_Test decodes the expected ids of a Tokenizer_Cases_Fixture case directly, THE Tokenizer_Test SHALL pass only when the decoded bytes equal that case's `text` bytes exactly.
3. IF any decoded byte string differs from the expected bytes, THEN THE Tokenizer_Test SHALL report the case, the expected bytes and the decoded bytes in hex, SHALL NOT emit its pass line, and SHALL exit with a non-zero status.

### Requirement 13: The acceptance prompt produces the fixture ids

**User Story:** As the developer, I want the acceptance prompt turned into the fixture's 42 ids in COBOL, so that the milestone gate's central claim is proven end to end.

#### Acceptance Criteria

1. WHEN the Tokenizer_Test builds the acceptance prompt, THE Tokenizer_Test SHALL load the committed Tokenizer_File through Tokenizer_Init, run the Chat_Template on the question "What is the capital of Poland?", and compare the produced ids against the 42 `prompt_ids` of the Acceptance_Fixture.
2. WHEN the produced ids equal the 42 `prompt_ids` id for id and in order, THE Tokenizer_Test SHALL count the acceptance-prompt check as passed.
3. IF the produced ids differ from the fixture `prompt_ids` in count or in any position, THEN THE Tokenizer_Test SHALL report the first differing position, the expected id and the produced id, SHALL NOT emit its pass line, and SHALL exit with a non-zero status.
4. WHEN the Python acceptance and parity test checks the loaded tokenizer, THE Python test SHALL compute the SHA-256 of the checkpoint's `tokenizer.json` and confirm it equals `checkpoint_sha256["tokenizer.json"]` in the Acceptance_Fixture (the value `6b9e4e7fb171f92fd137b777cc2714bf87d11576700a1dcd7a399e7bbe39537b`) before trusting the acceptance-prompt ids, while the COBOL Tokenizer_Test performs no hashing, so that the loaded `tokenizer.bin` is tied to the pinned source `tokenizer.json` through the M1 deterministic conversion.

### Requirement 14: Refuse every broken Tokenizer_File

**User Story:** As the developer, I want init to refuse any tokenizer file with a structural defect and name the failing check, so that a corrupt file can never be mistaken for a valid one.

#### Acceptance Criteria

1. WHEN the Broken_File_Generator runs, THE Broken_File_Generator SHALL write at least one defect file for each Validation_Check (`magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`, `sorted_index_order`, `class_tables`), producing at least nine defect files plus a `truncated` file shorter than the 512-byte header, for a total of at least ten files.
2. WHEN the Broken_File_Generator writes a defect file targeting a given Validation_Check, THE file SHALL differ from a valid Tokenizer_File by exactly one defect that violates that check's precondition while leaving every earlier check in the fixed order satisfiable.
3. WHEN the Broken_File_Generator writes a defect file targeting a Validation_Check, THE Broken_File_Generator SHALL produce a file that the Tokenizer_Reader rejects by naming that same check, so that the intended defect is confirmed before the COBOL Tokenizer_Init is tested against it.
4. IF the Load_Operation is called with any defect file, THEN THE Tokenizer_Init SHALL set the Result_Code to `TK-ERR-FORMAT`, name the first Validation_Check that failed in the fixed check order, and mark the tokenizer state as not loaded.
5. WHEN the broken-file refusal test finishes exercising Tokenizer_Init against the defect files, THE refusal test SHALL delete the generated defect files from `build/`, and SHALL NOT modify or overwrite the committed Tokenizer_File under `models/`.
6. WHEN the Broken_File_Generator is run two consecutive times from the same valid Tokenizer_File input, THE Broken_File_Generator SHALL produce byte-identical output files across both runs.

### Requirement 15: Building and running the M4 tests

**User Story:** As the developer, I want make targets that build and run the M4 tokenizer tests with the project's flags, so that the milestone gate is a small set of commands and nothing recompiles when its inputs are unchanged.

#### Acceptance Criteria

1. WHEN the Build_System builds the Tokenizer_Test, THE Build_System SHALL compile Tokenizer_Init, Tokenizer_Encode, Tokenizer_Decode, the Platform_Wrapper and the test driver with `cobc -x -free -fstatic-call`, with no C source file among the compiler inputs.
2. WHEN the M4 test target is built, THE Build_System SHALL recompile only the source files whose contents changed since the last build, and SHALL relink the test binary if and only if at least one of its inputs was recompiled, performing no relink when nothing was recompiled.
3. WHEN the M4 test target is invoked a second time with no source file changed since the previous successful build, THE Build_System SHALL perform zero compile and zero link steps and SHALL report that the targets are up to date.
4. IF compiling or linking any tokenizer program or the test driver fails, THEN THE Build_System SHALL print the cobc diagnostics to the error stream, SHALL NOT run the affected binary, SHALL leave no stale or partial binary a later run could execute, and SHALL exit with a non-zero status.
5. WHEN the M4 test target runs, THE Build_System SHALL run the Tokenizer_Test, the Parity_Test, the Sweep_Test and the broken-file refusal test, and SHALL exit with status 0 if and only if every one of these exited with status 0.
6. WHEN the Tokenizer_Test passes, THE Tokenizer_Test driver SHALL print `TOKENIZER TESTS: all passed` as its final line and exit with status 0.
7. WHEN a per-task test runs, THE Build_System SHALL keep each per-task test under one minute, reserving the full fixture parity run, the full random sweep and the acceptance-prompt check for the M4 checkpoint target and the final gate.
8. WHEN the full milestone gate runs, THE Build_System SHALL run the M1, M2, M3 and M4 suites and SHALL exit with status 0 if and only if all four suites exited with status 0.
