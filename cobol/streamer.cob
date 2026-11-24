*> cobol/streamer.cob (program-id STREAMER, data prefix ST-)
*> The Streamer sits between the Generator's per-token UTF-8 bytes and
*> standard output. Its one job in this task (M8 task 2.1) is the UTF-8
*> *holdover*: a token's decoded bytes may end in the middle of a
*> multi-byte character, or one character may be split across two tokens,
*> so the Streamer releases only *complete* UTF-8 characters and keeps the
*> incomplete tail as state that survives from one ST-FEED call to the next.
*> In TUI_Mode it also word-wraps the answer at the Wrap_Width on space
*> boundaries (task 2.2), chunks a word longer than the Wrap_Width onto its
*> own fresh lines (task 2.3, the FIX-1 rule, R6.5), and emits a model
*> newline as answer content distinct from a wrap break (task 2.3, R7.5).
*> The TUI styled run (OR-OPEN/OR-CLOSE) comes in the 4.3 wiring.
*>
*> Three kinds of line break appear in the TUI byte stream, and the three
*> dispositions make the R7.4 byte-parity reconstruction well defined:
*>   - word-boundary break: a newline the Streamer inserted *in place of*
*>     the pending inter-word separator run when the next word would overflow
*>     the line; reconstruction turns it back into exactly one space (R7.3).
*>   - mid-word break: a newline the Streamer inserted between the chunks of
*>     a word longer than the Wrap_Width; reconstruction deletes it with no
*>     space (R6.5).
*>   - model newline: a 0x0A byte the model itself produced, written as
*>     answer content; reconstruction leaves it alone (R7.5).
*>
*> Entries (reached by CALLing the ENTRY name):
*>   CALL "ST-BEGIN"                       reset the state for a fresh answer
*>   CALL "ST-FEED"  USING ST-IN ST-IN-LEN consume one token's raw bytes
*>   CALL "ST-END"                         flush any held bytes, finish
*>   CALL "ST-ABORT"                       flush on an aborted/early exit
*>
*> Plain_Mode (UI-MODE not "T"): each complete character is written straight
*> to standard output with no wrap break and no escape byte, then the output
*> is flushed, so the net bytes are exactly the decoded answer bytes in
*> order with nothing added or dropped (R7.1, R7.2). ST-BEGIN / ST-END call
*> no router entry in Plain_Mode.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - WORKING-STORAGE in a called sub-program keeps its values between
*>    CALLs (it is static), so the holdover state below *persists across*
*>    ST-FEED calls with no EXTERNAL record needed: that is how a character
*>    split over two tokens is reassembled (R5.5).
*>  - FUNCTION ORD(byte) returns the 1-based ordinal of a one-byte string in
*>    the native (ASCII) collating sequence, so ORD - 1 is the plain 0..255
*>    byte value the lead-byte ranges below compare against.
*>  - Reference modification ST-CHAR-BYTES(1:ST-CHAR-HAVE) is the holdover
*>    slice: the bytes of a character seen so far, at most 3 while waiting
*>    for the completing byte; ST-CHAR-BYTES(n:1) addresses the n-th byte.
*>  - DISPLAY ... WITH NO ADVANCING writes raw bytes with no line
*>    terminator, so the released characters form one unbroken byte run and
*>    the Streamer never writes an escape byte (the router invariant holds).
*>  - Every ENTRY ends with GOBACK and the two helper paragraphs sit after
*>    the last ENTRY, so control never falls out of one entry into the next
*>    (the ordering whose violation crashed PF-MAP-FILE in M2).
*>  - PF-FLUSH is the M2 platform wrapper (no arguments; it does
*>    fflush(NULL) internally); it is a COBOL CALL, not a foreign call, so
*>    the Streamer adds no new C/library dependency.
IDENTIFICATION DIVISION.
PROGRAM-ID. STREAMER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- holdover state (persists across ST-FEED calls) ----------------
*> ST-CHAR-BYTES assembles one UTF-8 character (1..4 bytes). ST-CHAR-NEED
*> is how many bytes the character needs, decoded from its lead byte;
*> ST-CHAR-HAVE is how many have arrived. While ST-CHAR-HAVE < ST-CHAR-NEED
*> the character is the holdover and nothing is released (R5.2).
01  ST-CHAR-BYTES   PIC X(4).
01  ST-CHAR-HAVE    BINARY-LONG VALUE 0.
01  ST-CHAR-NEED    BINARY-LONG VALUE 0.

