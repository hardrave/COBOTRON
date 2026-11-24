*> cobol/tui.cob (program-id TUI, data prefix TU-)
*> The TUI is pure presentation: it draws the banner, the rule lines, the
*> query prompt, and the answer label, and EVERY byte it writes goes out
*> through the Output_Router's OR-WRITE. The TUI therefore holds no ANSI
*> escape byte of its own (the router invariant R2.5): it passes text and
*> an Intensity code only. With the Color_Switch off, OR-WRITE writes the
*> bare text, so the same entries serve Plain_Mode with no second path.
*>
*> Entries (reached by CALLing the ENTRY name):
*>   CALL "TU-BANNER"        render the startup banner (R9)
*>   CALL "TU-RULE"          render one Dim double-rule line (R9.6)
*>   CALL "TU-QUERY-PROMPT"  render the Bright query prompt (R11.1)
*>   CALL "TU-ANSWER-LABEL"  render the Bright answer label (R12.2)
*>   CALL "TU-LOADING-STEP" USING TU-STEP-NAME TU-SECONDS
*>                           name one load step and its elapsed seconds (R10)
*>   CALL "TU-PREFILL" USING TU-PROMPT-COUNT
*>                           report the prompt token count (R12.1)
*>   CALL "TU-STATUS" USING TU-PROMPT-COUNT TU-EMITTED-COUNT
*>                          TU-PREFILL-SECS TU-DECODE-SECS TU-CONTEXT-LIMIT
*>                           the per-answer status line (R13)
*>
*> TU-STATUS renders ONE compact line, the Generation_Throughput in tok/s
*> only (R13.1): it computes TU-EMITTED-COUNT / decode seconds from the M6
*> counters (no new timing code, R13.2) with the zero-duration guard
*> (R13.4) -- the duration is tested > 0 before the divide, and the guard
*> value 0 is rendered when it is not, so no run divides by zero. The line
*> carries no id count, no duration in seconds, and no "cobotron:" text;
*> the detailed Diagnostic_Stats (counts, durations, context) stay on
*> standard error (the main program, R13.5). The main program still passes
*> its five CB- items (CB-PROMPT-COUNT, CB-EMITTED, CB-T1-CB-T0,
*> CB-T3-CB-T2, CB-CONTEXT) so the USING signature is unchanged; only
*> TU-EMITTED-COUNT and the decode duration are now read.
*> TU-LOADING-STEP renders only the name and
*> the seconds it is handed -- the main program reads PF-CLOCK (R10.3), this
*> entry reads no clock of its own.
*>
*> The banner is the Title_Bar (COBOTRON, the "COBOL inference core"
*> phrase, and the model name "Llama 3.2 1B Instruct") between two Dim rule
*> lines, the ASCII-art Logo at Bright, a Facts_Line reporting 16 layers /
*> 32 heads / context 2048 / the live OpenBLAS thread count, and a
*> Ready_Line. The Facts_Line's thread count is read through the M2
*> BLAS_Wrapper entry BL-THREAD-COUNT, not computed here, so the TUI adds
*> no new foreign call (R9.4, design "no new foreign call" mapping).
*>
*> Intensity codes (the OR-WRITE argument): 1 Dim, 2 Normal, 3 Bright.
*> Rule lines go Dim (R9.6); headings and the prompt go Bright (R9.7); the
*> Facts_Line and Ready_Line go Normal.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - COPYing banner.cpy brings in the static Logo/title data; COPYing
*>    ui-args.cpy brings in the OR-WRITE argument record (OR-TEXT/OR-LEN/
*>    OR-INTENSITY/OR-NL) this program fills before each CALL "OR-WRITE".
*>  - CALL "BL-THREAD-COUNT" USING a BINARY-LONG is a COBOL CALL to the
*>    BLAS wrapper entry, not a foreign call; it returns the active thread
*>    count (0 in RETURN-CODE on success, -1 on failure).
*>  - FUNCTION TRIM (x TRAILING) drops a field's trailing spaces so OR-LEN
*>    is the real text length, not the padded PIC width. The query prompt
*>    keeps its trailing space, so it uses a fixed length rather than TRIM.
*>  - The "·" bytes in the Facts_Line literal are a UTF-8 middle dot (two
*>    bytes each); COBOL writes them verbatim and OR-WRITE passes them
*>    through unchanged.
*>  - Every ENTRY ends with GOBACK and the helper paragraphs sit after the
*>    last ENTRY, so control never falls out of one entry into the next
*>    (the ordering whose violation crashed PF-MAP-FILE in M2).
IDENTIFICATION DIVISION.
PROGRAM-ID. TUI.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- fixed presentation text ---------------------------------------
01  TU-PROMPT       PIC X(6)  VALUE "USER: ".
01  TU-LABEL        PIC X(16) VALUE "COBOTRON:".
01  TU-READY        PIC X(80) VALUE
    "Core online. Type a question; /new starts fresh; exit or /exit leaves.".

