*> cobol/cobotron.cob (program-id COBOTRON, data prefix CB-)
*> The M6 run-unit main: the command-line front end. Task 4.1 covered
*> argument parsing, defaults, validation, and the --help / --version paths.
*> Task 4.2 added the model load and the prompt build: after a valid
*> non-help/version parse the CLI loads the tokenizer (TK-LOAD), then the
*> weights (WL-LOAD), then builds the RoPE tables (RP-INIT), then assembles
*> the prompt ids (TK-CHAT, or TK-CHAT-SYS with a --system message). Each
*> load/build failure writes a step-naming diagnostic to stderr and STOP RUNs
*> with code 1 (R4.5-R4.7).
*>
*> Task 4.3 adds the Generator. The Prefill_Phase (R5) resets the KV_Cache
*> once (KV-RESET), then runs one FW-TOKEN per prompt id at ascending
*> positions 0..P-1 without sampling, leaving CB-LOGITS holding the final
*> prompt position's logits. The Decode_Phase (R6, R10.2, R11) then loops:
*> SM-SAMPLE one id from CB-LOGITS; a Stop_Id {128001,128008,128009} ends
*> generation and is not emitted (R6.2); a -1 refusal writes a diagnostic and
*> STOP RUNs code 1 (R10.2); otherwise TK-DECODE the id, stream its UTF-8
*> bytes to stdout, PF-FLUSH, optionally write the id to stderr (--trace-ids),
*> then run one FW-TOKEN at the next position for the next logits (R6.1,
*> R6.6, R6.7). The single buffer CB-LOGITS is passed to both FW-TOKEN
*> (output) and SM-SAMPLE (input), so no logit vector is copied (R6.7).
*>
*> Task 4.4 finalizes the Decode_Phase ending conditions and adds the
*> phase timing and counts. The decode loop now ends on three conditions,
*> each tested before a step (so before sampling): the Max_Tokens bound
*> (R6.3), a Stop_Id having set CB-STOP (R6.2), and the context-limit guard
*> CB-PROMPT-COUNT + CB-EMITTED >= CB-CONTEXT, which stops before emitting a
*> token that would need a position index equal to the Context_Limit (R6.4).
*> PF-CLOCK is read into CB-T0/CB-T1 around the Prefill_Phase and
*> CB-T2/CB-T3 around the Decode_Phase (R12.2, R12.3); on a normal finish
*> REPORT-STATS writes the prompt id count, the emitted id count and the two
*> durations in seconds to stderr (R12.1, R12.4). The trace-ids wiring from
*> task 4.3 already satisfies R11.3 (write each emitted id) and R11.4 (write
*> nothing when the flag is absent).
*>
*> The seven forward-pass operators (RMSNORM, ROPE-INIT, ROPE, KV-CACHE,
*> ATTENTION, FFN, FORWARD), the pure-COBOL SAMPLER (SM-SEED / SM-SAMPLE),
*> the four M4 tokenizer programs, the M3 loader and the two FFI wrappers are
*> linked into build/cobotron by the Makefile; the Generator drives them by
*> ordinary COBOL CALL.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - Argv is read with ACCEPT ... FROM ARGUMENT-NUMBER (the count) and, after
*>    DISPLAY n UPON ARGUMENT-NUMBER, ACCEPT ... FROM ARGUMENT-VALUE (the n-th
*>    argument); this is GnuCOBOL's indexed command-line access.
*>  - FD, SIZE, VALUE (and ADDRESS/OFF) are COBOL reserved words, so every data
*>    name here carries the CB- prefix to avoid clashing with them.
*>  - Diagnostics, usage messages and the "arguments parsed" note go to stderr
*>    with DISPLAY ... UPON SYSERR; only --help / --version text uses a plain
*>    DISPLAY, which GnuCOBOL sends to stdout.
*>  - STOP RUN uses RETURN-CODE as the process exit status, so each path sets
*>    RETURN-CODE (0 success, 2 usage error) before STOP RUN.
*>  - A single character is tested for a decimal digit with the COBOL class test
*>    IF ref-mod(1:1) IS NUMERIC; FUNCTION NUMVAL / NUMVAL-F then convert the
*>    already-strict-checked digit string, because NUMVAL alone accepts commas
*>    and stray characters.
*>  - The length of an argument ignoring trailing spaces is found by reversing
*>    the fixed buffer and counting leading spaces with INSPECT ... TALLYING.
*>  - Caller-side mirrors: the tokenizer entries' argument records live in
*>    tokenizer.cpy's LINKAGE SECTION (they are the entries' own parameters),
*>    so this caller declares matching CB- records in WORKING-STORAGE to pass
*>    BY REFERENCE (the split tok-cli uses); the loader args come from COPY
*>    "weight-loader.cpy" and the forward args from COPY "forward.cpy", both
*>    plain WORKING-STORAGE record copybooks (no LINKAGE header).
*>  - No SET ADDRESS OF is needed for the weights here: WL-LOAD maps the file
*>    and keeps the mapping pointer in its own storage, handing tensor pointers
*>    out internally to the forward pass, so this program never overlays the
*>    mapped bytes itself.
*>  - A C open() needs a NUL-terminated path, so each path is copied into a
*>    LOW-VALUES-filled buffer (STRING leaves the bytes past the path as NUL)
*>    and its ADDRESS handed to the loader entry.
*>  - The emitted token's bytes are streamed with DISPLAY ref-mod
*>    WITH NO ADVANCING, COBOL's write with no line terminator, so the whole
*>    stdout byte stream equals the decoder output with nothing added; the M2
*>    PF-FLUSH wrapper (no arguments; it does fflush(NULL) internally) is then
*>    CALLed because DISPLAY output to a pipe or file is buffered and must
*>    appear before the next, slow forward pass runs.
*>  - A Stop_Id is detected by a three-way OR of equality tests against
*>    128001, 128008 and 128009 (the generation_config stop set).
*>  - CB-LOGITS, one 128256-COMP-1 buffer, is passed by position as FW-TOKEN's
*>    output argument and SM-SAMPLE's input argument, so the logit vector is
*>    reused in place and never copied between the forward and the sample.
*>  - EXIT PARAGRAPH leaves the decode step early on a Stop_Id, so the
*>    PERFORM ... UNTIL that drives it re-checks the end condition and stops.
IDENTIFICATION DIVISION.
PROGRAM-ID. COBOTRON.