*> ---- per-byte scratch ----------------------------------------------
01  ST-BYTE         BINARY-LONG.     *> current byte value 0..255
01  ST-IDX          BINARY-LONG.     *> index into ST-IN

*> ---- TUI word-wrap state (task 2.2; persists across ST-FEED calls) --
*> In TUI_Mode the Streamer does not write each character straight out;
*> it gathers a *word* (a run of non-space characters) and only writes it
*> when the word ends (a space arrives or the answer ends), so it can
*> decide whether the word still fits on the current line or has to move
*> whole to the next one (R6.1, R6.2, R6.3). ST-COL counts the display
*> columns already on the current line; ST-WORD-COLS counts the columns in
*> the pending word -- one column per Unicode character, so a multi-byte
*> glyph is one column and is never split mid-byte. ST-PENDING is the length
*> k of the pending *separator run*: a maximal run of inter-word spaces whose
*> bytes are not written yet (only the count is kept). COMMIT-WORD resolves
*> that run together with the word -- writing all k spaces when the group
*> fits, replacing the whole run with one word-boundary break when it does
*> not fit mid-line (R7.3), or dropping it when it does not fit at column 0.
01  ST-COL          BINARY-LONG VALUE 0.   *> columns written on this line
01  ST-WORD.
    05  ST-WORD-BYTES PIC X(65536).        *> the pending word's bytes
01  ST-WORD-LEN     BINARY-LONG VALUE 0.   *> bytes in ST-WORD
01  ST-WORD-COLS    BINARY-LONG VALUE 0.   *> display columns in ST-WORD
01  ST-WPOS         BINARY-LONG.           *> append position in ST-WORD
01  ST-PENDING      BINARY-LONG VALUE 0.   *> k: pending separator-run length
01  ST-SP-I         BINARY-LONG.           *> loop index writing k spaces
01  ST-NEWLINE      PIC X VALUE X"0A".     *> the line-break byte 0x0A

*> ---- over-long-word chunking scratch (task 2.3) --------------------
*> When the pending word is longer than the Wrap_Width it is laid down in
*> Wrap_Width-column chunks (R6.5). ST-WBPOS walks the word's bytes;
*> ST-WREM-COLS is how many columns of the word are still unwritten;
*> ST-CHUNK-BYTES is the byte length of the next chunk (one chunk is
*> Wrap_Width *characters*, which is Wrap_Width bytes only when the word is
*> ASCII, so ST-CHUNK-SPAN walks it character by character). ST-SCANPOS,
*> ST-CHUNK-C and ST-CHARLEN are the per-character scan state of that walk.
01  ST-WBPOS        BINARY-LONG.           *> byte cursor into ST-WORD
01  ST-WREM-COLS    BINARY-LONG.           *> columns of ST-WORD left to write
01  ST-CHUNK-BYTES  BINARY-LONG.           *> bytes in the current chunk
01  ST-SCANPOS      BINARY-LONG.           *> scan cursor for ST-CHUNK-SPAN
01  ST-CHUNK-C      BINARY-LONG.           *> character counter in a chunk
01  ST-CHARLEN      BINARY-LONG.           *> byte length of one scanned char

*> The shared UI state: UI-MODE is read here to tell Plain_Mode from
*> TUI_Mode, and UI-WRAP-WIDTH (the Wrap_Width, UI-COLS - 1) is the column
*> at which TUI_Mode word-wraps. The main program sets both before any feed.
   COPY "ui-state.cpy".

LINKAGE SECTION.
*> ST-FEED's arguments (the callers mirror these in WORKING-STORAGE via
*> ui-args.cpy). ST-IN holds one token's raw UTF-8 bytes; ST-IN-LEN is how
*> many of them are valid.
01  ST-IN           PIC X(65536).
01  ST-IN-LEN       BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: a CALL by the program-id just returns cleanly. Real
*> callers reach the ENTRY points below.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- ST-BEGIN: reset the state machine for a fresh answer -----------
*> Resets both the UTF-8 holdover state and the TUI word-wrap state (the
*> line column, the pending word, and the pending separator) so a new
*> answer starts at column 0 with no carried-over word. No router entry is
*> called here yet; the TUI styled run (OR-OPEN/OR-CLOSE) is wired when the
*> Streamer is composed into cobotron.cob (task 4.3 / the 2.4 harness).
ENTRY "ST-BEGIN".
    MOVE 0 TO ST-CHAR-HAVE
    MOVE 0 TO ST-CHAR-NEED
    MOVE 0 TO ST-COL
    MOVE 0 TO ST-WORD-LEN
    MOVE 0 TO ST-WORD-COLS
    MOVE 0 TO ST-PENDING
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- ST-FEED: consume one token's raw UTF-8 bytes -------------------
*> Walk the token byte by byte through the holdover state machine, then
*> flush: a token's released characters are one run of output, so one
*> PF-FLUSH per feed pushes them out before the next (slow) forward pass
*> runs (R5.3).
ENTRY "ST-FEED" USING ST-IN ST-IN-LEN.
    PERFORM VARYING ST-IDX FROM 1 BY 1 UNTIL ST-IDX > ST-IN-LEN
        COMPUTE ST-BYTE = FUNCTION ORD (ST-IN (ST-IDX:1)) - 1
        PERFORM ST-CONSUME-BYTE
    END-PERFORM
    CALL "PF-FLUSH" END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- ST-END: finish the answer --------------------------------------
