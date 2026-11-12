*> cobol/cobotron.cob (program-id COBOTRON)
*> The M5 run-unit main. A run unit needs exactly one primary program with a
*> main entry; the seven forward-pass operators (RMSNORM, ROPE-INIT, ROPE,
*> KV-CACHE, ATTENTION, FFN, FORWARD) are sub-programs reached by CALL. The
*> Makefile links all seven operator object modules into build/cobotron
*> (R13.2), so they are registered in the run unit even though this
*> placeholder body does not yet drive them. M6 replaces this body with the
*> generation loop and command line.
*>
*> COBOL note: this is the only program compiled with -x in the build/cobotron
*> link step, so it supplies the single C main(); the operator objects are
*> compiled with cobc -c (no -x) as modules with no main().
IDENTIFICATION DIVISION.
PROGRAM-ID. COBOTRON.

PROCEDURE DIVISION.
MAIN.
    DISPLAY "COBOTRON: M5 forward-pass run unit linked "
            "(generation CLI arrives in M6)."
    MOVE 0 TO RETURN-CODE
    STOP RUN.
