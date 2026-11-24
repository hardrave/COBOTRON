*> cobol/output-router.cob (program-id OUTPUT-ROUTER, data prefix OR-)
*> The ONE program in the whole tree that holds ANSI escape bytes. Every
*> styled write passes through it, so turning colour off is a single branch
*> inside OR-OPEN/OR-CLOSE, not a second code path. Callers pass text and an
*> Intensity code only; they never see an escape sequence.
*>
*> Entries (reached by CALLing the ENTRY name):
*>   CALL "OR-OPEN"  USING OR-INTENSITY        open a styled run
*>   CALL "OR-CLOSE"                           close the run (style reset)
*>   CALL "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL  one element
*>   CALL "OR-CURSOR" USING OR-CURSOR-SHAPE  select cursor shape
*>   CALL "OR-CLEAR"                         clear screen + home cursor
*> OR-OPEN/OR-CLOSE bracket the one run the Streamer fills with the answer
*> text; OR-WRITE is the discrete styled element the TUI uses for banner
*> lines, labels, rules, and the prompt. OR-CURSOR selects the Block_Cursor
*> (shape 1) or restores the Default_Cursor (shape 0); OR-CLEAR erases the
*> screen and homes the cursor. All cursor-shape and screen-clear escape
*> bytes live only here (the router invariant, R2.5/R2.6).
*>
*> The no-colour branch: when UI-COLOR-SWITCH (the EXTERNAL Color_Switch in
*> ui-state.cpy) is not "Y", no escape byte is written and the text passes
*> through unchanged. Plain_Mode is therefore one switch, not a code path.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - OR-ESC is X"1B" (the ASCII escape byte); the "[" and "m" and the
*>    OR-SGR parameter numbers are the only copies of escape data anywhere.
*>  - OR-SGR is a two-dimensional table: a flat VALUE'd layout (OR-SGR-TABLE)
*>    REDEFINES-d as a group of 3 themes each holding 3 Intensity payloads,
*>    so OR-SGR(theme, intensity) selects one SGR parameter string. COBOL
*>    forbids two OCCURS on one entry, so the two dimensions are a group
*>    OCCURS wrapping an elementary OCCURS.
*>  - FUNCTION TRIM drops the PIC X(12) field's trailing spaces so only the
*>    real parameter digits reach the terminal.
*>  - DISPLAY ... WITH NO ADVANCING writes bytes with no trailing newline,
*>    so an open sequence, the text, and the reset sit on one unbroken run.
*>  - Every ENTRY ends with GOBACK and the two helper paragraphs sit after
*>    the last ENTRY, so control never falls out of one entry into the next
*>    (the ordering whose violation crashed PF-MAP-FILE in M2).
*>  - COPYing ui-state.cpy declares the EXTERNAL UI-STATE this program reads
*>    (the main program is the writer); the OR- arguments are LINKAGE items.
IDENTIFICATION DIVISION.
PROGRAM-ID. OUTPUT-ROUTER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> The ASCII escape byte and the one newline byte. The escape byte lives
*> only here (the router invariant, R2.5).
01  OR-ESC          PIC X VALUE X"1B".
01  OR-NEWLINE      PIC X VALUE X"0A".

