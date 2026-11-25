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
*>   CALL "OR-ALT-ENTER"                     enter the alternate screen
*>   CALL "OR-ALT-LEAVE"                     leave the alternate screen
*>   CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM  set DECSTBM region
*>   CALL "OR-SCROLL-RESET"                  clear the DECSTBM region
*>   CALL "OR-CURSOR-POS" USING OR-ROW OR-COL  absolute cursor move (CUP)
*>   CALL "OR-CURSOR-SAVE"                   save cursor + SGR (DECSC, ESC7)
*>   CALL "OR-CURSOR-RESTORE"                restore cursor + SGR (DECRC, ESC8)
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
*> The BEL byte (0x07) terminates an OSC (Operating System Command)
*> sequence. OR-CURSOR-COLOR writes OSC sequences (ESC ] ... BEL), which
*> set/reset the cursor colour; BEL lives only here with the escape byte.
01  OR-BEL           PIC X VALUE X"07".

*> Scratch for building the DECSTBM (OR-SCROLL-REGION) and CUP
*> (OR-CURSOR-POS) numeric parameters, the M6 CB-SEC-ED / M8a TU-TPS-ED
*> idiom: a BINARY-LONG is MOVEd into a numeric-edited PIC Z(4)9 that
*> suppresses leading zeros to spaces, then to a plain PIC X field so
*> FUNCTION TRIM can drop the padding before the digits reach the terminal.
*> Two pairs so both parameters of one sequence survive a single DISPLAY.
01  OR-NUM-ED       PIC Z(4)9.
01  OR-NUM-TXT      PIC X(5).
01  OR-NUM-ED2      PIC Z(4)9.
01  OR-NUM-TXT2     PIC X(5).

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
*> OR-SCROLL-REGION's DECSTBM top/bottom rows and OR-CURSOR-POS's CUP
*> row/column (all 1-based). The callers mirror these in ui-args.cpy.
01  OR-TOP         BINARY-LONG.
01  OR-BOTTOM      BINARY-LONG.
01  OR-ROW         BINARY-LONG.
01  OR-COL         BINARY-LONG.
*> OR-CURSOR-COLOR's mode: 1 = set the green cursor colour, 0 = reset it
*> to the terminal default. The caller mirrors this in ui-args.cpy.
01  OR-CC-MODE     BINARY-LONG.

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

