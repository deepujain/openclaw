import io
import json
import sys

from PIL import Image, ImageChops, ImageDraw


def verify(original, hidden, regions):
    width, height = original.size
    assert original.size == hidden.size and 0 < width <= 1440 and 0 < height <= 1100 and len(regions) == 5
    visible = original.convert('L')
    delta = ImageChops.difference(original, hidden).convert('L')
    outside = delta.copy()
    for lines in regions:
        assert 0 < len(lines) <= 16
        for left, top, right, bottom in lines:
            area = (left, top, right, bottom)
            assert 0 <= left < right <= width and 0 <= top < bottom <= height
            values = sorted(visible.crop(area).getdata())
            assert len(values) >= 16 and values[-8] - values[7] >= 24
            assert sum(delta.crop(area).histogram()[24:]) >= 8
            outside.paste(0, (max(0, left - 2), max(0, top - 2), min(width, right + 2), min(height, bottom + 2)))
    assert sum(outside.histogram()[24:]) < 8


def self_test():
    plain = Image.new('RGB', (160, 120), 'white')
    labels = [[(4, top, 96, top + 15)] for top in (2, 22, 42, 62, 82)]
    text = plain.copy()
    for (area,) in labels:
        ImageDraw.Draw(text).text(area[:2], 'Label text', fill='black')
    verify(text, plain, labels)
    outside = plain.copy()
    ImageDraw.Draw(outside).rectangle((130, 105, 140, 115), fill='black')
    for first, second in [(plain, plain), (plain, Image.new('RGB', plain.size, (223, 223, 223))), (text, outside)]:
        try:
            verify(first, second, labels)
        except AssertionError:
            continue
        raise ValueError('Blank or unrelated repaint accepted')


if sys.argv[1:] == ['--self-test']:
    self_test()
    print('PASS paint control: blank frames and unrelated repaints rejected')
else:
    split = int(sys.argv[1])
    width, height, regions = json.loads(sys.argv[2])
    assert 0 < width <= 1440 and 0 < height <= 1100
    pair = sys.stdin.buffer.read(8 * 1024 * 1024 + 1)
    assert 0 < split < len(pair) <= 8 * 1024 * 1024
    images = []
    for raw in (pair[:split], pair[split:]):
        with Image.open(io.BytesIO(raw), formats=['PNG']) as image:
            assert image.size == (width, height)
            images.append(image.convert('RGB'))
    verify(*images, regions)