*> ---- work items ----------------------------------------------------
01  TU-IDX          BINARY-LONG.
01  TU-THREADS      BINARY-LONG VALUE 1.
01  TU-THREADS-ED   PIC ZZZZ9.
01  TU-PTR          BINARY-LONG.

*> ---- status-line work items (TU-STATUS, R13) -----------------------
*> TU-TPS is a computed throughput (tokens per second, a COMP-2 so a value
*> below 1 keeps its fraction). The edited pictures render a count, a
*> duration in seconds (3 decimals), and a throughput (2 decimals) with the
*> leading zeros suppressed to spaces; each is MOVEd to a plain PIC X field
*> so FUNCTION TRIM can drop the padding before the line is assembled (the
*> M6 CB-SEC-ED idiom). TU-USED is Context_Used = prompt + emitted ids.
01  TU-TPS          COMP-2.
01  TU-TPS-ED       PIC -(5)9.9(2).
01  TU-SEC-ED       PIC -(5)9.9(3).
01  TU-INT-ED       PIC Z(6)9.
01  TU-USED         BINARY-LONG.
01  TU-CNT-TXT      PIC X(16).
01  TU-SEC-TXT      PIC X(16).
01  TU-TPS-TXT      PIC X(16).
01  TU-LIM-TXT      PIC X(16).

*> The static banner data (Logo, Title_Bar text, model name, rule).
   COPY "banner.cpy".
*> The OR-WRITE argument record this program fills and passes BY REFERENCE.
   COPY "ui-args.cpy".

LINKAGE SECTION.
*> The arguments of the three render entries that take parameters. An ENTRY
*> parameter must be a LINKAGE item (it is bound to the caller's storage for
*> the duration of the call), so the TUI owns these here, exactly as
*> OUTPUT-ROUTER owns the OR- arguments and STREAMER owns ST-IN/ST-IN-LEN in
*> their own LINKAGE. A caller (the main program and the test driver)
*> declares matching WORKING-STORAGE and passes BY REFERENCE; COBOL binds by
*> position, not by name, so the caller's field names need not match these.
*> These TU- names are kept distinct from the OR-/ST- names COPYd from
*> ui-args.cpy above, so nothing is declared twice in this program.
01  TU-STEP-NAME      PIC X(32).      *> a load step's name (TU-LOADING-STEP)
01  TU-SECONDS        COMP-2.         *> that step's elapsed seconds
01  TU-PROMPT-COUNT   BINARY-LONG.    *> prompt token count
01  TU-EMITTED-COUNT  BINARY-LONG.    *> emitted token count
01  TU-PREFILL-SECS   COMP-2.         *> Prefill_Phase duration (CB-T1-CB-T0)
01  TU-DECODE-SECS    COMP-2.         *> Decode_Phase duration (CB-T3-CB-T2)
01  TU-CONTEXT-LIMIT  BINARY-LONG.    *> Context_Limit (2048)

PROCEDURE DIVISION.
*> Primary entry: a CALL by the program-id just returns cleanly. Real
*> callers reach the ENTRY points below.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-BANNER: the full startup banner (R9.1-R9.5) ----------------
ENTRY "TU-BANNER".
    PERFORM TU-GET-THREADS
    PERFORM TU-EMIT-RULE
    MOVE BN-TITLE TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-TITLE TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE BN-MODEL TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-MODEL TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    PERFORM TU-EMIT-RULE
    PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 6
        MOVE BN-LOGO-ROWS (TU-IDX) TO OR-TEXT
        MOVE 64 TO OR-LEN
        MOVE 3 TO OR-INTENSITY
        MOVE "Y" TO OR-NL
        PERFORM TU-WRITE
    END-PERFORM
    PERFORM TU-BUILD-FACTS
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE TU-READY TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (TU-READY TRAILING))
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-RULE: one Dim double-rule line (R9.6) ----------------------
ENTRY "TU-RULE".
    PERFORM TU-EMIT-RULE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-QUERY-PROMPT: the Bright "USER: " label, run left open -----
*> Opens a Bright styled run through the router (OR-OPEN), writes the
*> label text inside that open run, and selects the steady Block_Cursor
*> (OR-CURSOR shape 1). The run is left OPEN on purpose: the caller does
*> the ACCEPT and then OR-CLOSE, so the user's echoed input stays in the
*> Theme colour (R11.1, R19.3) -- the same open-run-closed-by-caller
*> shape the streamed answer uses. COBOL note: the label text is written
*> with a bare DISPLAY (not OR-WRITE, which would close the run); that is
*> allowed because the label holds no escape byte, so every escape byte
*> still originates inside the router (the router invariant R2.5).
ENTRY "TU-QUERY-PROMPT".
    MOVE 3 TO OR-INTENSITY
    CALL "OR-OPEN" USING OR-INTENSITY
    END-CALL
    DISPLAY TU-PROMPT WITH NO ADVANCING
    MOVE 1 TO OR-CURSOR-SHAPE
    CALL "OR-CURSOR" USING OR-CURSOR-SHAPE
    END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-ANSWER-LABEL: the Bright answer label (R12.2) --------------