*> The full emitted-id stream is valid UTF-8, so the holdover is normally
*> empty here. If any bytes remain they are written as-is rather than
*> dropped, so Plain_Mode byte parity (no byte dropped, R7.1) is never
*> violated. Then flush (R5.4). No router entry in Plain_Mode.
ENTRY "ST-END".
*> In TUI_Mode the last word is still pending in ST-WORD (words are only
*> written when they end), so commit it before finishing (R5.4).
    IF UI-MODE = "T"
        PERFORM COMMIT-WORD
    END-IF
    IF ST-CHAR-HAVE > 0
        DISPLAY ST-CHAR-BYTES (1:ST-CHAR-HAVE) WITH NO ADVANCING
        MOVE 0 TO ST-CHAR-HAVE
        MOVE 0 TO ST-CHAR-NEED
    END-IF
    CALL "PF-FLUSH" END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- ST-ABORT: reset/flush on an early or aborted exit --------------
*> This flushes any buffered bytes (R8.2). The TUI styled-run reset
*> (OR-CLOSE) is wired when the Streamer is composed into cobotron.cob.
ENTRY "ST-ABORT".
    CALL "PF-FLUSH" END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after the last ENTRY) ======================

*> Fold one byte (ST-BYTE, value 0..255) into the character under assembly.
*> When no character is in progress (ST-CHAR-NEED = 0) the byte is a lead
*> byte: its top bits say how many bytes the character needs. A stray
*> continuation byte (0x80..0xBF) seen with no character in progress is
*> treated as a 1-byte character and passed through defensively. Each byte
*> is appended into ST-CHAR-BYTES; when the character is complete
*> (ST-CHAR-HAVE = ST-CHAR-NEED) it is released and the state resets.
ST-CONSUME-BYTE.
    IF ST-CHAR-NEED = 0
        EVALUATE TRUE
            WHEN ST-BYTE < 128          *> 0xxxxxxx  ASCII
                MOVE 1 TO ST-CHAR-NEED
            WHEN ST-BYTE < 192          *> 10xxxxxx  stray continuation
                MOVE 1 TO ST-CHAR-NEED
            WHEN ST-BYTE < 224          *> 110xxxxx  2-byte lead
                MOVE 2 TO ST-CHAR-NEED
            WHEN ST-BYTE < 240          *> 1110xxxx  3-byte lead
                MOVE 3 TO ST-CHAR-NEED
            WHEN OTHER                  *> 11110xxx  4-byte lead
                MOVE 4 TO ST-CHAR-NEED
        END-EVALUATE
        MOVE 0 TO ST-CHAR-HAVE
    END-IF
    ADD 1 TO ST-CHAR-HAVE
    MOVE ST-IN (ST-IDX:1) TO ST-CHAR-BYTES (ST-CHAR-HAVE:1)
    IF ST-CHAR-HAVE >= ST-CHAR-NEED
        PERFORM ST-RELEASE-CHAR
        MOVE 0 TO ST-CHAR-HAVE
        MOVE 0 TO ST-CHAR-NEED
    END-IF.

*> Release one complete character. In Plain_Mode it is written straight out
*> with no wrap break and no escape (so Plain_Mode output equals the decoded
*> bytes in order). In TUI_Mode it is classified and word-wrapped instead.
ST-RELEASE-CHAR.
    IF UI-MODE = "T"
        PERFORM ST-CLASSIFY-CHAR
    ELSE
        DISPLAY ST-CHAR-BYTES (1:ST-CHAR-NEED) WITH NO ADVANCING
    END-IF.