*> The SGR parameter table (the escape payload). Rows are themes
*> (1 Green, 2 Amber, 3 White); within a row the three Intensity payloads
*> are Dim (1), Normal (2), Bright (3). Dim is SGR 2, Normal 22, Bright 1;
*> the foreground is green 32, amber via the 256-colour code 38;5;214, and
*> white 37. The reset ESC[0m is written literally by OR-EMIT-CLOSE.
01  OR-SGR-TABLE.
    05  FILLER PIC X(12) VALUE "2;32".        *> green dim
    05  FILLER PIC X(12) VALUE "22;32".       *> green normal
    05  FILLER PIC X(12) VALUE "1;32".        *> green bright
    05  FILLER PIC X(12) VALUE "2;38;5;214".  *> amber dim
    05  FILLER PIC X(12) VALUE "22;38;5;214". *> amber normal
    05  FILLER PIC X(12) VALUE "1;38;5;214".  *> amber bright
    05  FILLER PIC X(12) VALUE "2;37".        *> white dim
    05  FILLER PIC X(12) VALUE "22;37".       *> white normal
    05  FILLER PIC X(12) VALUE "1;37".        *> white bright
01  OR-SGR-GRID REDEFINES OR-SGR-TABLE.
    05  OR-SGR-THEME OCCURS 3 TIMES.
        10  OR-SGR PIC X(12) OCCURS 3 TIMES.  *> OR-SGR(theme, intensity)

*> The shared UI state: UI-COLOR-SWITCH and UI-THEME are read here.
   COPY "ui-state.cpy".

LINKAGE SECTION.
*> The entry arguments (the callers mirror these in WORKING-STORAGE via
*> ui-args.cpy). OR-OPEN/OR-WRITE take OR-INTENSITY; OR-WRITE also takes the
*> text, its length, and the trailing-newline flag.
01  OR-INTENSITY  BINARY-LONG.
01  OR-TEXT       PIC X(256).
01  OR-LEN        BINARY-LONG.
01  OR-NL         PIC X.
*> OR-CURSOR's shape selector: 1 = steady Block_Cursor, 0 = Default_Cursor.
01  OR-CURSOR-SHAPE  BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: a CALL by the program-id just returns cleanly. Real
*> callers reach the ENTRY points below.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-OPEN: begin a styled run at the given Intensity -------------
ENTRY "OR-OPEN" USING OR-INTENSITY.
    PERFORM OR-EMIT-OPEN
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CLOSE: close the run so no styling persists (R2.4, R8.1) ----
ENTRY "OR-CLOSE".
    PERFORM OR-EMIT-CLOSE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-WRITE: one discrete styled element (R2.1) -------------------
*> Open at OR-INTENSITY, write OR-TEXT(1:OR-LEN), close, then a newline
*> when OR-NL = "Y". With colour off the open/close write nothing, so the
*> element is exactly its text (plus the optional newline).
ENTRY "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL.
    PERFORM OR-EMIT-OPEN
    IF OR-LEN > 0
        DISPLAY OR-TEXT(1:OR-LEN) WITH NO ADVANCING
    END-IF
    PERFORM OR-EMIT-CLOSE
    IF OR-NL = "Y"
        DISPLAY OR-NEWLINE WITH NO ADVANCING
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CURSOR: select the cursor shape (R2.6, R2.8) ---------------
*> Shape 1 selects the steady Block_Cursor, shape 0 restores the
*> Default_Cursor. Both are DECSCUSR sequences (note the literal space
*> before "q"). Writes nothing when the Color_Switch is off (R2.7).
ENTRY "OR-CURSOR" USING OR-CURSOR-SHAPE.
    PERFORM OR-EMIT-CURSOR
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CLEAR: erase the screen and home the cursor (R2.6, R2.8) ---
*> Writes ESC[2J (erase whole screen) then ESC[H (cursor to home), or
*> nothing when the Color_Switch is off (R2.7).
ENTRY "OR-CLEAR".
    PERFORM OR-EMIT-CLEAR
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after the last ENTRY) ======================
*> OR-EMIT-OPEN / OR-EMIT-CLOSE are the only places an escape byte is
*> written. They are PERFORMed, never fallen into, because every ENTRY
*> above ends with GOBACK.

*> Write ESC [ <params> m for the active Theme and OR-INTENSITY, or nothing
*> when the Color_Switch is off (R2.2, R2.3).
OR-EMIT-OPEN.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "["
                FUNCTION TRIM (OR-SGR (UI-THEME, OR-INTENSITY))
                "m"
                WITH NO ADVANCING
    END-IF.

*> Write the reset ESC[0m, or nothing when the Color_Switch is off (R2.4).
OR-EMIT-CLOSE.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "[0m" WITH NO ADVANCING
    END-IF.

*> Write the DECSCUSR cursor-shape escape for OR-CURSOR-SHAPE, or nothing
*> when the Color_Switch is off (R2.6, R2.7, R2.8). Shape 1 is the steady
*> Block_Cursor (ESC[2 q); any other value restores the Default_Cursor
*> (ESC[0 q). The literal space before "q" is part of the DECSCUSR syntax.
OR-EMIT-CURSOR.
    IF UI-COLOR-SWITCH = "Y"
        IF OR-CURSOR-SHAPE = 1
            DISPLAY OR-ESC "[2 q" WITH NO ADVANCING
        ELSE
            DISPLAY OR-ESC "[0 q" WITH NO ADVANCING
        END-IF
    END-IF.

*> Write the screen-clear-and-home escapes for OR-CLEAR, or nothing when
*> the Color_Switch is off (R2.6, R2.7, R2.8): ESC[2J erases the whole
*> screen, ESC[H moves the cursor to the home position.
OR-EMIT-CLEAR.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "[2J" OR-ESC "[H" WITH NO ADVANCING
    END-IF.
