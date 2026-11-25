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
*>
*> ---- M8 task 4.3: compose the Streamer into the one-shot path -------
*> The decode loop no longer writes answer bytes itself. GENERATE-ANSWER
*> CALLs "ST-BEGIN" before the loop and "ST-END" after it, and EMIT-TOKEN
*> CALLs "ST-FEED" with each emitted token's decoded bytes, so the Streamer
*> owns the DISPLAY ... WITH NO ADVANCING and the per-token flush. In
*> Plain_Mode (stdout not a tty, or --no-tui) the Streamer writes each
*> complete UTF-8 character straight out with no wrap break and no escape,
*> so Plain_Mode standard output is still exactly the decoded answer bytes,
*> preserving the M6 one-shot --prompt contract. At the normal exit
*> FINISH-OUTPUT CALLs "OR-CLOSE" (the Output_Router, the only ESC-byte
*> holder) to reset any styling and PF-FLUSH; every runtime error-exit path
*> CALLs "ST-ABORT" first so an in-progress styled run is reset and flushed
*> before the process leaves. These are ordinary COBOL CALLs to the three M8
*> object modules (OUTPUT-ROUTER, STREAMER, TUI) the Makefile links into
*> build/cobotron; no new foreign call is introduced (the Streamer and
*> Output_Router reach the OS only through the existing PF-FLUSH wrapper).
*>
*> ---- M8 task 7.2: the TUI_Mode interactive read-eval loop ----------
*> In TUI_Mode VALID-PARSE renders the banner and then PERFORMs RUN-REPL
*> instead of the single one-shot answer. RUN-REPL loops: READ-QUERY renders
*> the Bright Query_Prompt and reads one line with COBOL ACCEPT (ACCEPT reads
*> a whole console line from standard input with no foreign call, so no PF-
*> wrapper is needed for input); an Exit_Command (an empty line, or the word
*> "exit" or "quit") ends the loop and the process exits 0; any other line is
*> one independent query (RESET-ANSWER-STATE clears the per-answer counters
*> and PREFILL's KV-RESET clears the key/value cache, so no query inherits an
*> earlier one). A --prompt given on the command line is the first query;
*> later queries are read from stdin. Between answers a Dim rule is drawn and
*> the next pass renders a fresh prompt. GENERATE-ANSWER gains two TUI-only
*> indicators: TU-PREFILL (the prompt token count, shown before prefill so
*> the wait never looks frozen) and TU-ANSWER-LABEL (before the first answer
*> character). Plain_Mode is unchanged: it still answers a single --prompt
*> and draws neither banner, prompt, nor indicators.
*>
*> ---- M8 task 7.3: terminal modes, answer styling, and the status --
*> RUN-REPL now brackets each pass with the terminal modes the interactive
*> session needs (all via existing M2 platform wrappers, no new foreign
*> call): PF-COOKED-MODE before reading a query so the user sees and edits
*> the line (R14.2); PF-RAW-MODE (stty raw -echo, no ISIG, so no mid-answer
*> interrupt) for the whole generation so keystrokes stay out of the answer
*> (R14.1); PF-DISCARD-INPUT after the answer to drop type-ahead (R14.3);
*> and PF-COOKED-MODE again at loop end before terminating (R14.4). A
*> PF-RAW-MODE failure is non-fatal (its Result_Code is ignored, R14.5) and
*> cooked mode is always attempted before the normal exit. GENERATE-ANSWER,
*> in TUI_Mode only, wraps the streamed answer in a Normal-Intensity styled
*> run (CALL "OR-OPEN" ... CALL "OR-CLOSE"), breaks to a fresh line, and
*> renders the Status_Line through TU-STATUS (R12.3, R13.1); the Streamer
*> still writes only the raw answer bytes between the open and close.
*> Plain_Mode is untouched on every one of these points.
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
    *> M8 UI flags (task 4.1). CB-THEME is the selected Theme as a code
    *> (1 Green, 2 Amber, 3 White) matching UI-THEME; absent --theme leaves
    *> the Green default (R3.2). CB-HAS-NO-COLOR records --no-color so mode
    *> selection (task 4.2) can force the Color_Switch off (R1.5).
    05  CB-THEME          BINARY-LONG VALUE 1.
    05  CB-HAS-THEME      PIC X VALUE "N".
    05  CB-HAS-NO-COLOR   PIC X VALUE "N".

*> raw (unvalidated) numeric / decimal flag values, kept for a post-scan check
01  CB-RAW-MAXTOK         PIC X(8192).
01  CB-RAW-CONTEXT        PIC X(8192).
01  CB-RAW-SEED           PIC X(8192).
01  CB-RAW-TOPK           PIC X(8192).
01  CB-RAW-TEMP           PIC X(8192).
01  CB-RAW-TOPP           PIC X(8192).
01  CB-RAW-THEME          PIC X(8192).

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

*> ---- M8 (task 4.2): Output_Mode selection and terminal size ---------
*> Scratch items the mode-selection and terminal-size paragraphs own. They
*> receive the Platform_Wrapper answers (PF-IS-TTY, PF-TERM-SIZE) before the
*> values are published into the shared UI-STATE record. BINARY-LONG = C int,
*> the type both wrapper entries declare for these outputs.
01  CB-ISTTY              BINARY-LONG.
01  CB-TERM-ROWS          BINARY-LONG.
01  CB-TERM-COLS          BINARY-LONG.

*> ---- M8 (task 7.1): startup load-step timing (R10) -----------------
*> In TUI_Mode each startup load step (the tokenizer, the weights, the
*> rotary tables) is bracketed by two PF-CLOCK readings and reported through
*> TU-LOADING-STEP as it finishes, so the long weight map never looks hung.
*> CB-LT0 / CB-LT1 are the per-step start / end monotonic seconds (COMP-2,
*> the type PF-CLOCK writes); CB-STEP-SECS is their difference, passed to the
*> entry, and CB-STEP-NAME names the step. These mirror the TUI's TU-SECONDS
*> (COMP-2) and TU-STEP-NAME (PIC X(32)) LINKAGE items so the CALL binds by
*> position. Plain_Mode still reads the clock but emits nothing (R10 is a
*> TUI_Mode-only indicator), keeping the M6 one-shot stdout contract intact.
01  CB-LT0                COMP-2.
01  CB-LT1                COMP-2.
01  CB-STEP-SECS          COMP-2.
01  CB-STEP-NAME          PIC X(32).

