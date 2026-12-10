#!/usr/bin/env python3
"""Add a panel_ver override to the unified cwu50 panel driver.

Why
---
The unified driver in ak-rex/rpi-linux rpi-7.1.y picks the panel init sequence
like this (drivers/gpu/drm/panel/panel-cwu50.c):

    mipi_dsi_dcs_read(dsi, 0x04, buf, 3);
    if (buf[0] == 0x39)
        ctx->is_new_panel = true;

and then runs `cwu50_init_sequence2()` (new panel, TXW500242B0-FPC-00) or
`cwu50_init_sequence()` (old panel, TXW500170B0-FPC-01).

On the CM3 this DCS read is the *only* way to tell the panels apart (the CM4 /
CM5 path reads a GPIO strap in probe instead). AK-Rex never tested CM3 with the
new panel - he said so himself on the ClockworkPi forum: "The only feedback I
didn't get is the cm3 on the newer panels."

Two problems with that code:

  * the return value of mipi_dsi_dcs_read() is ignored and `buf` is not
    initialised, so a failed read silently means "old panel";
  * there is no way to override the decision, and the sequence is compiled in,
    so nothing in /boot or /etc can fix a wrong choice.

What this patch changes
-----------------------
  * adds a module parameter `panel_ver` (-1 = detect over DSI, which stays the
    default, 0 = force the old sequence, 1 = force the new sequence);
  * logs the RDID return value, the three bytes read, whether the reset GPIO
    was found and which sequence is used, so /boot/diag.txt shows why a panel
    behaves the way it does;
  * initialises the buffer before the read, so a failing read can no longer be
    mistaken for real panel data.

Usage (called from kernel/PKGBUILD prepare()):

    python panel-cwu50-panelver.py <path to panel-cwu50.c>

Each edit is applied either by an exact match or, when upstream re-indented the
file, by a whitespace tolerant regex. The script is idempotent and fails loudly
if neither matches, so a moving upstream branch cannot silently produce a
package without the parameter.
"""

import pathlib
import re
import sys

MARKER = "uconsole-panelver"

PARAM_SNIPPET = """
/* uconsole-panelver: allow forcing the panel init sequence */
static int panel_ver = -1;
module_param(panel_ver, int, 0644);
MODULE_PARM_DESC(panel_ver,
\t"Panel version: -1 = detect over DSI (default), 0 = force old TXW500170B0, 1 = force new TXW500242B0");
"""

HELPER_SNIPPET = """\
/* uconsole-panelver: read the panel ID and let panel_ver override it.
 *
 * The upstream code ignored the return value of mipi_dsi_dcs_read() and tested
 * an uninitialised buffer, so a failed read silently selected the old panel
 * sequence. Log what the panel actually answered (readable from /boot/diag.txt)
 * and let "panel_ver" force the sequence when detection is not reliable:
 *
 *     options panel-cwu50 panel_ver=1     (modprobe.d, written by build-image.sh)
 */
static void cwu50_detect_panel(struct cwu50 *ctx, u8 *buf)
{
\tstruct mipi_dsi_device *dsi = to_mipi_dsi_device(ctx->dev);
\tbool detected;
\tssize_t ret;

\tmemset(buf, 0, 4);
\tret = mipi_dsi_dcs_read(dsi, 0x04, buf, 3);

\t/* same rule as upstream: only a positive read of 0x39 means "new panel",
\t * an existing strap result (CM4/CM5) is never downgraded here */
\tdetected = (ret > 0 && buf[0] == 0x39);
\tif (detected)
\t\tctx->is_new_panel = true;

\tdev_info(ctx->dev,
\t\t "panel_id: rdid=%zd bytes=%02x %02x %02x reset-gpio=%s detected=%s\\n",
\t\t ret, buf[0], buf[1], buf[2],
\t\t ctx->id_gpio ? "present" : "MISSING",
\t\t detected ? "new" : "old");

\tif (panel_ver >= 0 && ctx->is_new_panel != !!panel_ver) {
\t\tdev_info(ctx->dev,
\t\t\t "panel_id: panel_ver=%d overrides the detected panel version\\n",
\t\t\t panel_ver);
\t\tctx->is_new_panel = !!panel_ver;
\t}

\tdev_info(ctx->dev, "panel_id: using the %s init sequence\\n",
\t\t ctx->is_new_panel ? "new" : "old");
}

"""