DATA DIVISION.
WORKING-STORAGE SECTION.

78  CB-VERSION              VALUE "0.6.0".

*> ---- CLI configuration record (every flag with its default, R1.5) ----
01  CB-CONFIG.
    05  CB-WEIGHTS-PATH   PIC X(4096) VALUE "models/cobotron/weights.bin".
    05  CB-TOKENIZER-PATH PIC X(4096) VALUE "models/cobotron/tokenizer.bin".
    05  CB-PROMPT         PIC X(8192).
    05  CB-PROMPT-LEN     BINARY-LONG VALUE 0.
    05  CB-SYSTEM         PIC X(8192).
    05  CB-SYSTEM-LEN     BINARY-LONG VALUE 0.
    05  CB-MAX-TOKENS     BINARY-LONG VALUE 1800.
    05  CB-CONTEXT        BINARY-LONG VALUE 2048.
    05  CB-SEED           BINARY-LONG VALUE 42.
    05  CB-TOP-K          BINARY-LONG VALUE 0.
    05  CB-TOP-P          COMP-2 VALUE 1.0.
    05  CB-TEMPERATURE    COMP-2 VALUE 1.0.
    05  CB-MODE           BINARY-LONG VALUE 0.
    *> presence flags ("Y"/"N") for defaults, conflicts, requirements:
    05  CB-HAS-PROMPT     PIC X VALUE "N".
    05  CB-HAS-SYSTEM     PIC X VALUE "N".
    05  CB-HAS-GREEDY     PIC X VALUE "N".
    05  CB-HAS-TEMP       PIC X VALUE "N".
    05  CB-HAS-TOPK       PIC X VALUE "N".
    05  CB-HAS-TOPP       PIC X VALUE "N".
    05  CB-HAS-MAXTOK     PIC X VALUE "N".
    05  CB-HAS-CONTEXT    PIC X VALUE "N".
    05  CB-HAS-SEED       PIC X VALUE "N".
    05  CB-HAS-TRACE      PIC X VALUE "N".
    05  CB-HAS-NO-TUI     PIC X VALUE "N".
    05  CB-HAS-HELP       PIC X VALUE "N".
    05  CB-HAS-VERSION    PIC X VALUE "N".

*> raw (unvalidated) numeric / decimal flag values, kept for a post-scan check
01  CB-RAW-MAXTOK         PIC X(8192).
01  CB-RAW-CONTEXT        PIC X(8192).
01  CB-RAW-SEED           PIC X(8192).
01  CB-RAW-TOPK           PIC X(8192).
01  CB-RAW-TEMP           PIC X(8192).
01  CB-RAW-TOPP           PIC X(8192).

*> ---- scan control --------------------------------------------------
01  CB-ARGC               BINARY-LONG.
01  CB-I                  BINARY-LONG.
01  CB-NEXT               BINARY-LONG.
01  CB-ARGNO              PIC 9(9).
01  CB-ARG                PIC X(8192).
01  CB-ARGVAL             PIC X(8192).
01  CB-CUR-FLAG           PIC X(16).
01  CB-GOT-VALUE          PIC X VALUE "N".
01  CB-FAULT              PIC X VALUE "N".
01  CB-FAULT-MSG          PIC X(256).

*> ---- numeric / decimal validation scratch --------------------------
01  CB-VSTR               PIC X(8192).
01  CB-REV                PIC X(8192).
01  CB-TRAIL              BINARY-LONG.
01  CB-LEN                BINARY-LONG.
01  CB-START              BINARY-LONG.
01  CB-P                  BINARY-LONG.
01  CB-DIGITS             BINARY-LONG.
01  CB-DOTS               BINARY-LONG.
01  CB-OK                 PIC X.
01  CB-IVAL               BINARY-DOUBLE.
01  CB-DVAL               COMP-2.

*> ---- model load + prompt build (task 4.2) --------------------------
*> Result-code holder for each CALL, and edited fields that render an id
*> count / the Context_Limit into a diagnostic. A BINARY-LONG is moved to a
*> numeric-edited picture (leading zeros suppressed to spaces) then to a
*> PIC X so FUNCTION TRIM can drop the padding to a bare decimal.
01  CB-RC                 BINARY-LONG.
01  CB-NUM-ED             PIC -(9)9.
01  CB-NUM-TXT1           PIC X(12).
01  CB-NUM-TXT2           PIC X(12).

*> NUL-terminated copies of the two model paths (the C open() needs a NUL
*> terminator); their ADDRESS is handed to the loader entries.
01  CB-TK-PATHBUF         PIC X(4097).
01  CB-TK-PATH-PTR        USAGE POINTER.
01  CB-WT-PATHBUF         PIC X(4097).

*> Caller-side mirror of the tokenizer.cpy TK-* layouts the Generator needs
*> (TK-LOAD's diagnostics and the TK-CHAT / TK-CHAT-SYS prompt-build
*> arguments). A caller must own real WORKING-STORAGE to pass BY REFERENCE,
*> so these mirror the entries' LINKAGE records byte-for-byte.
01  CB-TK-DIAG.
    05  CB-TK-DIAG-CHECK    PIC X(20).
    05  CB-TK-DIAG-SECTION  PIC X(20).
    05  CB-TK-DIAG-INDEX    BINARY-LONG.
