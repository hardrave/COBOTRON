*> Throwaway spike (M8 question): when a COBOL program has put the
*> terminal in raw mode and is then killed by SIGTERM or SIGHUP, does
*> GnuCOBOL's runtime (libcob) run any cleanup that puts the terminal
*> back, or does the process just die leaving the terminal raw?
*>
*> This probe puts the tty in raw, no-echo mode exactly the way the
*> runtime's PF-RAW-MODE does: `stty raw -echo` through the SYSTEM
*> builtin, which acts on fd 0. It then prints a marker and blocks in
*> pause() forever. It NEVER restores the terminal, so whatever state the
*> terminal is left in after the process dies is libcob's doing, not the
*> program's. The harness spikes/tty-signal-probe.py runs this under a
*> pty, kills it with each signal, and reads the pty's termios before and
*> after to see whether anything restored it. Findings in spikes/NOTES.md.
IDENTIFICATION DIVISION.
PROGRAM-ID. TTY-SIGNAL.

DATA DIVISION.
WORKING-STORAGE SECTION.
01 SP-RC      BINARY-LONG.
*> A loop control that is never set, so the pause loop runs until a
*> signal takes the process down (COBOL falls through paragraphs, and a
*> plain STOP RUN would exit before we could be signalled).
01 SP-NEVER   BINARY-LONG VALUE 0.

PROCEDURE DIVISION.
MAIN.
    *> Raw, no-echo mode via the SYSTEM builtin (same call PF-RAW-MODE
    *> makes). stty acts on its stdin, fd 0, which the harness points at
    *> the pty slave.
    CALL "SYSTEM" USING "stty raw -echo" RETURNING SP-RC
    END-CALL
    *> Announce that raw mode is active, then fflush: DISPLAY output is
    *> buffered on a pipe/pty, so the harness would not see the marker
    *> until the buffer flushed on exit.
    DISPLAY "RAW-SET"
    CALL "fflush" USING BY VALUE 0 RETURNING SP-RC
    END-CALL
    *> Block until a signal. If libcob terminates the process on
    *> SIGTERM/SIGHUP we never come back from pause(). If it instead
    *> catches the signal and returns, pause() returns EINTR and we loop,
    *> so the process will not die on its own and the harness will see
    *> that the signal was swallowed.
    PERFORM UNTIL SP-NEVER = 1
        CALL "pause" RETURNING SP-RC
        END-CALL
    END-PERFORM
    *> Unreachable. Present only so the program is well formed.
    MOVE 0 TO RETURN-CODE
    STOP RUN.
