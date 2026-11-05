      *> Expected Architecture_Constants for the WEIGHT-LOADER `architecture`
      *> check (M3, Requirement 4). The values mirror tools/constants.py and
      *> the header encoding in tools/weight_format.py (ARCHITECTURE_VALUES),
      *> the single source of truth; tests/python/test_weight_loader_arch.py
      *> asserts this copybook never drifts from it.
      *>
      *> The integer fields are BINARY-LONG VALUE, compared for equality. The
      *> five f64 fields are held as their raw little-endian IEEE-754 8-byte
      *> patterns in PIC X(8) VALUE X"...", so the `architecture` check can
      *> compare them alphanumerically (bit for bit) against the overlaid
      *> header field, matching the Weight_Reader's _f64_bits(got) ==
      *> _f64_bits(want) and sidestepping COMP-2 numeric-equality edge cases.
       01 WL-EXP.
          05 WL-EXP-TIED-EMBEDDINGS  BINARY-LONG VALUE 1.
          05 WL-EXP-HIDDEN-SIZE      BINARY-LONG VALUE 2048.
          05 WL-EXP-NUM-LAYERS       BINARY-LONG VALUE 16.
          05 WL-EXP-NUM-HEADS        BINARY-LONG VALUE 32.
          05 WL-EXP-NUM-KV-HEADS     BINARY-LONG VALUE 8.
          05 WL-EXP-HEAD-DIM         BINARY-LONG VALUE 64.
          05 WL-EXP-INTERMEDIATE     BINARY-LONG VALUE 8192.
          05 WL-EXP-VOCAB-SIZE       BINARY-LONG VALUE 128256.
          05 WL-EXP-HIDDEN-ACT-CODE  BINARY-LONG VALUE 1.
          05 WL-EXP-ROPE-TYPE-CODE   BINARY-LONG VALUE 1.
          05 WL-EXP-ROPE-ORIG-MAX    BINARY-LONG VALUE 8192.
          05 WL-EXP-BOS-ID           BINARY-LONG VALUE 128000.
          05 WL-EXP-EOS-ID           BINARY-LONG VALUE 128001.
          05 WL-EXP-START-HEADER-ID  BINARY-LONG VALUE 128006.
          05 WL-EXP-END-HEADER-ID    BINARY-LONG VALUE 128007.
          05 WL-EXP-EOT-ID           BINARY-LONG VALUE 128009.
      *> f64 constants as little-endian IEEE-754 byte patterns, bit for bit:
          05 WL-EXP-RMS-NORM-EPS   PIC X(8) VALUE X"F168E388B5F8E43E".
          05 WL-EXP-ROPE-THETA     PIC X(8) VALUE X"0000000080841E41".
          05 WL-EXP-ROPE-FACTOR    PIC X(8) VALUE X"0000000000004040".
          05 WL-EXP-ROPE-LOW-FREQ  PIC X(8) VALUE X"000000000000F03F".
          05 WL-EXP-ROPE-HIGH-FREQ PIC X(8) VALUE X"0000000000001040".
