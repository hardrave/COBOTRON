"""M8d prompt-intensity pty check (task 2.1, requirements 3.1-3.4, 8.5).

Runs build/cobotron under a pseudo-terminal with colour on (--theme green),
reusing the shared ModelPty harness, and asserts the M8d echoed-prompt split:

  * the `USER:` label is rendered in the Bright SGR (Intensity 3, green "1;32");
  * the `COBOTRON:` label is rendered in the Bright SGR (Intensity 3, "1;32");
  * the echoed query text is rendered in the SAME Normal SGR (Intensity 2, green
    "22;32") the streamed answer opens at -- so only the two labels are Bright
    and the typed input matches the answer intensity (R3.1-R3.4).

The check tracks the active SGR by walking the raw capture: for a given text
offset the active intensity is decided by the last `ESC[<params>m` sequence that
ends at or before it (the Output_Router emits the Intensity as the first SGR
parameter: 1 = Bright, 22 = Normal, 2 = Dim, 0 = reset). The echoed query is
located by a distinctive marker string the terminal echoes back in cooked mode,
chosen so it does not collide with the model's answer text.

Prove-it-bites: the intensity assertions are first run on a synthetic pre-feature
transcript that mimics the M8c behaviour -- one Bright run left open across the
query read, so the echo is Bright -- and the echo assertion MUST fail there, so
the check demonstrably catches an echo that is not Normal.

The shell wrapper owns the authoritative `M8D-PROMPT-INTENSITY TESTS: all passed`
line; this driver prints per-check lines and the 0/1 exit (report_and_exit).
"""

from __future__ import annotations

import re
import sys

from m8b_pty import ModelPty, report_and_exit

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 120

# A distinctive echo marker: the terminal echoes exactly these bytes in cooked
# mode, and the string is unlikely to appear in the model's answer, so its first
# occurrence in the capture is the echoed query text.
MARKER = b"zxqvechomarker"
PROMPT = MARKER + b"\n"

# The green theme's SGR payloads (output-router.cob OR-SGR-TABLE): Bright is
# "1;32", Normal is "22;32". The Intensity is always the first SGR parameter.
SGR = re.compile(rb"\x1b\[([0-9;]*)m")


def intensity_of(params: bytes | None) -> str:
    """Classify an SGR parameter string by its leading Intensity code."""
    if params is None:
        return "none"
    codes = params.split(b";")
    first = codes[0] if codes and codes[0] != b"" else b"0"
    return {
        b"1": "bright",
        b"22": "normal",
        b"2": "dim",
        b"0": "reset",
    }.get(first, "other")


def active_intensity(cap: bytes, offset: int) -> str:
    """The Intensity governing the byte at `offset`: the last SGR ending <= it."""
    last = None
    for m in SGR.finditer(cap):
        if m.end() <= offset:
            last = m.group(1)
        else:
            break
    return intensity_of(last)


def check_intensities(cap: bytes) -> list[str]:
    """USER: and COBOTRON: Bright; the echoed query Normal (R3.1-R3.4)."""
    failures: list[str] = []

    user_idx = cap.find(b"USER:")
    if user_idx == -1:
        failures.append("no USER: label found in the capture")
    else:
        got = active_intensity(cap, user_idx)
        if got != "bright":
            failures.append(f"USER: label is {got} intensity, expected Bright (1)")

    label_idx = cap.find(b"COBOTRON:")
    if label_idx == -1:
        failures.append("no COBOTRON: label found in the capture")
    else:
        got = active_intensity(cap, label_idx)
        if got != "bright":
            failures.append(f"COBOTRON: label is {got} intensity, expected Bright (1)")

    echo_idx = cap.find(MARKER)
    if echo_idx == -1:
        failures.append(f"echoed query marker {MARKER!r} not found in the capture")
    else:
        got = active_intensity(cap, echo_idx)
        if got != "normal":
            failures.append(
                f"echoed query text is {got} intensity, expected Normal (22) "
                "-- it must match the answer, not the Bright label"
            )
    return failures


def pre_feature_capture() -> bytes:
    """An M8c-style transcript: one Bright run left open across the query read,
    so the echoed query is Bright. The echo assertion must fail here."""
    out = bytearray()
    out += b"\x1b[1;32mUSER:"  # open Bright, write the label (run NOT closed)
    out += b"\n"
    out += MARKER  # echoed query -- still inside the open Bright run
    out += b"\x1b[0m"  # the caller closes the (Bright) run after the read
    out += b"\x1b[1;32mCOBOTRON:\x1b[0m\n"
    out += b"\x1b[22;32mHello.\x1b[0m"
    return bytes(out)


def run_model() -> tuple[bytes, int | None]:
    m = ModelPty(
        [
            BIN,
            "--weights",
            WEIGHTS,
            "--tokenizer",
            TOKENIZER,
            "--theme",
            "green",
            "--max-tokens",
            "6",
        ],
        rows=ROWS,
        cols=COLS,
    )
    rc = None
    try:
        m.wait_count(b"USER:", 1)
        m.send(PROMPT)
        m.wait_count(b"USER:", 2)
        m.send(b"exit\n")
        rc = m.wait_exit()
        cap = m.capture
    finally:
        m.close()
    return cap, rc


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    # Prove-it-bites: the echo assertion must fail on the M8c-style capture.
    neg_failures = check_intensities(pre_feature_capture())
    if not any("echoed query text" in f for f in neg_failures):
        failures.append(
            "prove-it-bites: the echo-is-Normal assertion did NOT fail on an "
            "M8c-style capture where the echo is Bright"
        )
    else:
        infos.append(
            "prove-it-bites: an M8c-style Bright-echo capture correctly failed"
        )

    cap, rc = run_model()
    infos.append(
        f"colour-on: exit={rc}, {len(cap)} bytes, "
        f"USER: idx={cap.find(b'USER:')}, COBOTRON: idx={cap.find(b'COBOTRON:')}, "
        f"echo idx={cap.find(MARKER)}"
    )
    if rc != 0:
        failures.append(f"colour-on run did not exit cleanly on `exit` (exit={rc})")
    if cap.count(b"USER:") < 2:
        failures.append("fewer than two USER: prompts (watchdog or early exit)")
    failures.extend(check_intensities(cap))

    report_and_exit("M8D-PROMPT-INTENSITY", failures, infos)


if __name__ == "__main__":
    main()