01  CB-CHAT-Q             PIC X(1048576).
01  CB-CHAT-Q-LEN         BINARY-LONG.
01  CB-CHAT-SYS           PIC X(1048576).
01  CB-CHAT-SYS-LEN       BINARY-LONG.
01  CB-CHAT-CAP           BINARY-LONG.
01  CB-CHAT-DIAG.
    05  CB-CHAT-REQUIRED    BINARY-LONG.
    05  CB-CHAT-BUDGET      BINARY-LONG.

*> Generator state (design "Generator state"): the prompt ids TK-CHAT /
*> TK-CHAT-SYS produce and their count P. The forward pass (tasks 4.3-4.4)
*> reuses these; task 4.2 only fills and bounds-checks them.
01  CB-PROMPT-IDS.
    05  CB-PROMPT-ID      BINARY-LONG OCCURS 2048.
01  CB-PROMPT-COUNT       BINARY-LONG.

*> ---- Generator state (task 4.3; design "Generator state") ----------
*> CB-POS is the current forward position, CB-IDX the 1-based prompt-id
*> subscript, CB-EMITTED the emitted-id count, CB-STOP "Y" once a Stop_Id
*> has ended generation. CB-LOGITS is the single reused 128256-COMP-1 logit
*> buffer: FW-TOKEN writes it (its FW-LOGITS output) and SM-SAMPLE reads it
*> (its SM-LOGITS input), passed by position to both, so no logit vector is
*> ever copied (R6.7).
01  CB-POS                BINARY-LONG.
01  CB-IDX                BINARY-LONG.
01  CB-EMITTED            BINARY-LONG VALUE 0.
01  CB-STOP               PIC X VALUE "N".
01  CB-LOGITS.
    05  CB-LOGITS-EL      COMP-1 OCCURS 128256.

*> ---- phase timing (task 4.4; R12) ----------------------------------
*> Four monotonic clock readings in seconds: CB-T0/CB-T1 bracket the
*> Prefill_Phase, CB-T2/CB-T3 the Decode_Phase. PF-CLOCK writes
*> tv_sec + tv_nsec/1e9 (a C double) into its COMP-2 out parameter, so each
*> reading is a COMP-2 here. CB-DUR holds a computed difference; CB-SEC-ED
*> renders it to a fixed base-ten decimal (leading zeros suppressed to
*> spaces, with the units digit always shown so a value below 1 keeps its
*> leading "0.") and CB-SEC-TXT lets FUNCTION TRIM drop the padding before
*> the DISPLAY.
01  CB-T0                 COMP-2.
01  CB-T1                 COMP-2.
01  CB-T2                 COMP-2.
01  CB-T3                 COMP-2.
01  CB-DUR                COMP-2.
01  CB-SEC-ED             PIC -(7)9.9(6).
01  CB-SEC-TXT            PIC X(20).

*> Caller-side mirror of tokenizer.cpy's TK-DECODE layout: the Generator
*> decodes one emitted id at a time while streaming. TK-DECODE lays its
*> LINKAGE records over these bytes by position. CB-DEC-OUT is the decoder's
*> 64 KiB output width; CB-DEC-ID need only hold the single id, so a small
*> OCCURS suffices.
01  CB-DEC-IDS.
    05  CB-DEC-ID         BINARY-LONG OCCURS 16.
01  CB-DEC-COUNT          BINARY-LONG.
01  CB-DEC-OUT            PIC X(65536).
01  CB-DEC-CAP            BINARY-LONG.
01  CB-DEC-LEN            BINARY-LONG.
01  CB-DEC-DIAG.
    05  CB-DEC-BAD-ID     BINARY-LONG.

*> Caller-side argument records for the loader, forward-pass and sampler
*> entries. weight-loader.cpy supplies WL-PATH-PTR / WL-DIAG for the WL-LOAD
*> call (R4.5 reads WL-DIAG-CHECK); forward.cpy supplies the FW-/KV-/RN-/
*> RP-/AT-/FN- records the Generator's KV-RESET and FW-TOKEN calls use;
*> sampler.cpy supplies SM-SEED-VALUE, SM-PARAMS and SM-RESULT for the
*> SM-SEED / SM-SAMPLE calls. All three are plain WORKING-STORAGE record
*> descriptions (no LINKAGE header), so they sit at the end of this section.
    COPY "forward.cpy".
    COPY "weight-loader.cpy".
    COPY "sampler.cpy".

PROCEDURE DIVISION.
MAIN.
    PERFORM SCAN-ARGS

    *> --help / --version short-circuit before any validation or load
    *> (R3). --help wins when both are present (R3.3); both are exempt
    *> from the --prompt requirement (R3.4).
    IF CB-HAS-HELP = "Y"
        PERFORM PRINT-HELP
        MOVE 0 TO RETURN-CODE
        STOP RUN
    END-IF
    IF CB-HAS-VERSION = "Y"
        PERFORM PRINT-VERSION
        MOVE 0 TO RETURN-CODE
        STOP RUN
    END-IF

    *> A structural scan fault (unknown flag, or a value flag with no value)
    *> was recorded during the scan (R2.1, R2.2).
    IF CB-FAULT = "Y"
        PERFORM FAIL-WITH-MSG
    END-IF

    *> Strict format + range checks for each present numeric / decimal flag
    *> (R2.3-R2.10). Each paragraph exits the program with code 2 on failure.
    IF CB-HAS-MAXTOK = "Y"
        PERFORM CHECK-MAXTOK
    END-IF
    IF CB-HAS-TOPK = "Y"
        PERFORM CHECK-TOPK
    END-IF
    IF CB-HAS-SEED = "Y"
        PERFORM CHECK-SEED
    END-IF
    IF CB-HAS-CONTEXT = "Y"
        PERFORM CHECK-CONTEXT
    END-IF
    IF CB-HAS-TEMP = "Y"
        PERFORM CHECK-TEMP
    END-IF
    IF CB-HAS-TOPP = "Y"
        PERFORM CHECK-TOPP
    END-IF

    *> Cross-flag conflicts (R2.11, R2.12) then the --prompt requirement (R2.13).
    PERFORM CHECK-CONFLICTS
    IF CB-HAS-PROMPT = "N"
        PERFORM FAIL-NO-PROMPT
    END-IF

    *> --temperature present selects Temperature_Sampling (R8); otherwise the
    *> mode stays Greedy_Sampling (R1.8).
    IF CB-HAS-TEMP = "Y"
        MOVE 1 TO CB-MODE
    ELSE
        MOVE 0 TO CB-MODE
    END-IF

    PERFORM VALID-PARSE
    STOP RUN.

