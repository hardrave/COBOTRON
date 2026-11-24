*> cobol/copy/banner.cpy
*> Static banner data for the M8 TUI (cobol/tui.cob). Pure VALUE data: the
*> ASCII-art Logo, the Title_Bar text, the model name, and a rule line.
*> There is NO runtime art generator anywhere in the tree; the Logo is a
*> fixed block of COBOL literals committed here and rendered as-is by the
*> TUI through the Output_Router (R9.3). scripts/record-demo.sh may use a
*> tool to make the README GIF, but nothing in the runtime shells out.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - BN-LOGO is six consecutive FILLER rows, each PIC X(64). BN-LOGO-ROWS
*>    REDEFINES that same storage as a table of six PIC X(64) rows, so the
*>    TUI can index BN-LOGO-ROWS(1)..BN-LOGO-ROWS(6) in a loop without any
*>    runtime construction. REDEFINES means "a second name for the same
*>    bytes", so no storage is duplicated.
*>  - A backslash in a COBOL quote literal is an ordinary character (COBOL
*>    quote literals have no escape sequences), so the art's "\" bytes are
*>    written exactly as they appear here.
*>  - VALUE ALL "=" fills BN-RULE with 64 '=' bytes (a double-rule line).
*>  - The BN- prefix keeps these data names clear of COBOL reserved words.
01  BN-LOGO.
    05  FILLER PIC X(64) VALUE
        "  ____   ___   ____   ___  _____ ____   ___  _   _".
    05  FILLER PIC X(64) VALUE
        " / ___| / _ \ | __ ) / _ \|_   _|  _ \ / _ \| \ | |".
    05  FILLER PIC X(64) VALUE
        "| |    | | | ||  _ \| | | | | | | |_) | | | |  \| |".
    05  FILLER PIC X(64) VALUE
        "| |___ | |_| || |_) | |_| | | | |  _ <| |_| | |\  |".
    05  FILLER PIC X(64) VALUE
        " \____| \___/ |____/ \___/  |_| |_| \_\\___/|_| \_|".
    05  FILLER PIC X(64) VALUE SPACES.
01  BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(64) OCCURS 6 TIMES.
01  BN-TITLE  PIC X(64) VALUE "COBOTRON  -  COBOL inference core".
01  BN-MODEL  PIC X(64) VALUE "Llama 3.2 1B Instruct".
01  BN-RULE   PIC X(64) VALUE ALL "=".
