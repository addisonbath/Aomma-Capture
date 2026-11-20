# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "opencv-python-headless>=4.7", "pillow>=10.1"]
# ///
"""Write the printable ChArUco marker board for reference shots as an A4 PDF.

    uv run Tools/make_marker_board.py [output.pdf]

The board is the one `MarkerBoard.swift` writes to `capture.json`: 5 x 7
squares of 35 mm with 26 mm DICT_5X5_100 markers, 175 x 245 mm, centred on
A4. Print at 100% (no fit-to-page), then measure one square with a ruler and
type it in the app as "Square". The margin carries the board's definition and
a 100 mm scale bar.

The page is drawn at 20 pixels per millimetre (508 dpi), so every square and
marker edge falls on a whole pixel. The row count is odd, so OpenCV's legacy
and current ChArUco layouts are the same board.
"""

import sys

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFont

DICTIONARY = "DICT_5X5_100"
SQUARES_X = 5
SQUARES_Y = 7
SQUARE_MM = 35.0
MARKER_MM = 26.0

PAGE_MM = (210, 297)
PX_PER_MM = 20
DPI = PX_PER_MM * 25.4


def px(mm):
    return round(mm * PX_PER_MM)


def main():
    output = sys.argv[1] if len(sys.argv) > 1 else "marker_board.pdf"

    dictionary = cv2.aruco.getPredefinedDictionary(getattr(cv2.aruco, DICTIONARY))
    board = cv2.aruco.CharucoBoard((SQUARES_X, SQUARES_Y), SQUARE_MM / 1000, MARKER_MM / 1000, dictionary)
    board_size = (px(SQUARES_X * SQUARE_MM), px(SQUARES_Y * SQUARE_MM))
    board_image = board.generateImage(board_size, marginSize=0, borderBits=1)

    page = Image.new("L", (px(PAGE_MM[0]), px(PAGE_MM[1])), 255)
    left = (page.width - board_size[0]) // 2
    top = (page.height - board_size[1]) // 2
    page.paste(Image.fromarray(board_image), (left, top))

    # Check the drawn board: square edges must land where the sizes say.
    check = np.asarray(page)
    assert check[top, left] == 0 and check[top, left - 1] == 255, "board not where expected"

    draw = ImageDraw.Draw(page)
    font = ImageFont.load_default(size=px(3.5))
    text = (
        f"ChArUco {DICTIONARY}, {SQUARES_X} x {SQUARES_Y} squares, "
        f"square {SQUARE_MM:g} mm, marker {MARKER_MM:g} mm, "
        f"board {SQUARES_X * SQUARE_MM:g} x {SQUARES_Y * SQUARE_MM:g} mm"
    )
    draw.text((page.width // 2, top - px(12)), text, fill=0, font=font, anchor="mm")
    draw.text(
        (page.width // 2, top - px(6)),
        "Print at 100%, no fit-to-page. Measure one square and enter it in AommACapture.",
        fill=0,
        font=font,
        anchor="mm",
    )

    # 100 mm scale bar with 10 mm ticks, below the board.
    bar_top = top + board_size[1] + px(8)
    bar_left = (page.width - px(100)) // 2
    draw.rectangle((bar_left, bar_top, bar_left + px(100) - 1, bar_top + px(0.5) - 1), fill=0)
    for mm in range(0, 101, 10):
        x = bar_left + px(mm) - (1 if mm == 100 else 0)
        draw.rectangle((x - px(0.15), bar_top - px(2), x + px(0.15), bar_top + px(0.5) - 1), fill=0)
    draw.text((page.width // 2, bar_top + px(5)), "100 mm", fill=0, font=font, anchor="mm")

    page.save(output, resolution=DPI)
    print(f"Wrote {output}: {PAGE_MM[0]} x {PAGE_MM[1]} mm page, board {board_size[0] / PX_PER_MM:g} x {board_size[1] / PX_PER_MM:g} mm")


if __name__ == "__main__":
    main()