*> ---- M8 (task 7.2): interactive read-eval loop state (R11) ---------
*> The TUI_Mode REPL reads one query line per answer. CB-QUERY-LINE is the
*> raw line read by COBOL ACCEPT (pre-set to SPACES so an end-of-input read
*> leaves it empty, which the Exit_Command test then treats as "leave").
*> CB-REPL-DONE is set "Y" by an Exit_Command (empty line, "exit", or
*> "quit") to end the loop (R11.3). CB-FIRST-QUERY is "Y" only for the first
*> iteration: when --prompt was given on the command line it is used as the
*> first query and no line is read, after which the loop reads from stdin.
01  CB-QUERY-LINE         PIC X(8192).
01  CB-REPL-DONE          PIC X VALUE "N".
01  CB-FIRST-QUERY        PIC X VALUE "Y".
*> ---- M8 (task 8.4): skip-turn flag and the Default_Cursor shape -----
*> CB-SKIP-TURN is set "Y" by READ-QUERY for a blank line (ignored, R11.4)
*> or a /new New_Command (reset + clear + logo, no answer, R11.6); RUN-REPL
*> loops back without generating when it is set. It is cleared at the top of
*> every loop pass, so it never leaks into the next turn. CB-CURSOR-DEFAULT
*> is the OR-CURSOR shape 0 argument FINISH-OUTPUT passes to restore the
*> Default_Cursor at the normal exit (R8.3); a BINARY-LONG matching the
*> router's OR-CURSOR-SHAPE LINKAGE item so the positional CALL binds.
01  CB-SKIP-TURN          PIC X VALUE "N".
01  CB-CURSOR-DEFAULT     BINARY-LONG VALUE 0.

*> ---- M8 (task 7.3): per-answer styling, status, and exit-path items -
*> CB-ANSWER-INTENSITY is the Intensity code the answer's styled run opens
*> at: 2 = Normal (the OR- second subscript; Dim 1, Normal 2, Bright 3), so
*> the streamed answer is the Theme's Normal foreground. The main program
*> owns this OR-OPEN/OR-CLOSE run (the shipped Streamer writes only the raw
*> answer bytes and adds no escape and no newline, so its Property 3/4/5
*> byte stream and Plain_Mode byte parity are untouched).
01  CB-ANSWER-INTENSITY   BINARY-LONG VALUE 2.
*> A single line-feed byte. DISPLAY CB-NL WITH NO ADVANCING writes exactly
*> this 0x0A (a newline, never an escape), used to break to a fresh line
*> after the answer so the Status_Line does not run on from the last answer
*> character. The Output_Router invariant (only output-router.cob holds the
*> X"1B" escape byte) is untouched: 0x0A is not an escape.
01  CB-NL                 PIC X VALUE X"0A".
*> Caller-side COMP-2 holders for the two TU-STATUS durations (C double).
*> TU-STATUS's LINKAGE has TU-PREFILL-SECS / TU-DECODE-SECS as COMP-2, so
*> these must be COMP-2 for the positional CALL to bind correctly.
01  CB-STAT-PREFILL-SECS  COMP-2.
01  CB-STAT-DECODE-SECS   COMP-2.

*> ---- M8b (task 3.1): full-screen lifecycle flags and layout constants -
*> CB-FS-ACTIVE flips to "Y" the instant OR-ALT-ENTER runs, so a later
*> teardown knows the alternate screen was entered even if a load step then
*> fails. CB-FS-TORNDOWN makes the teardown run exactly once (R8.5).
01  CB-FS-ACTIVE          PIC X VALUE "N".
01  CB-FS-TORNDOWN        PIC X VALUE "N".
*> Fixed layout rows, independent of terminal size: the Logo is the fixed
*> three-row block in banner.cpy (BN-LOGO-ROWS OCCURS 3), so the header is
*> 3 logo + 1 title + 1 model + 1 panel + 1 separator = 7 rows; the panel
*> sits on row 6 (logo rows + title + model) and the scroll region starts
*> on row 8 (Header_Height + 1).
01  CB-LOGO-LINES         BINARY-LONG VALUE 3.
01  CB-HEADER-HEIGHT      BINARY-LONG VALUE 7.
01  CB-PANEL-ROW          BINARY-LONG VALUE 6.
01  CB-SCROLL-TOP         BINARY-LONG VALUE 8.

*> M8b (task 3.3): resize tracking across answers. Seeded at startup from
*> the first terminal size, then compared at the top of GENERATE-ANSWER:
*> when either dimension differs the header centering and the scroll-region
*> bottom are recomputed and redrawn, else the pinned header is left alone
*> (R11.3-R11.6). VALUE 0 is never a real terminal size, so the first
*> GENERATE-ANSWER redraws only when the startup seeding is somehow skipped.
01  CB-PREV-ROWS          BINARY-LONG VALUE 0.
01  CB-PREV-COLS          BINARY-LONG VALUE 0.

*> M8b (task 3.2): per-token live-panel throughput scratch. COMP-2 = C
*> double, matching TU-STATS-PANEL's two LINKAGE parameters. CB-LIVE-NOW is
*> a fresh PF-CLOCK reading taken after each streamed token; subtracting the
*> decode-start timestamp CB-T2 gives the decode elapsed seconds so far
*> (CB-LIVE-DECODE-SECS), and CB-T1 - CB-T0 the prefill seconds
*> (CB-LIVE-PREFILL-SECS). Each throughput is guarded against a zero/negative
*> duration and a zero count (R4.6, R5.5), so no division by zero occurs.
01  CB-LIVE-NOW           COMP-2.
01  CB-LIVE-DECODE-SECS   COMP-2.
01  CB-LIVE-PREFILL-SECS  COMP-2.
01  CB-LIVE-TPS           COMP-2.
01  CB-LIVE-PREFILL-TPS   COMP-2.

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

