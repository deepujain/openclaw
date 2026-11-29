import os
import pathlib
import stat
import sys

from PIL import Image


source, target = map(pathlib.Path, sys.argv[1:3])
stage = {"base": "before", "candidate": "after"}[sys.argv[3]]
expected = {stage + ".png", stage + "-annotated.png"}
if {item.name for item in source.iterdir()} != expected:
    raise SystemExit('The proof must produce exactly the expected clean and annotated screenshots.')
for name in sorted(expected):
    with os.fdopen(os.open(source / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        status = os.fstat(stream.fileno())
        if not stat.S_ISREG(status.st_mode) or not 50 <= status.st_size <= 4 * 1024 * 1024:
            raise SystemExit('Invalid screenshot file.')
        with Image.open(stream, formats=['PNG']) as image:
            if not (image.mode in ('RGB', 'RGBA') and image.n_frames == 1 and max(image.size) <= 4096 and image.width * image.height <= 4194304):
                raise SystemExit('Unexpected screenshot dimensions or encoding.')
            if 'transparency' in image.info or (image.mode == 'RGBA' and image.getchannel('A').getextrema() != (255, 255)):
                raise SystemExit('Screenshot must be opaque.')
            result = Image.frombytes('RGB', image.size, image.convert('RGB').tobytes())
    with (target / name).open('xb') as output:
        result.save(output, format='PNG')
    (target / name).chmod(0o644)