*> ---- single argv scan (R1.1-R1.4) ----------------------------------
SCAN-ARGS.
    ACCEPT CB-ARGC FROM ARGUMENT-NUMBER
    PERFORM VARYING CB-I FROM 1 BY 1 UNTIL CB-I > CB-ARGC
        MOVE CB-I TO CB-ARGNO
        DISPLAY CB-ARGNO UPON ARGUMENT-NUMBER
        ACCEPT CB-ARG FROM ARGUMENT-VALUE
        EVALUATE CB-ARG
            WHEN "--weights"
                MOVE "--weights" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-WEIGHTS-PATH
                END-IF
            WHEN "--tokenizer"
                MOVE "--tokenizer" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-TOKENIZER-PATH
                END-IF
            WHEN "--prompt"
                MOVE "--prompt" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-PROMPT
                    MOVE CB-ARGVAL TO CB-VSTR
                    PERFORM TRIM-LEN
                    MOVE CB-LEN TO CB-PROMPT-LEN
                    MOVE "Y" TO CB-HAS-PROMPT
                END-IF
            WHEN "--system"
                MOVE "--system" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-SYSTEM
                    MOVE CB-ARGVAL TO CB-VSTR
                    PERFORM TRIM-LEN
                    MOVE CB-LEN TO CB-SYSTEM-LEN
                    MOVE "Y" TO CB-HAS-SYSTEM
                END-IF
            WHEN "--max-tokens"
                MOVE "--max-tokens" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-MAXTOK
                    MOVE "Y" TO CB-HAS-MAXTOK
                END-IF
            WHEN "--context"
                MOVE "--context" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-CONTEXT
                    MOVE "Y" TO CB-HAS-CONTEXT
                END-IF
            WHEN "--seed"
                MOVE "--seed" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-SEED
                    MOVE "Y" TO CB-HAS-SEED
                END-IF
            WHEN "--top-k"
                MOVE "--top-k" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-TOPK
                    MOVE "Y" TO CB-HAS-TOPK
                END-IF
            WHEN "--top-p"
                MOVE "--top-p" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-TOPP
                    MOVE "Y" TO CB-HAS-TOPP
                END-IF
            WHEN "--temperature"
                MOVE "--temperature" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-TEMP
                    MOVE "Y" TO CB-HAS-TEMP
                END-IF
            WHEN "--greedy"
                MOVE "Y" TO CB-HAS-GREEDY
            WHEN "--trace-ids"
                MOVE "Y" TO CB-HAS-TRACE
            WHEN "--no-tui"
                MOVE "Y" TO CB-HAS-NO-TUI
            WHEN "--version"
                MOVE "Y" TO CB-HAS-VERSION
            WHEN "--help"
                MOVE "Y" TO CB-HAS-HELP
            WHEN OTHER
                PERFORM RECORD-UNKNOWN
        END-EVALUATE
    END-PERFORM.

*> Read the value that follows a value-taking flag (R1.2). A flag that is the
*> last argument, or is followed by a --prefixed token rather than a value, is
*> a usage fault (R2.2); the next token is then left for the scan to reclassify.
GET-VALUE.
    MOVE "N" TO CB-GOT-VALUE
    COMPUTE CB-NEXT = CB-I + 1
    IF CB-NEXT > CB-ARGC
        PERFORM RECORD-MISSING-VALUE
        EXIT PARAGRAPH
    END-IF
    MOVE CB-NEXT TO CB-ARGNO
    DISPLAY CB-ARGNO UPON ARGUMENT-NUMBER
    ACCEPT CB-ARGVAL FROM ARGUMENT-VALUE
    IF CB-ARGVAL (1:2) = "--"
        PERFORM RECORD-MISSING-VALUE
        EXIT PARAGRAPH
    END-IF
    MOVE "Y" TO CB-GOT-VALUE
    MOVE CB-NEXT TO CB-I.

RECORD-MISSING-VALUE.
    IF CB-FAULT = "N"
        MOVE "Y" TO CB-FAULT
        STRING "cobotron: flag " DELIMITED BY SIZE
               FUNCTION TRIM (CB-CUR-FLAG) DELIMITED BY SIZE
               " requires a value" DELIMITED BY SIZE
               INTO CB-FAULT-MSG
        END-STRING
    END-IF.

RECORD-UNKNOWN.
    IF CB-FAULT = "N"
        MOVE "Y" TO CB-FAULT
        STRING "cobotron: unknown flag '" DELIMITED BY SIZE
               FUNCTION TRIM (CB-ARG) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE
               INTO CB-FAULT-MSG
        END-STRING
    END-IF.

*> ---- per-flag validation (R2.3-R2.10) ------------------------------
CHECK-MAXTOK.
    MOVE CB-RAW-MAXTOK TO CB-VSTR
    PERFORM VALIDATE-INT
    IF CB-OK = "N"
        STRING "cobotron: --max-tokens requires a base-ten integer, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-MAXTOK) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-IVAL < 1
        MOVE "cobotron: --max-tokens must be 1 or greater" TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-IVAL TO CB-MAX-TOKENS.

CHECK-TOPK.
    MOVE CB-RAW-TOPK TO CB-VSTR
    PERFORM VALIDATE-INT
    IF CB-OK = "N"
        STRING "cobotron: --top-k requires a base-ten integer, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-TOPK) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-IVAL < 0
        MOVE "cobotron: --top-k must be 0 or greater" TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-IVAL TO CB-TOP-K.

