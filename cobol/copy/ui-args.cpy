*> cobol/copy/ui-args.cpy
*> Caller-side argument mirrors for the M8 UI modules. The Output_Router
*> (OR-), Streamer (ST-), and TUI (TU-) declare their ENTRY ... USING items
*> in their own LINKAGE SECTION, because an ENTRY parameter must be a
*> LINKAGE item. A *caller* of those entries (the main program and the M8
*> test drivers) needs matching WORKING-STORAGE records to pass BY
*> REFERENCE, so this copybook holds those records. It is the same split
*> tokenizer.cpy documents: the runtime module owns the LINKAGE layout, the
*> callers mirror it in WORKING-STORAGE.
*>
*> COBOL note: these are plain WORKING-STORAGE records (no LINKAGE header),
*> so a caller COPYs this into its WORKING-STORAGE. A caller passes, for
*> example, CALL "OR-OPEN" USING OR-INTENSITY, and the router's LINKAGE
*> OR-INTENSITY is bound to this storage for that call.
*>
*> The TU- argument records are added by their own tasks (the TUI in tasks
*> 3.1 and 3.2); task 1.1 contributed the Output_Router arguments and task
*> 2.1 adds the Streamer arguments below.

*> ==== Output_Router (OUTPUT-ROUTER, OR-) arguments ====
*> OR-INTENSITY: 1 Dim, 2 Normal, 3 Bright (the second OR-SGR subscript).
01  OR-INTENSITY  BINARY-LONG.
*> OR-WRITE's discrete styled element: OR-TEXT(1:OR-LEN) is the text, and
*> OR-NL = "Y" appends one trailing newline after the style reset.
01  OR-TEXT       PIC X(320).
01  OR-LEN        BINARY-LONG.
01  OR-NL         PIC X.
*> OR-CURSOR's shape selector: 1 selects the steady Block_Cursor
*> (ESC[2 q), 0 restores the Default_Cursor (ESC[0 q). OR-CLEAR takes no
*> argument, so it has no mirror record here.
01  OR-CURSOR-SHAPE  BINARY-LONG.
*> Full-screen (M8b) arguments. OR-SCROLL-REGION takes the DECSTBM top and
*> bottom rows; OR-CURSOR-POS takes the CUP row and column (all 1-based).
*> OR-ALT-ENTER/OR-ALT-LEAVE/OR-SCROLL-RESET/OR-CURSOR-SAVE/OR-CURSOR-RESTORE
*> take no argument, so like OR-CLEAR they have no mirror record here.
01  OR-TOP         BINARY-LONG.
01  OR-BOTTOM      BINARY-LONG.
01  OR-ROW         BINARY-LONG.
01  OR-COL         BINARY-LONG.
*> OR-CURSOR-COLOR's mode (M8c): 1 = set the green cursor colour (OSC 12),
*> 0 = reset it to the terminal default (OSC 112).
01  OR-CC-MODE     BINARY-LONG.

*> ==== Streamer (STREAMER, ST-) arguments ====
*> ST-FEED consumes one token's raw UTF-8 bytes: ST-IN(1:ST-IN-LEN). ST-IN
*> is 64 KiB wide to match the Generator's TK-DECODE output buffer
*> (CB-DEC-OUT in cobol/cobotron.cob), so the task 4.3 wiring can pass that
*> buffer straight through with no copy. ST-BEGIN / ST-END / ST-ABORT take
*> no arguments, so they have no mirror record here.
01  ST-IN         PIC X(65536).
01  ST-IN-LEN     BINARY-LONG.