*> The shared UI-STATE EXTERNAL record (M8 task 4.2). COBOL note: EXTERNAL
*> storage is one single block shared by every program in the run unit that
*> describes it identically (the TK-SHARED idiom). This main program is the
*> writer: SELECT-OUTPUT-MODE / GET-TERM-SIZE populate it, and the M8 UI
*> modules (Output_Router, Streamer, TUI) read the same bytes. An EXTERNAL
*> item carries no VALUE clause; the runtime zero-fills it, so the fields are
*> meaningful only after this program has set them.
    COPY "ui-state.cpy".

*> M8b (task 3.1): caller-side mirrors for the full-screen Output_Router
*> entries. An ENTRY parameter must be a LINKAGE item, so a caller owns
*> matching WORKING-STORAGE to pass BY REFERENCE. ui-args.cpy holds the OR-
*> argument records (OR-TOP/OR-BOTTOM for OR-SCROLL-REGION, OR-ROW/OR-COL
*> for OR-CURSOR-POS, added in task 1); the same copybook also carries the
*> Streamer's ST- argument records, unused here but harmless.
    COPY "ui-args.cpy".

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
    *> --theme enum validation (R3.1, R3.3-R3.6); an invalid value exits 2
    *> from inside CHECK-THEME, before any load, like the numeric checks above.
    IF CB-HAS-THEME = "Y"
        PERFORM CHECK-THEME
    END-IF

    *> Cross-flag conflicts (R2.11, R2.12).
    PERFORM CHECK-CONFLICTS

    *> M8 (task 4.2): choose the Output_Mode and the Color_Switch from the
    *> terminal state and the flags, read the terminal size, and publish the
    *> shared UI-STATE record once, before any model load (R1, R4).
    PERFORM SELECT-OUTPUT-MODE
    PERFORM GET-TERM-SIZE

    *> The --prompt requirement is now mode-dependent. Plain_Mode keeps the
    *> M6 one-shot contract: it answers a single --prompt, so a missing prompt
    *> is a usage error (exit 2) before any load. TUI_Mode reads its queries
    *> from the interactive loop (task 7), where --prompt is optional.
    IF UI-MODE = "P" AND CB-HAS-PROMPT = "N"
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
            WHEN "--theme"
                MOVE "--theme" TO CB-CUR-FLAG
                PERFORM GET-VALUE
                IF CB-GOT-VALUE = "Y"
                    MOVE CB-ARGVAL TO CB-RAW-THEME
                    MOVE "Y" TO CB-HAS-THEME
                END-IF
            WHEN "--no-color"
                MOVE "Y" TO CB-HAS-NO-COLOR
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

*> ---- --theme enum validation (R3.1, R3.3-R3.6) ---------------------
*> --theme is a value flag (the GET-VALUE path), so CB-RAW-THEME holds its
*> argument. The three literals map to the Theme codes (Green 1, Amber 2,
*> White 3, matching UI-THEME); any other value is a usage fault naming
*> --theme that FAIL-WITH-MSG exits with code 2 (R3.6). FUNCTION TRIM drops
*> the field's trailing spaces so the EVALUATE compares the bare value.
CHECK-THEME.
    EVALUATE FUNCTION TRIM (CB-RAW-THEME)
        WHEN "green"
            MOVE 1 TO CB-THEME
        WHEN "amber"
            MOVE 2 TO CB-THEME
        WHEN "white"
            MOVE 3 TO CB-THEME
        WHEN OTHER
            STRING "cobotron: --theme must be green, amber or white, got '"
                   DELIMITED BY SIZE
                   FUNCTION TRIM (CB-RAW-THEME) DELIMITED BY SIZE
                   "'" DELIMITED BY SIZE INTO CB-FAULT-MSG
            END-STRING
            PERFORM FAIL-WITH-MSG
    END-EVALUATE.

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

*> ---- M8: choose the Output_Mode and the Color_Switch (R1) ----------
*> Asks the Platform_Wrapper whether stdout is a terminal (R1.7), then:
*>  - TUI_Mode when stdout is a terminal and --no-tui is absent; otherwise
*>    Plain_Mode, so a pipe (R1.2) or --no-tui (R1.3) both give plain text.
*>  - Color_Switch on only in TUI_Mode with --no-color absent. That single
*>    rule covers every "colour off" case: Plain_Mode is off (R1.4), a tty
*>    with --no-color is off (R1.5), and a pipe is off because it is already
*>    Plain_Mode (R1.6). The Theme the arg layer parsed (Green 1, Amber 2,
*>    White 3) is published here too. The fields land in the shared UI-STATE
*>    EXTERNAL record the M8 UI modules read.
SELECT-OUTPUT-MODE.
    CALL "PF-IS-TTY" USING CB-ISTTY
    END-CALL
    IF CB-ISTTY = 1 AND CB-HAS-NO-TUI = "N"
        MOVE "T" TO UI-MODE
    ELSE
        MOVE "P" TO UI-MODE
    END-IF
    IF UI-MODE = "T" AND CB-HAS-NO-COLOR = "N"
        MOVE "Y" TO UI-COLOR-SWITCH
    ELSE
        MOVE "N" TO UI-COLOR-SWITCH
    END-IF
    MOVE CB-THEME TO UI-THEME.