CHECK-SEED.
    MOVE CB-RAW-SEED TO CB-VSTR
    PERFORM VALIDATE-INT
    IF CB-OK = "N"
        STRING "cobotron: --seed requires a base-ten integer, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-SEED) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-IVAL < 0
        MOVE "cobotron: --seed must be 0 or greater" TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-IVAL TO CB-SEED.

CHECK-CONTEXT.
    MOVE CB-RAW-CONTEXT TO CB-VSTR
    PERFORM VALIDATE-INT
    IF CB-OK = "N"
        STRING "cobotron: --context requires a base-ten integer, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-CONTEXT) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-IVAL < 1 OR CB-IVAL > 2048
        MOVE "cobotron: --context must be between 1 and 2048"
             TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-IVAL TO CB-CONTEXT.

CHECK-TEMP.
    MOVE CB-RAW-TEMP TO CB-VSTR
    PERFORM VALIDATE-DEC
    IF CB-OK = "N"
        STRING "cobotron: --temperature requires a decimal number, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-TEMP) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-DVAL <= 0
        MOVE "cobotron: --temperature must be greater than 0"
             TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-DVAL TO CB-TEMPERATURE.

CHECK-TOPP.
    MOVE CB-RAW-TOPP TO CB-VSTR
    PERFORM VALIDATE-DEC
    IF CB-OK = "N"
        STRING "cobotron: --top-p requires a decimal number, got '"
               DELIMITED BY SIZE
               FUNCTION TRIM (CB-RAW-TOPP) DELIMITED BY SIZE
               "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
        END-STRING
        PERFORM FAIL-WITH-MSG
    END-IF
    IF CB-DVAL <= 0 OR CB-DVAL > 1
        MOVE "cobotron: --top-p must be greater than 0 and at most 1"
             TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    MOVE CB-DVAL TO CB-TOP-P.

*> ---- cross-flag conflicts (R2.11, R2.12) ---------------------------
CHECK-CONFLICTS.
    IF CB-HAS-GREEDY = "Y"
       AND (CB-HAS-TEMP = "Y" OR CB-HAS-TOPK = "Y" OR CB-HAS-TOPP = "Y")
        MOVE "cobotron: --greedy cannot be combined with --temperature, --top-k or --top-p"
             TO CB-FAULT-MSG
        PERFORM FAIL-WITH-MSG
    END-IF
    IF (CB-HAS-TOPK = "Y" OR CB-HAS-TOPP = "Y") AND CB-HAS-TEMP = "N"
        IF CB-HAS-TOPK = "Y"
            MOVE "cobotron: --top-k requires --temperature" TO CB-FAULT-MSG
        ELSE
            MOVE "cobotron: --top-p requires --temperature" TO CB-FAULT-MSG
        END-IF
        PERFORM FAIL-WITH-MSG
    END-IF.

*> ---- strict base-ten integer check: optional sign then digits only -
VALIDATE-INT.
    MOVE "N" TO CB-OK
    PERFORM TRIM-LEN
    IF CB-LEN = 0
        EXIT PARAGRAPH
    END-IF
    MOVE 1 TO CB-START
    IF CB-VSTR (1:1) = "-" OR CB-VSTR (1:1) = "+"
        MOVE 2 TO CB-START
    END-IF
    IF CB-START > CB-LEN
        EXIT PARAGRAPH
    END-IF
    MOVE "Y" TO CB-OK
    PERFORM VARYING CB-P FROM CB-START BY 1 UNTIL CB-P > CB-LEN
        IF CB-VSTR (CB-P:1) IS NOT NUMERIC
            MOVE "N" TO CB-OK
        END-IF
    END-PERFORM
    IF CB-OK = "Y"
        COMPUTE CB-IVAL = FUNCTION NUMVAL (CB-VSTR (1:CB-LEN))
    END-IF.

*> ---- strict decimal check: optional sign, digits, at most one point -
VALIDATE-DEC.
    MOVE "N" TO CB-OK
    PERFORM TRIM-LEN
    IF CB-LEN = 0
        EXIT PARAGRAPH
    END-IF
    MOVE 1 TO CB-START
    IF CB-VSTR (1:1) = "-" OR CB-VSTR (1:1) = "+"
        MOVE 2 TO CB-START
    END-IF
    MOVE 0 TO CB-DIGITS
    MOVE 0 TO CB-DOTS
    MOVE "Y" TO CB-OK
    PERFORM VARYING CB-P FROM CB-START BY 1 UNTIL CB-P > CB-LEN
        IF CB-VSTR (CB-P:1) IS NUMERIC
            ADD 1 TO CB-DIGITS
        ELSE
            IF CB-VSTR (CB-P:1) = "."
                ADD 1 TO CB-DOTS
            ELSE
                MOVE "N" TO CB-OK
            END-IF
        END-IF
    END-PERFORM
    IF CB-DOTS > 1
        MOVE "N" TO CB-OK
    END-IF
    IF CB-DIGITS < 1
        MOVE "N" TO CB-OK
    END-IF
    IF CB-OK = "Y"
        COMPUTE CB-DVAL = FUNCTION NUMVAL-F (CB-VSTR (1:CB-LEN))
    END-IF.

*> Length of CB-VSTR ignoring trailing spaces (reverse, count leading spaces).
TRIM-LEN.
    MOVE 0 TO CB-TRAIL
    MOVE FUNCTION REVERSE (CB-VSTR) TO CB-REV
    INSPECT CB-REV TALLYING CB-TRAIL FOR LEADING SPACE
    COMPUTE CB-LEN = LENGTH OF CB-VSTR - CB-TRAIL.

*> ---- usage / diagnostic exits (R2.14) ------------------------------
FAIL-WITH-MSG.
    DISPLAY FUNCTION TRIM (CB-FAULT-MSG) UPON SYSERR
    PERFORM PRINT-TRY
    MOVE 2 TO RETURN-CODE
    STOP RUN.

