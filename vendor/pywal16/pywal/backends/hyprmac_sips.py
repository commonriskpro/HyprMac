"""Generate a pywal16 palette using only macOS sips and the Python stdlib."""

import logging
import os
import struct
import subprocess
import sys
import tempfile

from .. import colors
from .. import util


def _read_sampled_pixels(path):
    with tempfile.TemporaryDirectory(prefix="hyprmac-wallpaper-") as tmpdir:
        bmp_path = os.path.join(tmpdir, "sample.bmp")
        try:
            subprocess.run(
                ["/usr/bin/sips", "-Z", "64", "-s", "format", "bmp", path, "--out", bmp_path],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except subprocess.CalledProcessError:
            logging.error("sips failed to decode wallpaper: %s", path)
            sys.exit(1)

        with open(bmp_path, "rb") as handle:
            data = handle.read()

    if len(data) < 54 or data[:2] != b"BM":
        logging.error("sips returned an invalid BMP image.")
        sys.exit(1)

    pixel_offset = struct.unpack_from("<I", data, 10)[0]
    width = struct.unpack_from("<i", data, 18)[0]
    signed_height = struct.unpack_from("<i", data, 22)[0]
    bits_per_pixel = struct.unpack_from("<H", data, 28)[0]
    compression = struct.unpack_from("<I", data, 30)[0]
    if width <= 0 or signed_height == 0 or bits_per_pixel not in (24, 32) or compression not in (0, 3):
        logging.error("Unsupported BMP format returned by sips.")
        sys.exit(1)

    height = abs(signed_height)
    top_down = signed_height < 0
    bytes_per_pixel = bits_per_pixel // 8
    row_stride = ((width * bits_per_pixel + 31) // 32) * 4
    pixels = []

    for y in range(height):
        source_y = y if top_down else height - 1 - y
        row_start = pixel_offset + source_y * row_stride
        if row_start + row_stride > len(data):
            break
        for x in range(width):
            index = row_start + x * bytes_per_pixel
            blue, green, red = data[index:index + 3]
            if bytes_per_pixel == 4 and data[index + 3] == 0:
                continue
            pixels.append((red, green, blue))

    return pixels


def _dominant_palette(pixels, count=16):
    if not pixels:
        return ["#000000"] * count

    buckets = {}
    for red, green, blue in pixels:
        key = (red // 32, green // 32, blue // 32)
        bucket = buckets.setdefault(key, [0, 0, 0, 0])
        bucket[0] += red
        bucket[1] += green
        bucket[2] += blue
        bucket[3] += 1

    ranked = sorted(buckets.values(), key=lambda bucket: bucket[3], reverse=True)
    palette = []
    for red_sum, green_sum, blue_sum, occurrences in ranked:
        color = (
            int(red_sum / occurrences),
            int(green_sum / occurrences),
            int(blue_sum / occurrences),
        )
        hex_color = util.rgb_to_hex(color)
        if hex_color not in palette:
            palette.append(hex_color)
        if len(palette) == count:
            break

    while len(palette) < count:
        source = palette[len(palette) % max(1, len(palette))]
        rgb = tuple(int(source[index:index + 2], 16) for index in (1, 3, 5))
        shift = 18 if len(palette) % 2 == 0 else -18
        adjusted = tuple(max(0, min(255, channel + shift)) for channel in rgb)
        candidate = util.rgb_to_hex(adjusted)
        if candidate in palette:
            adjusted = tuple(max(0, min(255, channel + shift // 2)) for channel in rgb)
            candidate = util.rgb_to_hex(adjusted)
        palette.append(candidate)

    return palette


def get(image, light=False, **kwargs):
    cols16 = kwargs.get("c16", False)
    palette = _dominant_palette(_read_sampled_pixels(image))
    palette.sort(key=util.rgb_to_yiq)
    # Match pywal's wal backend: normal colors reuse the bright half of the
    # palette, while generic_adjust handles the dark background and contrast.
    raw_colors = palette[:1] + palette[8:] + palette[8:-1]
    return colors.generic_adjust(raw_colors, light, c16=cols16)
