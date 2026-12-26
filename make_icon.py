"""Draws tray.png and black-hole.ico (needs Pillow)."""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

S = 1024
here = Path(__file__).parent


def ring(box, width, color):
    im = Image.new("RGBA", (S, S))
    ImageDraw.Draw(im).ellipse(box, outline=color, width=width)
    return im


glow = ring((190, 190, 834, 834), 90, (255, 140, 40, 255)).filter(ImageFilter.GaussianBlur(40))
icon = Image.alpha_composite(Image.new("RGBA", (S, S)), glow)
icon = Image.alpha_composite(icon, ring((210, 210, 814, 814), 70, (255, 196, 110, 255)))
d = ImageDraw.Draw(icon)
d.ellipse((272, 272, 752, 752), fill=(0, 0, 0, 255))
disk = Image.new("RGBA", (S, S))
dd = ImageDraw.Draw(disk)
dd.ellipse((10, 430, 1014, 640), fill=(255, 170, 70, 255))
dd.ellipse((210, 440, 814, 560), fill=(0, 0, 0, 0))
# The far side of the disk is hidden behind the hole.
dd.rectangle((262, 400, 762, 535), fill=(0, 0, 0, 0))
icon = Image.alpha_composite(icon, disk).rotate(12, Image.BICUBIC)

icon.resize((64, 64), Image.LANCZOS).save(here / "tray.png")
icon.resize((256, 256), Image.LANCZOS).save(
    here / "black-hole.ico", sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)]
)