FAIL-NO-PROMPT.
    MOVE "cobotron: one of --prompt, --help or --version is required"
         TO CB-FAULT-MSG
    PERFORM FAIL-WITH-MSG.

PRINT-TRY.
    DISPLAY "Try 'cobotron --help' for the list of options." UPON SYSERR.

*> ---- --help (R3.1) : program name + every flag, purpose and default -
PRINT-HELP.
    DISPLAY "COBOTRON " CB-VERSION
            " - Llama 3.2 1B Instruct inference in COBOL"
    DISPLAY "Usage: cobotron --prompt TEXT [options]"
    DISPLAY " "
    DISPLAY "Options:"
    DISPLAY "  --prompt TEXT       user question to answer "
            "(required unless --help/--version)"
    DISPLAY "  --system TEXT       system message "
            "(default: built-in Llama system prompt)"
    DISPLAY "  --weights PATH      weight file "
            "(default models/cobotron/weights.bin)"
    DISPLAY "  --tokenizer PATH    tokenizer file "
            "(default models/cobotron/tokenizer.bin)"
    DISPLAY "  --max-tokens N      maximum tokens to generate (default 1800)"
    DISPLAY "  --context N         maximum sequence length 1..2048 "
            "(default 2048)"
    DISPLAY "  --greedy            greedy decoding (the default sampling mode)"
    DISPLAY "  --temperature X     sample with temperature X > 0 "
            "(enables sampling)"
    DISPLAY "  --top-k N           keep the N highest-probability tokens "
            "(default 0 = off; needs --temperature)"
    DISPLAY "  --top-p X           nucleus threshold 0 < X <= 1 "
            "(default 1.0 = off; needs --temperature)"
    DISPLAY "  --seed N            PRNG seed for sampling (default 42)"
    DISPLAY "  --trace-ids         print each emitted token id to stderr"
    DISPLAY "  --no-tui            plain-text streaming (TUI deferred to M8)"
    DISPLAY "  --version           print version and exit"
    DISPLAY "  --help              print this help and exit".

*> ---- --version (R3.2) : one program + version line -----------------
PRINT-VERSION.
    DISPLAY "COBOTRON version " CB-VERSION.

*> ---- valid non-help/version parse: load, build the prompt, generate -
*> Order per design: TK-LOAD, then WL-LOAD, then RP-INIT, then build the
*> prompt ids. Any load/build failure STOP RUNs with code 1 inside its own
*> paragraph; R4.7 (prompt count >= Context_Limit) is checked after the
*> prompt is built. GENERATE-ANSWER then runs the Prefill_Phase and the
*> Decode_Phase; a normal end returns here and MAIN's STOP RUN exits 0
*> (R6.5), while a degenerate-logits refusal or an operator failure STOP RUNs
*> with code 1 from inside the Generator. (The paragraph is GENERATE-ANSWER,
*> not GENERATE, because bare GENERATE is a COBOL reserved word.)
VALID-PARSE.
    PERFORM LOAD-TOKENIZER
    PERFORM LOAD-WEIGHTS
    PERFORM INIT-ROPE
    PERFORM BUILD-PROMPT
    PERFORM GENERATE-ANSWER
    MOVE 0 TO RETURN-CODE.

*> ---- TK-LOAD the --tokenizer path (R4.1); failure -> code 1 (R4.5) -
*> TK-ERR-FORMAT (2) names the failing validation check in CB-TK-DIAG-CHECK;
*> any other code is an I/O / not-found failure, so the path is named.
LOAD-TOKENIZER.
    MOVE LOW-VALUES TO CB-TK-PATHBUF
    STRING FUNCTION TRIM (CB-TOKENIZER-PATH) DELIMITED BY SIZE
           INTO CB-TK-PATHBUF
    END-STRING
    SET CB-TK-PATH-PTR TO ADDRESS OF CB-TK-PATHBUF
    CALL "TK-LOAD" USING CB-TK-PATH-PTR CB-TK-DIAG
    END-CALL
    MOVE RETURN-CODE TO CB-RC
    IF CB-RC NOT = 0
        IF CB-RC = 2
            DISPLAY "cobotron: tokenizer load failed: format check '"
                    FUNCTION TRIM (CB-TK-DIAG-CHECK) "'" UPON SYSERR
        ELSE
            DISPLAY "cobotron: tokenizer load failed: cannot read '"
                    FUNCTION TRIM (CB-TOKENIZER-PATH) "'" UPON SYSERR
        END-IF
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.

*> ---- WL-LOAD + validate the --weights path (R4.1); failure -> code 1 -
*> WL-LOAD returns -1 on any failure. A format check leaves its name in
*> WL-DIAG-CHECK (R4.5 "the loader's failing-check name"); an open/map
*> failure leaves WL-DIAG-CHECK blank, so the path is named instead.
LOAD-WEIGHTS.
    MOVE LOW-VALUES TO CB-WT-PATHBUF
    STRING FUNCTION TRIM (CB-WEIGHTS-PATH) DELIMITED BY SIZE
           INTO CB-WT-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF CB-WT-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    MOVE RETURN-CODE TO CB-RC
    IF CB-RC NOT = 0
        IF WL-DIAG-CHECK = SPACES
            DISPLAY "cobotron: weight load failed: cannot open or map '"
                    FUNCTION TRIM (CB-WEIGHTS-PATH) "'" UPON SYSERR
        ELSE
            DISPLAY "cobotron: weight load failed: check '"
                    FUNCTION TRIM (WL-DIAG-CHECK) "'" UPON SYSERR
        END-IF
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.

*> ---- RP-INIT the RoPE tables before the first forward (R4.2) -------
INIT-ROPE.
    CALL "RP-INIT" END-CALL
    MOVE RETURN-CODE TO CB-RC
    IF CB-RC NOT = 0
        MOVE CB-RC TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT1
        DISPLAY "cobotron: RoPE init failed (code "
                FUNCTION TRIM (CB-NUM-TXT1) ")" UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.

