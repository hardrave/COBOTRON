*> cobol/copy/ui-state.cpy
*> The shared UI state for M8. One EXTERNAL record, written once by the
*> main program (cobol/cobotron.cob) after it has chosen the Output_Mode,
*> the Color_Switch, the Theme, and the terminal size, and read by the
*> Output_Router, the Streamer, and the TUI. The main program sets it; the
*> three UI modules read it, so the mode/theme/colour/wrap width do not
*> have to be threaded through every CALL.
*>
*> COBOL note (the maintainer does not read COBOL; one line each):
*>  - EXTERNAL gives every separately compiled program in the run unit the
*>    *same single* storage instance when each describes the record
*>    identically (the TK-SHARED idiom this repo already uses in
*>    tokenizer.cpy). A program COPYs this into its WORKING-STORAGE and the
*>    runtime binds them all to one block of memory.
*>  - An EXTERNAL item may carry no VALUE clause; the runtime zero-fills the
*>    storage, so UI-COLOR-SWITCH / UI-MODE start as low-values (not "Y"),
*>    which the router reads as "colour off" until the main program sets it.
*>  - This copybook contributes WORKING-STORAGE items only (no LINKAGE
*>    header), so a program may COPY it anywhere in its WORKING-STORAGE and
*>    still open its own LINKAGE SECTION afterwards. The caller-side entry
*>    argument records live in the separate copybook ui-args.cpy.
*>  - The UI- prefix keeps these data names clear of COBOL reserved words.
01  UI-STATE EXTERNAL.
    05  UI-MODE          PIC X.         *> "T" TUI_Mode, "P" Plain_Mode
    05  UI-COLOR-SWITCH  PIC X.         *> "Y" colour on, otherwise off
    05  UI-THEME         BINARY-LONG.   *> 1 Green, 2 Amber, 3 White
    05  UI-ROWS          BINARY-LONG.   *> terminal rows
    05  UI-COLS          BINARY-LONG.   *> terminal columns
    05  UI-WRAP-WIDTH    BINARY-LONG.   *> UI-COLS - 1 (Wrap_Width)
