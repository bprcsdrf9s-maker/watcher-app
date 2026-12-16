"""Draws Watcher's icons: the iPhone/iPad icon (default, dark and tinted), the layered Apple TV icon and the
Apple TV Top Shelf images. Navy and gold, the app's colors.

    python3 ci/make-icons.py            # writes into Matinee/ and MatineeTV/ asset catalogs
"""
import json, math, os, sys
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
IOS = os.path.join(ROOT, "Matinee", "Assets.xcassets")
TV = os.path.join(ROOT, "MatineeTV", "Assets.xcassets")
INFO = {"author": "xcode", "version": 1}

NAVY_CENTER = (27, 41, 82)
NAVY_EDGE = (6, 10, 24)
GOLD_LIGHT = (255, 214, 128)
GOLD = (245, 184, 66)
GOLD_DEEP = (214, 138, 30)
SS = 3  # supersampling for smooth edges

FONT_PATHS = ["/usr/share/fonts/opentype/inter/InterDisplay-SemiBold.otf",
              "/System/Library/Fonts/SFNS.ttf",
              "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"]


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(len(a)))


def navy(w, h, cx=0.5, cy=0.42, spread=0.85):
    """Deep navy with a soft lighter center."""
    small = Image.new("RGB", (max(2, w // 8), max(2, h // 8)))
    px = small.load()
    sw, sh = small.size
    diag = math.hypot(sw, sh) * spread
    for y in range(sh):
        for x in range(sw):
            d = math.hypot(x - cx * sw, y - cy * sh) / diag
            t = min(1.0, d) ** 1.25
            px[x, y] = lerp(NAVY_CENTER, NAVY_EDGE, t)
    return small.resize((w, h), Image.BICUBIC).filter(ImageFilter.GaussianBlur(radius=max(1, w // 200)))


def rounded_triangle(size, h_frac=0.46, radius_frac=0.028, nudge=0.04):
    """A play triangle with rounded corners, as an alpha mask (size x size), optically centered."""
    S = size * SS
    mask = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(mask)
    h = S * h_frac
    w = h * math.sqrt(3) / 2
    cx, cy = S / 2 + S * nudge, S / 2
    pts = [(cx - w / 2, cy - h / 2), (cx - w / 2, cy + h / 2), (cx + w / 2, cy)]
    r = S * radius_frac
    # Round the corners: a smaller triangle grown by r in every direction (its fill, thick edges and a disc at
    # each corner).
    inc = [(cx - w / 2 + r * 1.73, cy - h / 2 + r * 2.0), (cx - w / 2 + r * 1.73, cy + h / 2 - r * 2.0),
           (cx + w / 2 - r * 2.0, cy)]
    d.polygon(inc, fill=255)
    for a, b in zip(inc, inc[1:] + inc[:1]):
        d.line([a, b], fill=255, width=int(2 * r))
    for x, y in inc:
        d.ellipse([x - r, y - r, x + r, y + r], fill=255)
    return mask.resize((size, size), Image.LANCZOS)


def gold_fill(size):
    """Gold that's lighter at the top left, deeper at the bottom right."""
    n = 64
    g = Image.new("RGB", (n, n))
    px = g.load()
    for y in range(n):
        for x in range(n):
            t = (x * 0.45 + y * 0.55) / n
            px[x, y] = lerp(GOLD_LIGHT, GOLD_DEEP, min(1, max(0, (t - 0.15) / 0.85)))
    return g.resize((size, size), Image.BICUBIC)


def mark_layer(size, scale=1.0, glow=True, color=None):
    """The gold play mark with a soft glow, on transparency."""
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    tri = rounded_triangle(size, h_frac=0.46 * scale)
    if glow:
        halo = tri.filter(ImageFilter.GaussianBlur(radius=size * 0.06))
        glow_img = Image.new("RGBA", (size, size), GOLD + (0,))
        glow_img.putalpha(halo.point(lambda v: int(v * 0.55)))
        out = Image.alpha_composite(out, glow_img)
    fill = gold_fill(size).convert("RGBA") if color is None else Image.new("RGBA", (size, size), color + (255,))
    fill.putalpha(tri)
    return Image.alpha_composite(out, fill)


def ring_layer(w, h, cx, cy, r, alpha=64, width=None):
    """A thin gold ring around the mark, barely there."""
    layer = Image.new("RGBA", (w * SS, h * SS), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    width = width or max(2, int(r * 0.035))
    R = r * SS
    d.ellipse([cx * SS - R, cy * SS - R, cx * SS + R, cy * SS + R], outline=GOLD + (alpha,), width=width * SS)
    return layer.resize((w, h), Image.LANCZOS)


def save(img, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.save(path, optimize=True)


def jw(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(obj, f, indent=2)
        f.write("\n")


# MARK: iPhone and iPad

def ios_icons():
    size = 1024
    base = navy(size, size).convert("RGBA")
    base = Image.alpha_composite(base, ring_layer(size, size, size / 2, size / 2, size * 0.36))
    icon = Image.alpha_composite(base, mark_layer(size))
    folder = os.path.join(IOS, "AppIcon.appiconset")
    save(icon.convert("RGB"), os.path.join(folder, "icon-1024.png"))
    # Dark: the mark alone; iOS draws its dark background behind it.
    dark = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    dark = Image.alpha_composite(dark, ring_layer(size, size, size / 2, size / 2, size * 0.36, alpha=60))
    save(Image.alpha_composite(dark, mark_layer(size)), os.path.join(folder, "icon-1024-dark.png"))
    # Tinted: a light grayscale mark iOS colors with the chosen tint.
    tinted = Image.new("RGBA", (size, size), (0, 0, 0, 255))
    save(Image.alpha_composite(tinted, mark_layer(size, glow=False, color=(236, 236, 236))).convert("RGB"),
         os.path.join(folder, "icon-1024-tinted.png"))
    jw(os.path.join(folder, "Contents.json"), {"images": [
        {"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
        {"appearances": [{"appearance": "luminosity", "value": "dark"}],
         "filename": "icon-1024-dark.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
        {"appearances": [{"appearance": "luminosity", "value": "tinted"}],
         "filename": "icon-1024-tinted.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
    ], "info": INFO})
    # The same art at small sizes, for the About page.
    about = os.path.join(IOS, "AboutIcon.imageset")
    save(icon.convert("RGB").resize((360, 360), Image.LANCZOS), os.path.join(about, "about-icon.png"))
    jw(os.path.join(about, "Contents.json"), {"images": [{"filename": "about-icon.png", "idiom": "universal"}],
                                              "info": INFO})
    return icon


# MARK: Apple TV

def tv_back(w, h):
    return navy(w, h, cy=0.45, spread=0.75)


def tv_middle(w, h):
    layer = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    r = h * 0.39
    layer = Image.alpha_composite(layer, ring_layer(w, h, w / 2, h / 2, r, alpha=70))
    return layer


def tv_front(w, h):
    side = h
    mark = mark_layer(side, scale=0.92)
    layer = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    layer.paste(mark, ((w - side) // 2, 0), mark)
    return layer


def wordmark_font(px):
    for p in FONT_PATHS:
        if os.path.exists(p):
            return ImageFont.truetype(p, px)
    return ImageFont.load_default(size=px)


def top_shelf(w, h):
    img = navy(w, h, cx=0.5, cy=0.5, spread=0.6).convert("RGBA")
    u = h / 720.0
    font = wordmark_font(int(150 * u))
    text = "Watcher"
    probe = ImageDraw.Draw(img)
    tw = probe.textlength(text, font=font)
    mark_side = int(300 * u)
    gap = 56 * u
    total = mark_side + gap + tw
    x0 = (w - total) / 2
    mark = mark_layer(mark_side, scale=1.6)
    img.alpha_composite(mark, (int(x0), int((h - mark_side) / 2)))
    d = ImageDraw.Draw(img)
    d.text((x0 + mark_side + gap, h / 2), text, font=font, fill=(244, 240, 232, 255), anchor="lm")
    return img.convert("RGB")


def tv_icons():
    root = os.path.join(TV, "App Icon & Top Shelf Image.brandassets")
    jw(os.path.join(TV, "Contents.json"), {"info": INFO})
    jw(os.path.join(root, "Contents.json"), {"assets": [
        {"filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
        {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
        {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
        {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
    ], "info": INFO})

    def stack(name, sizes):
        sroot = os.path.join(root, name)
        layers = [("Front", tv_front), ("Middle", tv_middle), ("Back", tv_back)]
        jw(os.path.join(sroot, "Contents.json"), {"info": INFO, "layers": [
            {"filename": f"{n}.imagestacklayer"} for n, _ in layers]})
        for layer, fn in layers:
            lroot = os.path.join(sroot, layer + ".imagestacklayer")
            jw(os.path.join(lroot, "Contents.json"), {"info": INFO})
            images = []
            for scale, (w, h) in sizes:
                f = f"{layer.lower()}-{w}x{h}.png"
                img = fn(w, h)
                save(img.convert("RGB") if layer == "Back" else img, os.path.join(lroot, "Content.imageset", f))
                images.append({"idiom": "tv", "scale": scale, "filename": f})
            jw(os.path.join(lroot, "Content.imageset", "Contents.json"), {"images": images, "info": INFO})

    stack("App Icon.imagestack", [("1x", (400, 240)), ("2x", (800, 480))])
    stack("App Icon - App Store.imagestack", [("1x", (1280, 768))])
    for name, sizes in (("Top Shelf Image.imageset", [("1x", (1920, 720)), ("2x", (3840, 1440))]),
                        ("Top Shelf Image Wide.imageset", [("1x", (2320, 720)), ("2x", (4640, 1440))])):
        iroot = os.path.join(root, name)
        images = []
        for scale, (w, h) in sizes:
            f = f"shelf-{w}x{h}.png"
            save(top_shelf(w, h), os.path.join(iroot, f))
            images.append({"idiom": "tv", "scale": scale, "filename": f})
        jw(os.path.join(iroot, "Contents.json"), {"images": images, "info": INFO})
    # Gold accent, the same as the iPhone app.
    jw(os.path.join(TV, "AccentColor.colorset", "Contents.json"), {"colors": [{"idiom": "universal", "color": {
        "color-space": "srgb", "components": {"red": "0.961", "green": "0.722", "blue": "0.259", "alpha": "1.000"}}}],
        "info": INFO})
    about = os.path.join(TV, "AboutIcon.imageset")
    composed = Image.alpha_composite(Image.alpha_composite(tv_back(800, 480).convert("RGBA"), tv_middle(800, 480)),
                                     tv_front(800, 480))
    save(composed.convert("RGB"), os.path.join(about, "about-icon.png"))
    jw(os.path.join(about, "Contents.json"), {"images": [{"filename": "about-icon.png", "idiom": "tv"}], "info": INFO})


if __name__ == "__main__":
    which = sys.argv[1:] or ["ios", "tv"]
    if "ios" in which:
        ios_icons()
    if "tv" in which:
        tv_icons()
    print("icons written")