*> ---- build the Prompt_Ids (R4.3): TK-CHAT, or TK-CHAT-SYS with a ---
*> --system message. The full question / system buffers are the tokenizer's
*> own 1 MiB width, so the entry never reads past our storage. A chat
*> failure is code 1 (R4.6); a prompt whose id count reaches the
*> Context_Limit is refused, reporting the count and the limit, with no
*> token emitted (R4.7).
BUILD-PROMPT.
    MOVE CB-PROMPT TO CB-CHAT-Q
    MOVE CB-PROMPT-LEN TO CB-CHAT-Q-LEN
    MOVE 2048 TO CB-CHAT-CAP
    IF CB-HAS-SYSTEM = "Y"
        MOVE CB-SYSTEM TO CB-CHAT-SYS
        MOVE CB-SYSTEM-LEN TO CB-CHAT-SYS-LEN
        CALL "TK-CHAT-SYS" USING CB-CHAT-Q CB-CHAT-Q-LEN
                                 CB-CHAT-SYS CB-CHAT-SYS-LEN
                                 CB-PROMPT-IDS CB-CHAT-CAP
                                 CB-PROMPT-COUNT CB-CHAT-DIAG
        END-CALL
    ELSE
        CALL "TK-CHAT" USING CB-CHAT-Q CB-CHAT-Q-LEN
                             CB-PROMPT-IDS CB-CHAT-CAP
                             CB-PROMPT-COUNT CB-CHAT-DIAG
        END-CALL
    END-IF
    MOVE RETURN-CODE TO CB-RC
    IF CB-RC NOT = 0
        MOVE CB-RC TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT1
        DISPLAY "cobotron: building the chat prompt failed (code "
                FUNCTION TRIM (CB-NUM-TXT1) ")" UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    IF CB-PROMPT-COUNT >= CB-CONTEXT
        MOVE CB-PROMPT-COUNT TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT1
        MOVE CB-CONTEXT TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT2
        DISPLAY "cobotron: prompt of " FUNCTION TRIM (CB-NUM-TXT1)
                " ids does not fit the context limit of "
                FUNCTION TRIM (CB-NUM-TXT2)
                " (the prompt must be shorter than the context limit)"
                UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.
*> ==== Generator (task 4.3): Prefill_Phase then Decode_Phase ========
*> Drives the existing operators by ordinary CALL. The one reused logit
*> buffer CB-LOGITS is FW-TOKEN's output and SM-SAMPLE's input, so no logit
*> vector is copied (R6.7). A normal end (the Max_Tokens bound or a Stop_Id)
*> returns to VALID-PARSE; a degenerate-logits refusal (R10.2) or an
*> operator failure STOP RUNs with code 1 from inside the loop. The paragraph
*> is named GENERATE-ANSWER because bare GENERATE is a COBOL reserved word.
GENERATE-ANSWER.
    *> Clock the Prefill_Phase: one reading before, one after (R12.2).
    CALL "PF-CLOCK" USING CB-T0 END-CALL
    PERFORM PREFILL
    CALL "PF-CLOCK" USING CB-T1 END-CALL
    *> Sampler parameters from the parsed config. The seed is set once,
    *> before the Decode_Phase, and only for Temperature_Sampling; greedy
    *> never seeds or advances the PRNG (R7.3, R9.1).
    MOVE CB-MODE TO SM-MODE
    MOVE CB-TEMPERATURE TO SM-TEMP
    MOVE CB-TOP-K TO SM-TOP-K
    MOVE CB-TOP-P TO SM-TOP-P
    IF CB-MODE = 1
        MOVE CB-SEED TO SM-SEED-VALUE
        CALL "SM-SEED" USING SM-SEED-VALUE
        END-CALL
    END-IF
    *> Clock the Decode_Phase: one reading before, one after (R12.3). One
    *> iteration per candidate token; PERFORM ... UNTIL tests before each
    *> step, so every ending condition stops generation before sampling the
    *> next token: the Max_Tokens bound (R6.3), a Stop_Id (R6.2, via
    *> CB-STOP), and the context-limit guard (R6.4) - emitting a further id
    *> would run the next forward at position CB-PROMPT-COUNT + CB-EMITTED,
    *> so generation ends before sampling once that would reach the
    *> Context_Limit. CB-PROMPT-COUNT < CB-CONTEXT is already guaranteed by
    *> BUILD-PROMPT (R4.7), so at least no further token is required.
    CALL "PF-CLOCK" USING CB-T2 END-CALL
    PERFORM DECODE-STEP
        UNTIL CB-EMITTED >= CB-MAX-TOKENS
           OR CB-STOP = "Y"
           OR CB-PROMPT-COUNT + CB-EMITTED >= CB-CONTEXT
    CALL "PF-CLOCK" USING CB-T3 END-CALL
    *> Normal finish: report the counts and the two phase durations (R12).
    PERFORM REPORT-STATS.

*> ---- Prefill_Phase (R5): KV-RESET once, one FW-TOKEN per prompt id ---
*> Positions 0..P-1 in order (R5.1, R5.2); no sampling during prefill
*> (R5.3). CB-LOGITS is left holding the final prompt position's logits,
*> the first current logit vector for the Decode_Phase (R5.4).
PREFILL.
    CALL "KV-RESET" END-CALL
    PERFORM VARYING CB-POS FROM 0 BY 1
            UNTIL CB-POS > CB-PROMPT-COUNT - 1
        COMPUTE CB-IDX = CB-POS + 1
        CALL "FW-TOKEN" USING CB-PROMPT-ID (CB-IDX) CB-POS CB-LOGITS
        END-CALL
        IF RETURN-CODE NOT = 0
            PERFORM FAIL-FORWARD
        END-IF
    END-PERFORM.