ENTRY "TU-ANSWER-LABEL".
    MOVE TU-LABEL TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (TU-LABEL TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-LOADING-STEP: name one load step + its elapsed seconds -----
*> Called by the main program as each startup step finishes, with the
*> seconds it took from PF-CLOCK (R10.3). This entry renders the name and
*> the number it is handed -- a per-step figure, not a live counter -- so
*> the startup never looks hung (R10.1, R10.2). Normal Intensity.
ENTRY "TU-LOADING-STEP" USING TU-STEP-NAME TU-SECONDS.
    MOVE TU-SECONDS TO TU-SEC-ED
    MOVE TU-SEC-ED TO TU-SEC-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING "  loaded " DELIMITED BY SIZE
           FUNCTION TRIM (TU-STEP-NAME TRAILING) DELIMITED BY SIZE
           " in " DELIMITED BY SIZE
           FUNCTION TRIM (TU-SEC-TXT) DELIMITED BY SIZE
           " s" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-PREFILL: report the prompt token count (R12.1) -------------
ENTRY "TU-PREFILL" USING TU-PROMPT-COUNT.
    MOVE TU-PROMPT-COUNT TO TU-INT-ED
    MOVE TU-INT-ED TO TU-CNT-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING "prefill:  " DELIMITED BY SIZE
           FUNCTION TRIM (TU-CNT-TXT) DELIMITED BY SIZE
           " prompt tokens" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-STATUS: the compact per-answer status line (R13.1) ---------
*> Renders ONE compact line reporting only the Generation_Throughput in
*> tok/s, in the Theme colour (Normal Intensity). It carries no id count,
*> no duration in seconds, and no "cobotron:" text (R13.1): the detailed
*> Diagnostic_Stats stay on standard error (the main program, R13.5). The
*> throughput is computed from the passed-in M6 counters (no new timing
*> code, R13.2) with the zero-duration guard (R13.4), so no run divides by
*> zero. The four other USING items are kept for the stable signature the
*> main program already passes, but only TU-EMITTED-COUNT and
*> TU-DECODE-SECS are now used.
ENTRY "TU-STATUS" USING TU-PROMPT-COUNT TU-EMITTED-COUNT
                        TU-PREFILL-SECS TU-DECODE-SECS TU-CONTEXT-LIMIT.
    PERFORM TU-EMIT-DECODE-STAT
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after the last ENTRY) ======================

*> Read the active OpenBLAS thread count through the BLAS wrapper for the
*> Facts_Line; leave the default (1) if the wrapper reports a failure.
TU-GET-THREADS.
    MOVE 1 TO TU-THREADS
    CALL "BL-THREAD-COUNT" USING TU-THREADS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO TU-THREADS
    END-IF.

*> Write the 64-column rule line at Dim Intensity with a trailing newline.
TU-EMIT-RULE.
    MOVE BN-RULE TO OR-TEXT
    MOVE 64 TO OR-LEN
    MOVE 1 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE.

*> Build the Facts_Line "16 layers · 32 heads · context 2048 · N BLAS
*> threads" into OR-TEXT, with N the live thread count.
TU-BUILD-FACTS.
    MOVE SPACES TO OR-TEXT
    MOVE TU-THREADS TO TU-THREADS-ED
    MOVE 1 TO TU-PTR
    STRING "16 layers · 32 heads · context 2048 · " DELIMITED BY SIZE
           FUNCTION TRIM (TU-THREADS-ED) DELIMITED BY SIZE
           " BLAS threads" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1.

*> The single styled-write funnel: every TUI byte leaves through OR-WRITE.
TU-WRITE.
    CALL "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL
    END-CALL.

*> The compact status line: "<tps> tok/s", the Generation_Throughput
*> only (R13.1). Generation_Throughput = TU-EMITTED-COUNT / decode
*> seconds, with the zero-duration guard (R13.4): divide only when the
*> duration is > 0, else render the guard value 0, so no run divides by
*> zero. Written at Normal Intensity (the Theme colour) with a trailing
*> newline. This helper reads the TU- LINKAGE items, so it is only ever
*> reached from TU-STATUS, which binds them; every ENTRY above ends with
*> GOBACK, so control never falls into it from elsewhere.
TU-EMIT-DECODE-STAT.
    IF TU-DECODE-SECS > 0
        COMPUTE TU-TPS = TU-EMITTED-COUNT / TU-DECODE-SECS
    ELSE
        MOVE 0 TO TU-TPS
    END-IF
    MOVE TU-TPS TO TU-TPS-ED
    MOVE TU-TPS-ED TO TU-TPS-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING FUNCTION TRIM (TU-TPS-TXT) DELIMITED BY SIZE
           " tok/s" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE.