*> ---- M8: read the terminal size into UI-STATE (R4) -----------------
*> PF-TERM-SIZE returns 0 and fills rows/cols for a terminal, or -1 and
*> leaves its outputs untouched when stdout is not a terminal or the ioctl
*> fails. The outputs are pre-set to 0 so a -1 is unambiguous, and on any
*> non-zero Result_Code the Fallback_Size of 80 columns and 24 rows is used
*> (R4.2). Wrap_Width is the terminal width minus one column (R4.4). The main
*> program calls this once at startup and again before each answer
*> (GENERATE-ANSWER), so a terminal resized between answers is honoured
*> (R4.3).
GET-TERM-SIZE.
    MOVE 0 TO CB-TERM-ROWS
    MOVE 0 TO CB-TERM-COLS
    CALL "PF-TERM-SIZE" USING CB-TERM-ROWS CB-TERM-COLS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 24 TO CB-TERM-ROWS
        MOVE 80 TO CB-TERM-COLS
    END-IF
    MOVE CB-TERM-ROWS TO UI-ROWS
    MOVE CB-TERM-COLS TO UI-COLS
    COMPUTE UI-WRAP-WIDTH = CB-TERM-COLS - 1.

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
    DISPLAY "  --no-tui            plain-text streaming (no terminal UI)"
    DISPLAY "  --theme NAME        TUI colour: green, amber or white "
            "(default green)"
    DISPLAY "  --no-color          disable colour / styling (plain text)"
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
    *> M8 (task 7.1): bracket each load step with PF-CLOCK reads and report
    *> it through TU-LOADING-STEP as it finishes (R10). START-LOAD-STEP reads
    *> the start clock; the load paragraph runs (STOP RUNning with code 1 on
    *> its own failure, so FINISH-LOAD-STEP is reached only on success);
    *> FINISH-LOAD-STEP reads the end clock and, in TUI_Mode, names the step
    *> and its elapsed seconds. In Plain_Mode the clock is still read but
    *> nothing is written, so the M6 one-shot stdout stays byte-for-byte the
    *> answer.
    *> M8b (task 3.1): in TUI_Mode start the full-screen layout here, before
    *> the load steps, in this order (R1.1, R1.2, R1.3, R2.1, R4.1):
    *>   1. OR-ALT-ENTER switches to the alternate screen, and CB-FS-ACTIVE
    *>      is set "Y" immediately so an early LOAD-* failure after this point
    *>      still runs TEARDOWN-FULLSCREEN (R8.4; teardown wired in task 3.3).
    *>   2. OR-CLEAR clears the fresh alternate screen.
    *>   3. TU-HEADER draws the centered pinned logo (rows 1..3), the title
    *>      (row 4) and model (row 5) lines, the initial zeroed stats panel
    *>      (row 6), and the separator rule (row 7).
    *>   4. If UI-ROWS leaves at least one row below the header
    *>      (UI-ROWS > CB-HEADER-HEIGHT), set the DECSTBM scroll region to
    *>      rows CB-HEADER-HEIGHT+1 .. UI-ROWS; otherwise skip it and leave
    *>      the terminal's default full-screen region (R1.4).
    *>   5. OR-CURSOR-POS to (CB-SCROLL-TOP, 1) so the per-step "loaded ..."
    *>      lines land inside the scroll region, under the pinned header.
    *> UI-STATE is already populated (SELECT-OUTPUT-MODE / GET-TERM-SIZE ran
    *> in MAIN) and TU-HEADER only reads it plus BL-THREAD-COUNT, available
    *> pre-load, so the sequence is safe before the load steps. Plain_Mode
    *> skips all of this, so its stdout stays byte-for-byte the answer.
    IF UI-MODE = "T"
        CALL "OR-ALT-ENTER" END-CALL
        MOVE "Y" TO CB-FS-ACTIVE
        CALL "OR-CLEAR" END-CALL
        CALL "TU-HEADER" END-CALL
        IF UI-ROWS > CB-HEADER-HEIGHT
            COMPUTE OR-TOP = CB-HEADER-HEIGHT + 1
            MOVE UI-ROWS TO OR-BOTTOM
            CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM END-CALL
        END-IF
        MOVE CB-SCROLL-TOP TO OR-ROW
        MOVE 1 TO OR-COL
        CALL "OR-CURSOR-POS" USING OR-ROW OR-COL END-CALL
        *> M8b (task 3.3): seed the resize baseline from the startup size,
        *> so the first GENERATE-ANSWER redraws only on a real resize (R11.5).
        MOVE UI-ROWS TO CB-PREV-ROWS
        MOVE UI-COLS TO CB-PREV-COLS
    END-IF
    MOVE "tokenizer" TO CB-STEP-NAME
    PERFORM START-LOAD-STEP
    PERFORM LOAD-TOKENIZER
    PERFORM FINISH-LOAD-STEP
    MOVE "weights" TO CB-STEP-NAME
    PERFORM START-LOAD-STEP
    PERFORM LOAD-WEIGHTS
    PERFORM FINISH-LOAD-STEP
    MOVE "rotary tables" TO CB-STEP-NAME
    PERFORM START-LOAD-STEP
    PERFORM INIT-ROPE
    PERFORM FINISH-LOAD-STEP
    *> M8: Plain_Mode keeps the M6 one-shot contract (a single --prompt,
    *> answered once, stdout exactly the decoded bytes). TUI_Mode runs the
    *> interactive read-eval loop (task 7.2); its banner was already rendered
    *> above, before the load steps (R9.1). In Plain_Mode no banner is drawn
    *> and no loop runs, preserving the plain one-shot behaviour.
    IF UI-MODE = "T"
        PERFORM RUN-REPL
    ELSE
        PERFORM BUILD-PROMPT
        PERFORM GENERATE-ANSWER
        PERFORM FINISH-OUTPUT
    END-IF
    MOVE 0 TO RETURN-CODE.