*> ---- one Decode_Phase step (R6) ------------------------------------
*> Sample from the current logit vector; a -1 refusal ends with code 1
*> (R10.2); a Stop_Id ends generation and is not emitted (R6.2); otherwise
*> emit the token and run one forward at the next position to produce the
*> next current logit vector (R6.1, R6.6, R6.7).
DECODE-STEP.
    CALL "SM-SAMPLE" USING CB-LOGITS SM-PARAMS SM-RESULT
    END-CALL
    MOVE RETURN-CODE TO CB-RC
    IF CB-RC = -1
        DISPLAY
          "cobotron: no selectable token (degenerate logit vector)"
          UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    *> Stop-id membership test: the three Stop_Ids end generation (R6.2).
    IF SM-RESULT-ID = 128001 OR SM-RESULT-ID = 128008
                              OR SM-RESULT-ID = 128009
        MOVE "Y" TO CB-STOP
        EXIT PARAGRAPH
    END-IF
    PERFORM EMIT-TOKEN
    ADD 1 TO CB-EMITTED
    COMPUTE CB-POS = CB-PROMPT-COUNT + CB-EMITTED - 1
    CALL "FW-TOKEN" USING SM-RESULT-ID CB-POS CB-LOGITS
    END-CALL
    IF RETURN-CODE NOT = 0
        PERFORM FAIL-FORWARD
    END-IF.

*> ---- emit one token: decode -> stdout -> flush -> (trace) ----------
*> TK-DECODE turns the single id into its stored UTF-8 bytes; those bytes go
*> to stdout with DISPLAY ... WITH NO ADVANCING (no line terminator), so the
*> whole stdout stream equals the decode of the emitted ids with nothing
*> added (R11.1). PF-FLUSH pushes the buffered bytes out before the next,
*> slow forward (R11.2). With --trace-ids the id is written as a base-ten
*> line to stderr (R11.3); without it nothing goes to stderr (R11.4). Only
*> decoded bytes reach stdout, the trace only stderr (R11.5-R11.8), and the
*> stream is plain text with no terminal control sequences whether or not
*> --no-tui is present, since the TUI is deferred to M8 (R11.7, R11.8).
EMIT-TOKEN.
    MOVE 1 TO CB-DEC-COUNT
    MOVE SM-RESULT-ID TO CB-DEC-ID (1)
    MOVE 65536 TO CB-DEC-CAP
    CALL "TK-DECODE" USING CB-DEC-IDS CB-DEC-COUNT CB-DEC-OUT
                          CB-DEC-CAP CB-DEC-LEN CB-DEC-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE RETURN-CODE TO CB-RC
        MOVE CB-RC TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT1
        DISPLAY "cobotron: decoding an emitted token failed (code "
                FUNCTION TRIM (CB-NUM-TXT1) ")" UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    IF CB-DEC-LEN > 0
        DISPLAY CB-DEC-OUT (1:CB-DEC-LEN) WITH NO ADVANCING
    END-IF
    CALL "PF-FLUSH" END-CALL
    IF CB-HAS-TRACE = "Y"
        MOVE SM-RESULT-ID TO CB-NUM-ED
        MOVE CB-NUM-ED TO CB-NUM-TXT1
        DISPLAY FUNCTION TRIM (CB-NUM-TXT1) UPON SYSERR
    END-IF.

*> ---- shared operator-failure exit (code 1) -------------------------
*> A forward pass that returns non-zero cannot continue the run; name the
*> failing position and the code and STOP RUN with the Runtime_Error code.
FAIL-FORWARD.
    MOVE RETURN-CODE TO CB-RC
    MOVE CB-RC TO CB-NUM-ED
    MOVE CB-NUM-ED TO CB-NUM-TXT1
    MOVE CB-POS TO CB-NUM-ED
    MOVE CB-NUM-ED TO CB-NUM-TXT2
    DISPLAY "cobotron: forward pass failed at position "
            FUNCTION TRIM (CB-NUM-TXT2) " (code "
            FUNCTION TRIM (CB-NUM-TXT1) ")" UPON SYSERR
    MOVE 1 TO RETURN-CODE
    STOP RUN.

*> ---- phase counts and timing to stderr (task 4.4; R12) -------------
*> Run once after a normal finish (a refusal or operator failure STOP RUNs
*> with code 1 before reaching here). Writes four stderr lines: the prompt
*> id count and the emitted id count (R12.1), then the Prefill_Phase and
*> Decode_Phase durations in seconds (R12.4). Each line carries
*> distinguishing text ("prompt ids", "emitted ids", "prefill seconds",
*> "decode seconds"), so it is never a bare base-ten line and stays
*> unambiguous against the plain trace-id lines (R11.3). All four go to
*> stderr only (R11.6); stdout carries the decoded answer bytes alone
*> (R11.5). DISPLAY does not touch RETURN-CODE, and VALID-PARSE sets it to 0
*> after this paragraph, so a normal run still exits 0 (R6.5).
REPORT-STATS.
    MOVE CB-PROMPT-COUNT TO CB-NUM-ED
    MOVE CB-NUM-ED TO CB-NUM-TXT1
    DISPLAY "cobotron: prompt ids: " FUNCTION TRIM (CB-NUM-TXT1)
            UPON SYSERR
    MOVE CB-EMITTED TO CB-NUM-ED
    MOVE CB-NUM-ED TO CB-NUM-TXT1
    DISPLAY "cobotron: emitted ids: " FUNCTION TRIM (CB-NUM-TXT1)
            UPON SYSERR
    COMPUTE CB-DUR = CB-T1 - CB-T0
    MOVE CB-DUR TO CB-SEC-ED
    MOVE CB-SEC-ED TO CB-SEC-TXT
    DISPLAY "cobotron: prefill seconds: " FUNCTION TRIM (CB-SEC-TXT)
            UPON SYSERR
    COMPUTE CB-DUR = CB-T3 - CB-T2
    MOVE CB-DUR TO CB-SEC-ED
    MOVE CB-SEC-ED TO CB-SEC-TXT
    DISPLAY "cobotron: decode seconds: " FUNCTION TRIM (CB-SEC-TXT)
            UPON SYSERR.
