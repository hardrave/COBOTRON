*> cobol/copy/banner.cpy
*> Static banner data for the M8 TUI (cobol/tui.cob). Pure VALUE data: the
*> block-character Logo, the Title_Bar text, the model name, and a rule
*> line. There is NO runtime art generator anywhere in the tree; the Logo
*> is a fixed block of COBOL literals committed here and rendered as-is by
*> the TUI through the Output_Router (R9.3). scripts/record-demo.sh may use
*> a tool to make the README GIF, but nothing in the runtime shells out.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - BN-LOGO is EIGHT consecutive FILLER rows, each PIC X(320) (M8d, R1.2,
*>    R1.3). The art is a mix of 3-byte UTF-8 block glyphs (U+2588 █ full
*>    block and U+2591 ░ light shade; each encodes to three bytes with lead
*>    byte 0xE2) and 1-byte ASCII spaces (0x20) between the letters. The
*>    widest row is about 109 display columns and about 298 bytes, so the
*>    per-row field is PIC X(320): 320 >= ~298 holds the widest row whole,
*>    with margin (R1.3, R1.4).
*>  - BN-LOGO-ROWS REDEFINES that same storage as a table of EIGHT
*>    PIC X(320) rows, so the TUI can index BN-LOGO-ROWS(1)..BN-LOGO-ROWS(8)
*>    in a loop without any runtime construction. REDEFINES means "a second
*>    name for the same bytes", so no storage is duplicated.
*>  - Storage rule: FUNCTION TRIM (BN-LOGO-ROWS (i) TRAILING) drops the
*>    PIC X(320) trailing space padding past the art and leaves the art
*>    bytes exactly. The trimmed length MIXES 3-byte glyph cells and 1-byte
*>    space cells (the interior spacing between letters is a 1-byte 0x20,
*>    not a glyph), so the trimmed byte length is NOT a multiple of 3 and
*>    the display-width computation in cobol/tui.cob never divides by 3.
*>  - The new logo is about 109 display columns wide, wider than an
*>    80-column terminal; a narrower terminal wraps the rows. That is an
*>    accepted M8d limitation (R1.7), not a bug.
*>  - A backslash in a COBOL quote literal is an ordinary character (COBOL
*>    quote literals have no escape sequences), so any "\" byte is written
*>    exactly as it appears here.
*>  - VALUE ALL "=" fills BN-RULE with 64 '=' bytes (a double-rule line).
*>  - The BN- prefix keeps these data names clear of COBOL reserved words.
01  BN-LOGO.
    05  FILLER PIC X(320) VALUE
        "████████████  ████████████  ████████████  ████████████  ████████████  ████████████  ████████████  ███      ███".
    05  FILLER PIC X(320) VALUE
        "████████████  ████████████  ████████████  ████████████  ████████████  ████████████  ████████████  ████     ███".
    05  FILLER PIC X(320) VALUE
        "███           ███░░░░░░███  ███░░░░░░███  ███░░░░░░███      ███       ███░░░░░░███  ███░░░░░░███  █████    ███".
    05  FILLER PIC X(320) VALUE
        "███           ███░░░░░░███  ███░░░░░░███  ███░░░░░░███      ███       ███░░░░░░███  ███░░░░░░███  ██████   ███".
    05  FILLER PIC X(320) VALUE
        "███           ███░░░░░░███  ████████████  ███░░░░░░███      ███       ████████████  ███░░░░░░███  ███   ██████".
    05  FILLER PIC X(320) VALUE
        "███           ███░░░░░░███  ███░░░░░░███  ███░░░░░░███      ███       ███  ███      ███░░░░░░███  ███    █████".
    05  FILLER PIC X(320) VALUE
        "████████████  ████████████  ███░░░░░░███  ████████████      ███       ███   ███     ████████████  ███     ████".
    05  FILLER PIC X(320) VALUE
        "████████████  ████████████  ████████████  ████████████      ███       ███    ███    ████████████  ███      ███".
01  BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(320) OCCURS 8 TIMES.
01  BN-TITLE  PIC X(64) VALUE "COBOTRON  -  COBOL inference engine".
01  BN-MODEL  PIC X(64) VALUE "Llama 3.2 1B Instruct".
01  BN-RULE   PIC X(64) VALUE ALL "=".