*> ==== M8 (task 7.2): the interactive read-eval loop (R11, R12.1-R12.2) =
*> TUI_Mode only. Each pass renders the Bright Query_Prompt, reads one line,
*> and READ-QUERY classifies it three ways (task 8.4): an Exit_Command (the
*> word "exit" or "/exit") leaves the loop (R11.3); a blank line or a /new
*> New_Command sets CB-SKIP-TURN so the pass is skipped without an answer
*> (R11.4, R11.6); anything else is one independent query (R11.5). A
*> --prompt given on the command line is the first query; the loop reads
*> every later query from stdin. Each answered query resets the per-answer
*> counters and (inside PREFILL) the key/value cache, so one query never
*> inherits another query's state (R11.5, R11.7). After an answer a Dim rule
*> line is drawn and the next pass renders a fresh prompt (R11.2). At loop
*> end FINISH-OUTPUT restores the Default_Cursor, closes any styled run and
*> flushes once, so no colour persists past the session (R8.1, R8.2, R8.3)
*> and the normal exit stays 0.
*> M8 (task 7.3) adds the terminal-mode sequencing around each pass
*> (R14, R8). The design's per-turn order is: cooked/echo mode to read the
*> line (R14.2), then raw/no-echo mode for generation so the user's
*> keystrokes do not land in the answer (R14.1), then drop any type-ahead
*> that arrived during generation (R14.3), and at loop end restore cooked
*> mode before terminating (R14.4). A PF-RAW-MODE failure is non-fatal: its
*> Result_Code is ignored and the session continues with the terminal as-is
*> (R14.5); PF-COOKED-MODE is still attempted at the normal exit, so the
*> terminal is restored on the normal path (the Launcher's `stty sane` trap
*> is the backstop for an abnormal exit). PF-RAW-MODE / PF-COOKED-MODE /
*> PF-DISCARD-INPUT are the existing M2 platform wrappers (stty raw -echo,
*> stty sane, and tcflush(0, TCIFLUSH) respectively), so no new foreign
*> call is introduced.
RUN-REPL.
    MOVE "N" TO CB-REPL-DONE
    PERFORM UNTIL CB-REPL-DONE = "Y"
        *> Clear the skip flag at the top of each pass so a blank line or
        *> /new from an earlier turn never leaks into this one (R11.4).
        MOVE "N" TO CB-SKIP-TURN
        *> Cooked/echo mode before reading, so the user sees and edits the
        *> line (R14.2). READ-QUERY then renders the prompt and reads it.
        CALL "PF-COOKED-MODE" END-CALL
        PERFORM READ-QUERY
        IF CB-REPL-DONE = "Y"
            EXIT PERFORM
        END-IF
        *> A blank line (ignored, R11.4) or a /new New_Command (reset +
        *> clear + logo already done in READ-QUERY, R11.6) answers nothing:
        *> restart the loop so a fresh Query_Prompt is shown. EXIT PERFORM
        *> CYCLE is COBOL's "continue" - it abandons this pass and re-tests
        *> the UNTIL condition, skipping the generate/rule tail below.
        IF CB-SKIP-TURN = "Y"
            EXIT PERFORM CYCLE
        END-IF
        PERFORM RESET-ANSWER-STATE
        PERFORM BUILD-PROMPT
        *> Raw/no-echo mode for the whole generation (prefill + decode), so
        *> keystrokes typed while the model works stay out of the answer
        *> (R14.1). ISIG is NOT re-enabled, so there is no mid-answer
        *> keyboard interrupt in M8. A failure here is non-fatal (R14.5):
        *> the Result_Code in RETURN-CODE is deliberately not checked.
        CALL "PF-RAW-MODE" END-CALL
        PERFORM GENERATE-ANSWER
        *> After the answer, drop any type-ahead received during generation
        *> (R14.3) before the next prompt; the next pass's PF-COOKED-MODE
        *> restores echo. Then a Dim rule separates the answers (R11.2).
        CALL "PF-DISCARD-INPUT" END-CALL
        CALL "TU-RULE" END-CALL
    END-PERFORM
    *> Loop end (Exit_Command): always restore cooked mode before exit
    *> (R14.4), then FINISH-OUTPUT closes any styled run and flushes once
    *> (R8.1, R8.2). VALID-PARSE sets RETURN-CODE to 0 after RUN-REPL.
    CALL "PF-COOKED-MODE" END-CALL
    PERFORM FINISH-OUTPUT.

*> ---- read one query line (R11.1, R11.3, R11.4) ---------------------
*> Renders the Bright Query_Prompt through the TUI, then obtains the query
*> text into CB-PROMPT / CB-PROMPT-LEN (the buffer BUILD-PROMPT reads). The
*> first pass with a command-line --prompt uses that value directly and
*> reads no line; every other pass reads one console line with COBOL ACCEPT.
*> COBOL note: ACCEPT reads a whole console line from standard input with no
*> foreign call, so the REPL needs no PF- wrapper for input (the design's
*> "Read a query line: COBOL ACCEPT, no FFI" row). The buffer is pre-set to
*> SPACES so an end-of-input read (closed stdin) leaves it empty, which the
*> blank-line branch below treats as "ignore and show the prompt again".
*>
*> M8 (task 8.4): the Bright run TU-QUERY-PROMPT opened is left OPEN across
*> the ACCEPT so the user's echoed input is shown in the active Theme colour
*> (R19.3); READ-QUERY closes it with OR-CLOSE after the read. The trimmed
*> line is then classified three ways (R11.3, R11.4, R11.6):
*>   - "exit" or "/exit"  -> Exit_Command, set CB-REPL-DONE (R11.3). The word
*>     "quit" and the empty line are no longer Exit_Commands.
*>   - a blank line        -> ignored, set CB-SKIP-TURN so RUN-REPL loops back
*>     and shows the prompt again without answering (R11.4).
*>   - "/new"              -> New_Command: set CB-SKIP-TURN, reset the
*>     conversation to the system prompt (RESET-CONVERSATION), then OR-CLEAR
*>     + TU-BANNER to clear the screen and reprint the Logo, and skip the
*>     turn without answering (R11.6).
*>   - anything else       -> the query for one answer (R11.5).
*> The same classification is applied to the --prompt first query too, so it
*> is uniform.
READ-QUERY.
    CALL "TU-QUERY-PROMPT" END-CALL
    *> The Query_Prompt carries no trailing newline, and the next step may
    *> block on ACCEPT reading stdin, so flush now (R8.2) to make the prompt
    *> visible before the user types. PF-FLUSH is the M2 wrapper (no args).
    CALL "PF-FLUSH" END-CALL
    IF CB-FIRST-QUERY = "Y" AND CB-HAS-PROMPT = "Y"
        MOVE "N" TO CB-FIRST-QUERY
    ELSE
        MOVE "N" TO CB-FIRST-QUERY
        MOVE SPACES TO CB-QUERY-LINE
        ACCEPT CB-QUERY-LINE
        MOVE CB-QUERY-LINE TO CB-PROMPT
        MOVE CB-QUERY-LINE TO CB-VSTR
        PERFORM TRIM-LEN
        MOVE CB-LEN TO CB-PROMPT-LEN
    END-IF
    *> Close the Bright run TU-QUERY-PROMPT opened, now that the line has
    *> been read and echoed in the Theme colour (R19.3). The Block_Cursor
    *> stays selected for the session; OR-CLOSE only ends the SGR run.
    CALL "OR-CLOSE" END-CALL
    *> Classify the trimmed line three ways (R11.3, R11.4, R11.6).
    MOVE CB-PROMPT TO CB-VSTR
    PERFORM TRIM-LEN
    IF CB-LEN = 0
        *> Blank line: ignore it, do not end the loop, show the prompt again.
        MOVE "Y" TO CB-SKIP-TURN
    ELSE
        EVALUATE FUNCTION TRIM (CB-PROMPT)
            WHEN "exit"
            WHEN "/exit"
                MOVE "Y" TO CB-REPL-DONE
            WHEN "/new"
                *> M8b (task 3.3): /new keeps the header PINNED (R7.4). Reset
                *> the conversation, clear the whole screen, then re-render
                *> TU-HEADER at the SAME rows 1..6 (so the logo stays in place
                *> rather than being reprinted lower), re-set the scroll region
                *> to the current bounds (skipping it when no row is left below
                *> the header), re-zero the live panel, and finally position the
                *> cursor back at the scroll-region top so the next prompt lands
                *> inside the cleared conversation area, not on a header row.
                MOVE "Y" TO CB-SKIP-TURN
                PERFORM RESET-CONVERSATION
                CALL "OR-CLEAR" END-CALL
                CALL "TU-HEADER" END-CALL
                IF UI-ROWS > CB-HEADER-HEIGHT
                    COMPUTE OR-TOP = CB-HEADER-HEIGHT + 1
                    MOVE UI-ROWS TO OR-BOTTOM
                    CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM
                    END-CALL
                END-IF
                MOVE 0 TO CB-LIVE-PREFILL-TPS
                MOVE 0 TO CB-LIVE-TPS
                CALL "TU-STATS-PANEL"
                    USING CB-LIVE-PREFILL-TPS CB-LIVE-TPS
                END-CALL
                MOVE CB-SCROLL-TOP TO OR-ROW
                MOVE 1 TO OR-COL
                CALL "OR-CURSOR-POS" USING OR-ROW OR-COL END-CALL
            WHEN OTHER
                CONTINUE
        END-EVALUATE
    END-IF.

