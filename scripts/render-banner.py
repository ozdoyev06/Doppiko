"""Compose the release banner from Doppiko's isolated macOS UI snapshots (Pillow)."""
import argparse
import math
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont, ImageFilter

ROOT = Path(__file__).resolve().parents[1]
FONTS = ROOT / "film/public/fonts"
REGULAR = FONTS / "Geist-Regular.ttf"
MEDIUM = FONTS / "Geist-Medium.ttf"
SERIF = "/System/Library/Fonts/Supplemental/Baskerville.ttc"
PAPER = "#111117"
INK = "#f1eff9"
MUTED = "#b5b6c8"
SCALE = 2


def points(coords):
    return tuple(round(value * SCALE) for value in coords)


def label(image, position, text, font, size, color=INK, anchor="ls"):
    face = ImageFont.truetype(str(font), round(size * SCALE))
    ImageDraw.Draw(image).text(points(position), text, font=face, fill=color, anchor=anchor)


def paste(image, item, position, width):
    size = points((width, width * item.height / item.width))
    image.alpha_composite(item.resize(size, Image.Resampling.LANCZOS), points(position))


def round_corners(image, radius):
    alpha = Image.new("L", image.size)
    ImageDraw.Draw(alpha).rounded_rectangle((0, 0, image.width-1, image.height-1),
                                            radius=radius*SCALE, fill=255)
    image.putalpha(alpha)


def native_pointers(shots):
    # Two native renderings over known backgrounds let us recover the alpha including the cursor shadow.
    plate = Image.open(shots / "00-pointers.png").convert("RGB")
    half = plate.width // 2
    dark = plate.getpixel((4, 4))[0]
    light = plate.getpixel((half+4, 4))[0]
    pair = Image.new("RGBA", (124, 75))
    for y in range(pair.height):
        for x in range(pair.width):
            left = plate.getpixel((119+x, 50+y))
            right = plate.getpixel((half+119+x, 50+y))
            alpha = max(0, min(1, 1-sum(b-a for a, b in zip(left, right))/(3*(light-dark))))
            if alpha > .018:
                rgb = tuple(round(max(0, min(255, (c-(1-alpha)*dark)/alpha))) for c in left)
                pair.putpixel((x, y), rgb+(round(alpha*255),))
    return pair.crop(pair.getbbox())


def desktop(shots, pair):
    width, height = 1120, 711
    scene = Image.new("RGBA", points((width, height)), "#797c9d")
    draw = ImageDraw.Draw(scene)
    # An original copperplate-like field of parallel curves. Its spacing follows
    # the counter of the D, and opens up where the two pointers sit.
    for index in range(72):
        u = index / 71
        arc = []
        for step in range(161):
            t = step / 160
            x = -100 + 1480*t
            y = 700 - 650*u + 264*math.sin(math.pi*(1.60*t + .44*u)) + 88*math.sin(math.pi*(2.55*t - .54*u))
            arc.append(points((x, y)))
        draw.line(arc, fill="#545874", width=2 if index % 6 else 4, joint="curve")
    draw.rectangle((0, 0, scene.width, 28*SCALE), fill="#282932")
    label(scene, (14, 20), chr(0xf8ff), "/System/Library/Fonts/Helvetica.ttc", 16)
    for x, name in [(39, "Doppiko"), (101, "File"), (136, "Edit"), (174, "Window")]:
        label(scene, (x, 20), name, MEDIUM, 12)
    label(scene, (width-15, 20), "9:41", MEDIUM, 12, anchor="rs")
    handle = Image.open(shots/"07-top-handle.png").convert("RGBA")
    paste(scene, handle, ((width-103)/2, 0), 103)

    shot = Image.open(shots/"01-home.png").convert("RGBA")
    shot = shot.crop(shot.getbbox())
    w = 734
    h = round(w*shot.height/shot.width) + 25
    window = Image.new("RGBA", points((w, h)), "#1b1b23")
    paste(window, shot, (0, 25), w)
    wd = ImageDraw.Draw(window)
    for index, color in enumerate(("#e66c63", "#eabe59", "#6bb66d")):
        x = 14 + index*15
        wd.ellipse(points((x, 9, x+9, 18)), fill=color)
    label(window, (w/2, 17), "Doppiko", MEDIUM, 11, MUTED, anchor="ms")
    round_corners(window, 10)
    x, y = 38, 85
    shade = Image.new("RGBA", scene.size)
    ImageDraw.Draw(shade).rounded_rectangle(points((x, y+7, x+w, y+h+7)), radius=12*SCALE, fill=(44, 29, 21, 73))
    scene.alpha_composite(shade.filter(ImageFilter.GaussianBlur(14*SCALE)))
    scene.alpha_composite(window, points((x, y)))
    paste(scene, pair, (820, 320), 64)
    round_corners(scene, 13)
    return scene


def render(shots, output):
    poster = Image.new("RGBA", points((1920, 1080)), PAPER)
    draw = ImageDraw.Draw(poster)
    mark = Image.open(ROOT/"Sources/Doppiko/Resources/GlassFold.png").convert("RGBA")
    paste(poster, mark, (80, 78), 42)
    label(poster, (135, 114), "Doppiko", MEDIUM, 46)
    label(poster, (1840, 112), "Doppiko for macOS", MEDIUM, 24, anchor="rs")
    draw.line(points((80, 162, 1840, 162)), fill="#3d3d49", width=2)
    label(poster, (76, 425), "Your cursor", REGULAR, 105)
    label(poster, (76, 535), "has a voice.", REGULAR, 105)
    label(poster, (83, 646), "Point to something on your screen", REGULAR, 30)
    label(poster, (83, 689), "and ask Doppiko about it.", REGULAR, 30)
    label(poster, (83, 887), "Hold to speak", MEDIUM, 22, MUTED)
    for x, name, w in ((82, "Control", 103), (195, "Option", 98)):
        draw.rounded_rectangle(points((x, 912, x+w, 961)), radius=8*SCALE, outline="#6f7080", width=SCALE)
        label(poster, (x+w/2, 936), name, MEDIUM, 22, anchor="mm")
    pair = native_pointers(shots)
    screen = desktop(shots, pair)
    poster.alpha_composite(screen, points((720, 215)))
    paste(poster, pair, (722, 956), 81)
    label(poster, (825, 984), "The glass pointer follows your lead.", REGULAR, 22, MUTED)
    poster.convert("RGB").resize((1920, 1080), Image.Resampling.LANCZOS).save(output, optimize=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshots", type=Path, help="Directory produced by Doppiko --snapshot")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    render(args.snapshots, args.output)
