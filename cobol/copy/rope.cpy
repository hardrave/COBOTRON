*> cobol/copy/rope.cpy
*> The precomputed RoPE cosine/sine tables and a ready flag, shared between
*> ROPE-INIT (the writer, cobol/rope-init.cob) and ROPE (the reader,
*> cobol/rope.cob). The record is EXTERNAL: every program in the run unit
*> that COPYs it shares one storage allocated once for the whole run unit,
*> so ROPE-INIT fills the tables and ROPE reads them without passing the
*> ~512 KiB through a CALL on every head rotation. Each program that COPYs
*> an EXTERNAL record must describe it identically, which COPYing the one
*> copybook guarantees.
*>
*> An EXTERNAL item may NOT carry a VALUE clause, so RP-READY starts as
*> binary zeros (not "Y") and becomes "ready" only when ROPE-INIT explicitly
*> sets it to "Y" after both tables are fully built; that is what makes a
*> ROPE call before initialization fail cleanly (Requirement 3.8).
*>
*> Layout: for position p (0..2047) and pair i (0..31), RP-COS-EL(p+1, i+1)
*> holds cos(p * inv_freq_i) and RP-SIN-EL(p+1, i+1) holds sin(p * inv_freq_i)
*> as float32 (COMP-1). The +1 on each dimension maps the 0-based position
*> and pair to COBOL's 1-based OCCURS subscripts. Within a 64-wide head,
*> element i and element i+32 both read pair i. Size:
*> 1 + 2 * (2048 * 32 * 4) = 524,289 bytes (~512 KiB).
01 RP-TABLES EXTERNAL.
   05 RP-READY          PIC X.
   05 RP-COS OCCURS 2048 TIMES.
      10 RP-COS-EL      COMP-1 OCCURS 32 TIMES.
   05 RP-SIN OCCURS 2048 TIMES.
      10 RP-SIN-EL      COMP-1 OCCURS 32 TIMES.