*> Classify one complete character for TUI_Mode word wrap. Three classes,
*> with the model newline kept explicitly distinct from a wrap break so
*> reconstruction (R7.4) is well defined:
*>  - A model newline (U+000A, a 1-byte character whose byte is 0x0A the
*>    model produced): commit the pending word (which resolves its own
*>    preceding separator run), then drop any pending separator run that now
*>    sits before the newline -- a run before a model newline is trailing
*>    whitespace on that line and is never written. Then write the 0x0A *as
*>    answer content* and reset the column to 0. This is a model newline,
*>    NOT a Streamer wrap break, so reconstruction leaves it alone (R7.5).
*>  - A U+0020 space (a 1-byte character whose byte is a blank) ends the
*>    current word: commit the word if one is open (so the run before it is
*>    resolved), then grow the pending separator run by one. The run's bytes
*>    are not written here; COMMIT-WORD resolves the whole run at once when
*>    the next word commits (preserving it when it fits, replacing it with
*>    one break when it does not fit mid-line, or dropping it at column 0).
*>  - A word character appends its bytes to ST-WORD and counts as exactly
*>    one display column, whatever its byte length (R6: a multi-byte glyph
*>    is one column and is never split mid-byte). A word longer than the
*>    Wrap_Width is chunked by COMMIT-WORD when it is committed.
ST-CLASSIFY-CHAR.
    EVALUATE TRUE
        WHEN ST-CHAR-NEED = 1 AND ST-CHAR-BYTES (1:1) = ST-NEWLINE
            IF ST-WORD-LEN > 0
                PERFORM COMMIT-WORD
            END-IF
            MOVE 0 TO ST-PENDING
            DISPLAY ST-NEWLINE WITH NO ADVANCING
            MOVE 0 TO ST-COL
        WHEN ST-CHAR-NEED = 1 AND ST-CHAR-BYTES (1:1) = " "
            IF ST-WORD-LEN > 0
                PERFORM COMMIT-WORD
            END-IF
            ADD 1 TO ST-PENDING
        WHEN OTHER
            COMPUTE ST-WPOS = ST-WORD-LEN + 1
            MOVE ST-CHAR-BYTES (1:ST-CHAR-NEED)
                TO ST-WORD-BYTES (ST-WPOS:ST-CHAR-NEED)
            ADD ST-CHAR-NEED TO ST-WORD-LEN
            ADD 1 TO ST-WORD-COLS
    END-EVALUATE.

*> Resolve the pending separator run of k spaces (ST-PENDING) together with
*> the pending word. This is where the wrap decision -- and the R7.3 "a
*> break replaces the run" rule -- lives. The single-space case is just
*> k = 1. Nothing to do when no word is pending; either way the run is
*> cleared on the way out.
*>  - At a line start (ST-COL = 0): if the leading run and the word fit
*>    (k + ST-WORD-COLS <= Wrap_Width) write the k spaces then the word, so
*>    leading indentation that fits is preserved byte for byte; otherwise
*>    drop the run (no break -- a break would open with a blank line) and
*>    write the word at column 0. Reconstruction reduces that dropped run to
*>    zero (including the leading run before a word longer than the line,
*>    which never fits).
*>  - Mid-line (ST-COL > 0, so k >= 1): if the whole group fits
*>    (ST-COL + k + ST-WORD-COLS <= Wrap_Width) write the k spaces then the
*>    word; otherwise write ONE Streamer-inserted word-boundary break *in
*>    place of the entire run* (R7.3) and start the word at column 0, so the
*>    word moves whole to the next line. Reconstruction turns that one break
*>    back into exactly one space.
*> In both fits branches the word is within the Wrap_Width, so it is written
*> whole; a word longer than the Wrap_Width only ever reaches ST-WRITE-WORD
*> on a fresh line at column 0, where ST-WRITE-WORD chunks it (R6.5). No
*> rendered line ever exceeds the Wrap_Width (R6.1, R6.4).
COMMIT-WORD.
    IF ST-WORD-LEN > 0
        IF ST-COL = 0
            IF ST-PENDING + ST-WORD-COLS <= UI-WRAP-WIDTH
                PERFORM ST-WRITE-SPACES
                PERFORM ST-WRITE-WORD
            ELSE
                PERFORM ST-WRITE-WORD
            END-IF
        ELSE
            IF ST-COL + ST-PENDING + ST-WORD-COLS <= UI-WRAP-WIDTH
                PERFORM ST-WRITE-SPACES
                PERFORM ST-WRITE-WORD
            ELSE
                DISPLAY ST-NEWLINE WITH NO ADVANCING
                MOVE 0 TO ST-COL
                PERFORM ST-WRITE-WORD
            END-IF
        END-IF
        MOVE 0 TO ST-WORD-LEN
        MOVE 0 TO ST-WORD-COLS
    END-IF
    MOVE 0 TO ST-PENDING.

