"""Optional CPU calibration using synthetic images. No files or network required."""
from hashlib import sha256
from io import BytesIO
from random import Random
from statistics import median
from time import process_time_ns

from PIL import Image, features


def fixture(size, fmt, quality):
    pixels = Random(31).randbytes(size[0] * size[1] * 3)
    buf = BytesIO()
    Image.frombytes("RGB", size, pixels).save(buf, fmt, quality=quality)
    return buf.getvalue()


def measure(data):
    start = process_time_ns()
    sha256(data).digest()
    image = Image.open(BytesIO(data))
    image.load()
    decoded = process_time_ns()
    for width in (320, 1280):
        target = (width, width * image.height // image.width)
        resized = image.resize(target, Image.Resampling.BILINEAR)
        buf = BytesIO()
        resized.save(buf, "WEBP", quality=80, method=2)
        sha256(buf.getvalue()).digest()
    return (decoded - start) / 1e6, (process_time_ns() - start) / 1e6


print("WebP", features.version("webp"), "bytes / decode ms / worker ms")
for size, fmt, quality in [
    ((2400, 1600), "JPEG", 66),
    ((6000, 4000), "JPEG", 21),
    ((1000, 660), "PNG", 0),
    ((2000, 1300), "WEBP", 76),
]:
    data = fixture(size, fmt, quality)
    measure(data)
    decode, worker = zip(*(measure(data) for _ in range(9)))
    print(fmt, size, len(data), round(median(decode), 2), round(median(worker), 2))