*> ---- OR-ALT-ENTER: switch to the alternate screen buffer -----------
*> Writes ESC[?1049h (DECSET 1049: save the cursor and enter the alternate
*> screen), or nothing when the Color_Switch is off (R6.1, R1.3).
ENTRY "OR-ALT-ENTER".
    PERFORM OR-EMIT-ALT-ENTER
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-ALT-LEAVE: restore the main screen buffer ------------------
*> Writes ESC[?1049l (DECRST 1049: leave the alternate screen and restore
*> the main screen), or nothing when the Color_Switch is off (R6.1, R8.1).
ENTRY "OR-ALT-LEAVE".
    PERFORM OR-EMIT-ALT-LEAVE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-SCROLL-REGION: set the DECSTBM scrolling region ------------
*> Writes ESC[{top};{bottom}r (DECSTBM: confine scrolling to rows
*> top..bottom, 1-based), or nothing when the Color_Switch is off (R6.3).
ENTRY "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM.
    PERFORM OR-EMIT-SCROLL-REGION
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-SCROLL-RESET: clear the scrolling region -------------------
*> Writes ESC[r (DECSTBM with no parameters: the whole screen scrolls
*> again), or nothing when the Color_Switch is off (R6.3, R8.1).
ENTRY "OR-SCROLL-RESET".
    PERFORM OR-EMIT-SCROLL-RESET
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CURSOR-POS: move the cursor to an absolute cell ------------
*> Writes ESC[{row};{col}H (CUP: cursor to row/column, 1-based), or nothing
*> when the Color_Switch is off (R6.4).
ENTRY "OR-CURSOR-POS" USING OR-ROW OR-COL.
    PERFORM OR-EMIT-CURSOR-POS
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CURSOR-SAVE: save cursor position and SGR ------------------
*> Writes ESC7 (DECSC, a TWO-byte sequence: the escape byte then a literal
*> '7', NOT a CSI "[" form). Per the DEC spec DECSC saves the cursor
*> position AND the current SGR together. Nothing when colour is off (R6.5).
ENTRY "OR-CURSOR-SAVE".
    PERFORM OR-EMIT-CURSOR-SAVE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CURSOR-RESTORE: restore cursor position and SGR ------------
*> Writes ESC8 (DECRC, the two-byte companion of DECSC: escape then a
*> literal '8', NOT a CSI form). It restores the cursor position AND the
*> SGR DECSC saved. Nothing when the Color_Switch is off (R6.5).
ENTRY "OR-CURSOR-RESTORE".
    PERFORM OR-EMIT-CURSOR-RESTORE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- OR-CURSOR-COLOR: set or reset the cursor colour ---------------
*> Mode 1 sets the green cursor (OSC 12), mode 0 resets it to the terminal
*> default (OSC 112). Writes nothing when the Color_Switch is off (R7.2,
*> R7.3).
ENTRY "OR-CURSOR-COLOR" USING OR-CC-MODE.
    PERFORM OR-EMIT-CURSOR-COLOR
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

*> Enter the alternate screen: ESC[?1049h, or nothing when colour is off.
OR-EMIT-ALT-ENTER.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "[?1049h" WITH NO ADVANCING
    END-IF.

*> Leave the alternate screen: ESC[?1049l, or nothing when colour is off.
OR-EMIT-ALT-LEAVE.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "[?1049l" WITH NO ADVANCING
    END-IF.

*> Set the DECSTBM region: ESC[{top};{bottom}r. The top/bottom BINARY-LONGs
*> are rendered through the Z(4)9 numeric-edited + PIC X + FUNCTION TRIM
*> idiom so only the significant digits reach the terminal. Two separate
*> pairs so both parameters survive one DISPLAY. Nothing when colour is off.
OR-EMIT-SCROLL-REGION.
    IF UI-COLOR-SWITCH = "Y"
        MOVE OR-TOP TO OR-NUM-ED
        MOVE OR-NUM-ED TO OR-NUM-TXT
        MOVE OR-BOTTOM TO OR-NUM-ED2
        MOVE OR-NUM-ED2 TO OR-NUM-TXT2
        DISPLAY OR-ESC "["
                FUNCTION TRIM (OR-NUM-TXT)
                ";"
                FUNCTION TRIM (OR-NUM-TXT2)
                "r"
                WITH NO ADVANCING
    END-IF.

*> Clear the DECSTBM region: ESC[r, or nothing when colour is off.
OR-EMIT-SCROLL-RESET.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "[r" WITH NO ADVANCING
    END-IF.

*> Absolute cursor move (CUP): ESC[{row};{col}H, built with the same
*> numeric-edited + FUNCTION TRIM idiom. Nothing when colour is off.
OR-EMIT-CURSOR-POS.
    IF UI-COLOR-SWITCH = "Y"
        MOVE OR-ROW TO OR-NUM-ED
        MOVE OR-NUM-ED TO OR-NUM-TXT
        MOVE OR-COL TO OR-NUM-ED2
        MOVE OR-NUM-ED2 TO OR-NUM-TXT2
        DISPLAY OR-ESC "["
                FUNCTION TRIM (OR-NUM-TXT)
                ";"
                FUNCTION TRIM (OR-NUM-TXT2)
                "H"
                WITH NO ADVANCING
    END-IF.

*> Save cursor + SGR (DECSC): the two-byte ESC7, not a CSI form. Nothing
*> when the Color_Switch is off.
OR-EMIT-CURSOR-SAVE.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "7" WITH NO ADVANCING
    END-IF.

*> Restore cursor + SGR (DECRC): the two-byte ESC8, not a CSI form. Nothing
*> when the Color_Switch is off.
OR-EMIT-CURSOR-RESTORE.
    IF UI-COLOR-SWITCH = "Y"
        DISPLAY OR-ESC "8" WITH NO ADVANCING
    END-IF.

*> Set or reset the cursor colour. This is an OSC (Operating System
*> Command) sequence: ESC ] <code> ... terminated by the BEL byte (0x07),
*> NOT a CSI ESC [ form. Mode 1 writes OSC 12 setting the cursor to the
*> green #00ff00 (matching the theme's SGR 32 foreground); any other mode
*> writes OSC 112 resetting the cursor colour to the terminal default.
*> Nothing when the Color_Switch is off (R7.2, R7.3).
OR-EMIT-CURSOR-COLOR.
    IF UI-COLOR-SWITCH = "Y"
        IF OR-CC-MODE = 1
            DISPLAY OR-ESC "]12;#00ff00" OR-BEL WITH NO ADVANCING
        ELSE
            DISPLAY OR-ESC "]112" OR-BEL WITH NO ADVANCING
        END-IF
    END-IF.