*> Write the k pending separator spaces literally and advance the column by
*> k. Called only on the fits branches, so writing them never overflows the
*> line; the run is preserved byte for byte (R7.4).
ST-WRITE-SPACES.
    PERFORM VARYING ST-SP-I FROM 1 BY 1 UNTIL ST-SP-I > ST-PENDING
        DISPLAY " " WITH NO ADVANCING
    END-PERFORM
    ADD ST-PENDING TO ST-COL.

*> Write the pending word at the current column. A word within the
*> Wrap_Width is written whole; a word longer than the Wrap_Width is chunked
*> (R6.5). ST-WRITE-WORD is reached for an over-long word only at column 0
*> (the caller moved it to a fresh line), so each chunk starts at column 0
*> and no rendered line exceeds the Wrap_Width.
ST-WRITE-WORD.
    IF ST-WORD-COLS > UI-WRAP-WIDTH
        PERFORM ST-CHUNK-WORD
    ELSE
        DISPLAY ST-WORD-BYTES (1:ST-WORD-LEN) WITH NO ADVANCING
        ADD ST-WORD-COLS TO ST-COL
    END-IF.

*> Lay down a word longer than the Wrap_Width (R6.5, the FIX-1 rule) at a
*> fresh line start (ST-COL = 0, guaranteed by the caller). Write the word
*> in Wrap_Width-column chunks: each full chunk is followed by a
*> Streamer-inserted mid-word break (a newline reconstruction deletes with
*> no space), until the remainder fits. Because the word begins at column 0
*> and every chunk is at most Wrap_Width columns, no rendered line ever
*> exceeds the Wrap_Width. Leaves ST-COL at the remainder's column count.
ST-CHUNK-WORD.
    MOVE 1 TO ST-WBPOS
    MOVE ST-WORD-COLS TO ST-WREM-COLS
    PERFORM UNTIL ST-WREM-COLS <= UI-WRAP-WIDTH
        PERFORM ST-CHUNK-SPAN
        DISPLAY ST-WORD-BYTES (ST-WBPOS:ST-CHUNK-BYTES) WITH NO ADVANCING
        DISPLAY ST-NEWLINE WITH NO ADVANCING
        ADD ST-CHUNK-BYTES TO ST-WBPOS
        SUBTRACT UI-WRAP-WIDTH FROM ST-WREM-COLS
    END-PERFORM
    COMPUTE ST-CHUNK-BYTES = ST-WORD-LEN - ST-WBPOS + 1
    DISPLAY ST-WORD-BYTES (ST-WBPOS:ST-CHUNK-BYTES) WITH NO ADVANCING
    MOVE ST-WREM-COLS TO ST-COL.

*> How many bytes make up the next Wrap_Width characters of the pending
*> word, starting at the byte cursor ST-WBPOS. The word's bytes are a run
*> of whole UTF-8 characters (each was fully assembled before it was
*> appended), so a lead byte at the cursor tells the character's length and
*> the scan never lands mid-character. ST-CHUNK-BYTES is the sum.
ST-CHUNK-SPAN.
    MOVE 0 TO ST-CHUNK-BYTES
    MOVE ST-WBPOS TO ST-SCANPOS
    PERFORM VARYING ST-CHUNK-C FROM 1 BY 1
            UNTIL ST-CHUNK-C > UI-WRAP-WIDTH
        COMPUTE ST-BYTE = FUNCTION ORD (ST-WORD-BYTES (ST-SCANPOS:1)) - 1
        EVALUATE TRUE
            WHEN ST-BYTE < 128
                MOVE 1 TO ST-CHARLEN
            WHEN ST-BYTE < 192
                MOVE 1 TO ST-CHARLEN
            WHEN ST-BYTE < 224
                MOVE 2 TO ST-CHARLEN
            WHEN ST-BYTE < 240
                MOVE 3 TO ST-CHARLEN
            WHEN OTHER
                MOVE 4 TO ST-CHARLEN
        END-EVALUATE
        ADD ST-CHARLEN TO ST-CHUNK-BYTES
        ADD ST-CHARLEN TO ST-SCANPOS
    END-PERFORM.