# CM3 path: the detection is the only thing that decides the sequence there.
CM3_OLD = """\
\tdcs_write_seq(0xE0, 0x00);
\tmipi_dsi_dcs_read(dsi, 0x04, buf, 3);
\tif (buf[0] == 0x39)
\t\tctx->is_new_panel = true;
"""

CM3_NEW = """\
\tdcs_write_seq(0xE0, 0x00);
\tcwu50_detect_panel(ctx, buf);
"""

# CM4/CM5/CM4S path: same read, but the strap result from probe is kept.
CM45_OLD = """\
\tmipi_dsi_dcs_read(dsi, 0x04, buf, 3);

\tif (buf[0] == 0x39)
\t\tctx->is_new_panel = 1;
"""

CM45_NEW = """\
\tcwu50_detect_panel(ctx, buf);
"""

INCLUDE_OLD = "#include <linux/delay.h>\n"
INCLUDE_NEW = "#include <linux/delay.h>\n#include <linux/string.h>\n"

PARAM_ANCHOR = """\
MODULE_PARM_DESC(power_off_case,
\t"CM3 unprepare method: 1 = HW reset only (default), 2 = DCS shutdown then HW reset");
"""

HELPER_ANCHOR = "static int cwu50_prepare_cm3(struct cwu50 *ctx)\n"


def flexible_pattern(old):
    """Whitespace tolerant regex for `old` (same tokens, any indentation)."""
    return r"[ \t]*" + r"\s+".join(re.escape(tok) for tok in old.split())


def edit(text, old, new, what, mode="replace"):
    """Apply one edit: exact match first, then whitespace tolerant.

    mode="replace" -> new replaces the match
    mode="append"  -> new is added after the match
    mode="prepend" -> new is added before the match
    """
    if text.count(old) == 1:
        if mode == "replace":
            return text.replace(old, new, 1)
        if mode == "append":
            return text.replace(old, old + new, 1)
        return text.replace(old, new + old, 1)

    pattern = flexible_pattern(old)
    matches = re.findall(pattern, text)
    if len(matches) != 1:
        sys.exit(
            "ERROR: cannot patch the cwu50 driver: %s matched %d times "
            "(expected exactly 1).\n"
            "       The upstream source changed; update "
            "kernel/panel-cwu50-panelver.py." % (what, len(matches))
        )

    if mode == "replace":
        return re.sub(pattern, lambda _m: new, text, count=1)
    if mode == "append":
        return re.sub(pattern, lambda m: m.group(0) + new, text, count=1)
    return re.sub(pattern, lambda m: new + m.group(0), text, count=1)


def main(argv):
    if len(argv) != 2:
        sys.exit("usage: %s <panel-cwu50.c>" % argv[0])

    path = pathlib.Path(argv[1])
    if not path.is_file():
        sys.exit("ERROR: %s does not exist" % path)

    text = path.read_text(encoding="utf-8")

    if MARKER in text:
        print("panel-cwu50.c is already patched, nothing to do")
        return 0

    text = edit(text, INCLUDE_OLD, INCLUDE_NEW, "#include <linux/delay.h>")
    text = edit(text, PARAM_ANCHOR, PARAM_SNIPPET,
                "the power_off_case module parameter", mode="append")
    text = edit(text, HELPER_ANCHOR, HELPER_SNIPPET,
                "cwu50_prepare_cm3()", mode="prepend")
    text = edit(text, CM3_OLD, CM3_NEW, "the CM3 panel detection")
    text = edit(text, CM45_OLD, CM45_NEW, "the CM4/CM5 panel detection")

    if "panel_ver" not in text or text.count("cwu50_detect_panel") != 3:
        sys.exit("ERROR: the patch did not apply as expected")

    path.write_text(text, encoding="utf-8")
    print("patched %s: panel_ver override + RDID logging" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