*> ---- M8 (task 8.4): reset the conversation to the system prompt (R11.6) -
*> A /new New_Command starts a fresh discussion. In M8 the REPL is
*> single-turn: each query is already processed independently of every
*> earlier one (RESET-ANSWER-STATE plus PREFILL's KV-RESET, R11.7), so there
*> is no accumulated multi-turn history to drop. RESET-CONVERSATION therefore
*> restores only the configured system-prompt turn state (the per-answer
*> counters), which is what "reset to the system prompt" means with no
*> history; the command is defined on the conversation so its contract stays
*> correct as the system grows, and its visible effect in M8 is the clear +
*> Logo reprint the caller performs after it.
RESET-CONVERSATION.
    PERFORM RESET-ANSWER-STATE.

*> ---- reset the per-answer Generator counters before a query (R11.5) -
*> CB-EMITTED and CB-STOP accumulate across one answer; a fresh query must
*> start them clean so its decode loop and ending conditions do not inherit
*> the previous answer's state. The key/value cache itself is reset inside
*> PREFILL (CALL "KV-RESET"), so each query's prefill starts from an empty
*> cache and is independent of every earlier query (R11.5).
RESET-ANSWER-STATE.
    MOVE 0 TO CB-EMITTED
    MOVE "N" TO CB-STOP.

*> ---- M8 (task 7.1): startup load-step timing helpers (R10) ---------
*> START-LOAD-STEP takes the start reading just before a load paragraph;
*> FINISH-LOAD-STEP takes the end reading just after it and, in TUI_Mode,
*> hands the step name and the elapsed seconds to the TUI's TU-LOADING-STEP
*> so a per-step figure is printed as the step finishes (R10.1, R10.2). The
*> seconds come from PF-CLOCK (R10.3), read here in the main program; the
*> TUI entry reads no clock of its own.
START-LOAD-STEP.
    CALL "PF-CLOCK" USING CB-LT0 END-CALL.

FINISH-LOAD-STEP.
    CALL "PF-CLOCK" USING CB-LT1 END-CALL
    IF UI-MODE = "T"
        COMPUTE CB-STEP-SECS = CB-LT1 - CB-LT0
        CALL "TU-LOADING-STEP" USING CB-STEP-NAME CB-STEP-SECS
        END-CALL
    END-IF.

*> ---- M8 (task 4.3 / 8.4): reset styling, cursor, and flush at exit --
*> The normal-exit path for both the REPL end and the Plain_Mode one-shot.
*> M8 (task 8.4): first restore the Default_Cursor through the Output_Router
*> (OR-CURSOR shape 0), so a session that selected the Block_Cursor leaves
*> the terminal's default cursor on a normal exit (R8.3); then close any
*> styled run so no colour persists past the answer (R2.4, R8.1), then
*> PF-FLUSH so every byte is on standard output before the process exits
*> (R8.2). In Plain_Mode the Color_Switch is off, so OR-CURSOR and OR-CLOSE
*> both write nothing and Plain_Mode byte parity is untouched; this reset
*> matters only for the coloured TUI run. The abort paths (FAIL-FORWARD, a
*> degenerate-logits refusal, a load/decode failure) STOP RUN without
*> FINISH-OUTPUT, so there the Launcher's trap restores the cursor (R8.4).
*> DISPLAY/CALL here do not disturb RETURN-CODE's final value: VALID-PARSE
*> sets it to 0 after this paragraph, so a normal run still exits 0.
*> M8b (task 3.3): on the normal exit, a full-screen session is torn down
*> through TEARDOWN-FULLSCREEN (reset the scroll region, leave the alternate
*> screen, restore the Default_Cursor, reset styling, flush once). When the
*> full screen was never entered (Plain_Mode, or a TUI run that failed before
*> OR-ALT-ENTER), CB-FS-ACTIVE is "N" and the M8a cursor/close/flush runs
*> instead - which in Plain_Mode writes nothing because the Color_Switch is
*> off, keeping byte parity. The teardown's own run-once flag makes a later
*> exit path a no-op (R8.5).
FINISH-OUTPUT.
    IF CB-FS-ACTIVE = "Y"
        PERFORM TEARDOWN-FULLSCREEN
    ELSE
        CALL "OR-CURSOR" USING CB-CURSOR-DEFAULT END-CALL
        CALL "OR-CLOSE" END-CALL
        CALL "PF-FLUSH" END-CALL
    END-IF.

*> ---- M8b (task 3.3): the Full_Screen_Teardown (R8) -----------------
*> Guarded so it runs exactly once per TUI_Mode session (CB-FS-ACTIVE "Y"
*> means OR-ALT-ENTER ran; CB-FS-TORNDOWN "N" means teardown has not run
*> yet). The restoration order is load-bearing (R8.1, R8.2): reset the
*> scroll region (ESC[r) BEFORE leaving the alternate screen (ESC[?1049l),
*> so the terminal returns to its main screen with full-screen margins;
*> then restore the Default_Cursor (OR-CURSOR shape 0, the existing entry),
*> then OR-CLOSE to reset any residual SGR, then PF-FLUSH as the FINAL step
*> so every restoration byte reaches the terminal before the process exits
*> (R8.3). CB-FS-TORNDOWN is set last so a second exit path (e.g. an error
*> exit after FINISH-OUTPUT already ran) cannot emit the bytes twice (R8.5).
*> Every escape byte still originates inside the Output_Router.
TEARDOWN-FULLSCREEN.
    IF CB-FS-ACTIVE = "Y" AND CB-FS-TORNDOWN = "N"
        CALL "OR-SCROLL-RESET" END-CALL
        CALL "OR-ALT-LEAVE" END-CALL
        CALL "OR-CURSOR" USING CB-CURSOR-DEFAULT END-CALL
        CALL "OR-CLOSE" END-CALL
        CALL "PF-FLUSH" END-CALL
        MOVE "Y" TO CB-FS-TORNDOWN
    END-IF.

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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
    *> M8 (R4.3): re-read the terminal size into UI-STATE before each answer,
    *> so a window resized since the previous answer is honoured by the wrap.
    PERFORM GET-TERM-SIZE
    *> M8b (task 3.3): in TUI_Mode, if the terminal was resized since the last
    *> answer (either dimension differs from the seeded CB-PREV-ROWS/-COLS),
    *> redraw the full-screen layout for the new size (R11.3, R11.4): clear,
    *> re-render TU-HEADER (which recomputes the logo centering from the new
    *> UI-COLS), re-set the scroll region to the new bounds (skipping it when
    *> no row is left below the header, R11.6), and position the cursor back at
    *> the scroll-region top. When nothing changed the header and region are
    *> left untouched (R11.5). Plain_Mode skips this entirely.
    IF UI-MODE = "T"
        IF UI-ROWS NOT = CB-PREV-ROWS OR UI-COLS NOT = CB-PREV-COLS
            CALL "OR-CLEAR" END-CALL
            CALL "TU-HEADER" END-CALL
            IF UI-ROWS > CB-HEADER-HEIGHT
                COMPUTE OR-TOP = CB-HEADER-HEIGHT + 1
                MOVE UI-ROWS TO OR-BOTTOM
                CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM END-CALL
            END-IF
            MOVE CB-SCROLL-TOP TO OR-ROW
            MOVE 1 TO OR-COL
            CALL "OR-CURSOR-POS" USING OR-ROW OR-COL END-CALL
            MOVE UI-ROWS TO CB-PREV-ROWS
            MOVE UI-COLS TO CB-PREV-COLS
        END-IF
    END-IF
    *> M8 (task 7.2): in TUI_Mode render the Prefill_Indicator reporting the
    *> prompt token count before the prefill runs, so the wait never looks
    *> frozen (R12.1). Plain_Mode draws nothing here, keeping the one-shot
    *> stdout exactly the answer bytes.
    IF UI-MODE = "T"
        CALL "TU-PREFILL" USING CB-PROMPT-COUNT END-CALL
    END-IF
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
    *> M8 (task 7.2): in TUI_Mode render the Answer_Label after prefill
    *> completes and before the first answer character is streamed (R12.2).
    *> Plain_Mode draws no label, keeping the one-shot stdout contract.
    IF UI-MODE = "T"
        CALL "TU-ANSWER-LABEL" END-CALL
        *> M8 (task 7.3): open the answer's styled run at Normal Intensity
        *> (R12.3) before the first answer byte. OR-OPEN emits the active
        *> Theme's Normal SGR when colour is on; the Streamer then writes the
        *> raw answer bytes inside this run and OR-CLOSE below ends it. The
        *> main program owns this open/close because the shipped Streamer
        *> deliberately writes only raw bytes (no escape, no newline), which
        *> keeps its Property 3/4/5 byte stream and Plain_Mode parity intact.
        CALL "OR-OPEN" USING CB-ANSWER-INTENSITY END-CALL
    END-IF
    *> M8 (task 4.3): open the Streamer for a fresh answer before the first
    *> emitted token, so its UTF-8 holdover and (TUI) word-wrap state start
    *> clean. In Plain_Mode ST-BEGIN touches no router entry (R8.1).
    CALL "ST-BEGIN" END-CALL
    PERFORM DECODE-STEP
        UNTIL CB-EMITTED >= CB-MAX-TOKENS
           OR CB-STOP = "Y"
           OR CB-PROMPT-COUNT + CB-EMITTED >= CB-CONTEXT
    CALL "PF-CLOCK" USING CB-T3 END-CALL
    *> M8 (task 4.3): close the Streamer when the answer ends, so any
    *> trailing complete characters it still holds are written and the
    *> output is flushed (R5.4). In Plain_Mode this calls no router entry.
    CALL "ST-END" END-CALL
    *> M8 (task 7.3): in TUI_Mode close the answer's Normal styled run so no
    *> colour bleeds into the Status_Line (R8.1), break to a fresh line (the
    *> Streamer leaves the cursor mid-line with no trailing newline), then
    *> render the Status_Line (R13.1). DISPLAY CB-NL WITH NO ADVANCING writes
    *> exactly one 0x0A (a newline, not an escape), so the Output_Router
    *> invariant holds. Plain_Mode skips all three, keeping stdout exactly the
    *> decoded answer bytes.
    IF UI-MODE = "T"
        CALL "OR-CLOSE" END-CALL
        DISPLAY CB-NL WITH NO ADVANCING
        PERFORM SHOW-STATUS
    END-IF
    *> Normal finish: report the counts and the two phase durations (R12).
    PERFORM REPORT-STATS.

*> ---- M8 (task 7.3): the TUI Status_Line after an answer (R13) -------
*> Computes the two phase durations from the M6 clock readings (no new
*> timing, R13.2) and hands them with the counts and the Context_Limit to
*> the TUI's TU-STATUS, which renders the prefill / generation throughput
*> (with its own zero-duration guard) and Context_Used. TU-STATUS writes
*> only through the Output_Router. CB-CONTEXT is the effective Context_Limit
*> (default 2048 or the --context value). Reached only in TUI_Mode.
SHOW-STATUS.
    COMPUTE CB-STAT-PREFILL-SECS = CB-T1 - CB-T0
    COMPUTE CB-STAT-DECODE-SECS = CB-T3 - CB-T2
    CALL "TU-STATUS" USING CB-PROMPT-COUNT CB-EMITTED
                           CB-STAT-PREFILL-SECS CB-STAT-DECODE-SECS
                           CB-CONTEXT
    END-CALL.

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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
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
    *> M8b (task 3.2): in TUI_Mode refresh the Live_Stats_Panel once per
    *> emitted token (R4.2), after the token was streamed so CB-EMITTED and
    *> the decode-elapsed read reflect it. Reuse the existing PF-CLOCK entry
    *> (no new timing primitive, no new foreign call, R5.2/R5.3) for a fresh
    *> reading, then compute both throughputs guarded against a zero/negative
    *> duration and a zero count (R4.6, R5.5) so no division by zero occurs.
    *> OR-CURSOR-SAVE/-RESTORE (ESC7/ESC8) bracket the panel write: the panel
    *> row (CB-PANEL-ROW) is in the pinned header, outside the scroll region,
    *> and reached by absolute CUP, so rewriting it neither scrolls the
    *> conversation nor moves the logo, and the saved answer cursor (and SGR)
    *> is restored afterwards. The panel text never goes through ST-FEED, so
    *> the Streamer's word-wrap column, pending word and UTF-8 holdover are
    *> untouched and the answer wraps at exactly the same columns. OR-OPEN
    *> re-asserts the Normal Theme answer run; PF-FLUSH makes the refresh
    *> appear now. With the Color_Switch off every OR- call writes nothing,
    *> so Plain_Mode / --no-color do the arithmetic but emit zero bytes (R4.5,
    *> R10.2).
    IF UI-MODE = "T"
        CALL "PF-CLOCK" USING CB-LIVE-NOW END-CALL
        COMPUTE CB-LIVE-DECODE-SECS = CB-LIVE-NOW - CB-T2
        IF CB-LIVE-DECODE-SECS > 0 AND CB-EMITTED > 0
            COMPUTE CB-LIVE-TPS = CB-EMITTED / CB-LIVE-DECODE-SECS
        ELSE
            MOVE 0 TO CB-LIVE-TPS
        END-IF
        COMPUTE CB-LIVE-PREFILL-SECS = CB-T1 - CB-T0
        IF CB-LIVE-PREFILL-SECS > 0 AND CB-PROMPT-COUNT > 0
            COMPUTE CB-LIVE-PREFILL-TPS =
                CB-PROMPT-COUNT / CB-LIVE-PREFILL-SECS
        ELSE
            MOVE 0 TO CB-LIVE-PREFILL-TPS
        END-IF
        CALL "OR-CURSOR-SAVE" END-CALL
        CALL "TU-STATS-PANEL" USING CB-LIVE-PREFILL-TPS CB-LIVE-TPS
        END-CALL
        CALL "OR-CURSOR-RESTORE" END-CALL
        CALL "OR-OPEN" USING CB-ANSWER-INTENSITY END-CALL
        CALL "PF-FLUSH" END-CALL
    END-IF
    COMPUTE CB-POS = CB-PROMPT-COUNT + CB-EMITTED - 1
    CALL "FW-TOKEN" USING SM-RESULT-ID CB-POS CB-LOGITS
    END-CALL
    IF RETURN-CODE NOT = 0
        PERFORM FAIL-FORWARD
    END-IF.

*> ---- emit one token: decode -> Streamer -> (trace) -----------------
*> TK-DECODE turns the single id into its stored UTF-8 bytes; M8 (task 4.3)
*> hands those bytes to the Streamer with CALL "ST-FEED" instead of writing
*> them directly, so the Streamer owns the DISPLAY ... WITH NO ADVANCING and
*> the flush (R5.1-R5.3): it releases only complete UTF-8 characters and, in
*> Plain_Mode, writes each straight out with no wrap and no escape, so the
*> whole stdout stream still equals the decode of the emitted ids with
*> nothing added (R7.1, R7.2, R8.1). CB-DEC-OUT is passed BY REFERENCE with
*> no copy: ui-args.cpy sizes the Streamer's ST-IN to this same 64 KiB
*> buffer. PF-FLUSH is no longer called here; ST-FEED flushes after each
*> token (R5.3). With --trace-ids the id is written as a base-ten line to
*> stderr (R11.3); without it nothing goes to stderr (R11.4). Only decoded
*> bytes reach stdout, the trace only stderr (R11.5, R11.6).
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
        CALL "ST-ABORT" END-CALL
        PERFORM TEARDOWN-FULLSCREEN
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    IF CB-DEC-LEN > 0
        CALL "ST-FEED" USING CB-DEC-OUT CB-DEC-LEN
        END-CALL
    END-IF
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
    CALL "ST-ABORT" END-CALL
    PERFORM TEARDOWN-FULLSCREEN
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
