#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""綦桐组网 图标生成器：靛蓝->青 渐变 + 三角组网节点 + 中心链路。

设计理由：
1. 主色沿用綦桐品牌靛蓝 #4F46E5 / 青 #06B6D4，全局一致；
2. 图形语义=三节点网状互联（本机+对端+P2P），中间连线代表数据流；
3. 四角留安全边距 8%，兼容圆形/圆角遮罩，不会被裁切。
"""
import math
import os
from PIL import Image, ImageDraw, ImageFilter

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'android', 'app', 'src', 'main', 'res')

SIZES = {
    'mipmap-mdpi': 48,
    'mipmap-hdpi': 72,
    'mipmap-xhdpi': 96,
    'mipmap-xxhdpi': 144,
    'mipmap-xxxhdpi': 192,
}

C_TOP = (79, 70, 229)    # #4F46E5
C_BOT = (6, 182, 212)    # #06B6D4
C_BG = (15, 23, 42)      # #0F172A


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))


def gradient(size):
    """对角渐变底图"""
    img = Image.new('RGB', (size, size), C_BG)
    px = img.load()
    for y in range(size):
        for x in range(size):
            t = (x + y) / max(1, (size - 1) * 2)
            px[x, y] = lerp(C_TOP, C_BOT, t)
    return img


def rounded_mask(size, radius_ratio=0.22):
    m = Image.new('L', (size, size), 0)
    d = ImageDraw.Draw(m)
    r = int(size * radius_ratio)
    d.rounded_rectangle([0, 0, size - 1, size - 1], radius=r, fill=255)
    return m


def draw_net(size):
    """在透明层上画节点与连线"""
    layer = Image.new('RGBA', (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    cx = cy = size / 2.0
    R = size * 0.28

    # 三个外层节点（120° 均分，顶点朝上）
    angles = [-90, 30, 150]
    pts = []
    for a in angles:
        rad = math.radians(a)
        pts.append((cx + R * math.cos(rad), cy + R * math.sin(rad) * 0.92))

    lw = max(2, int(size * 0.035))
    # 外三角连线（半透明白）
    for i in range(3):
        p, q = pts[i], pts[(i + 1) % 3]
        d.line([p, q], fill=(255, 255, 255, 165), width=lw)
    # 中心到各节点连线
    for p in pts:
        d.line([(cx, cy), p], fill=(255, 255, 255, 120), width=max(1, int(lw * 0.7)))

    # 发光：先画模糊光晕
    glow = Image.new('RGBA', (size, size), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    r_node = size * 0.085
    gd.ellipse([cx - r_node, cy - r_node, cx + r_node, cy + r_node], fill=(255, 255, 255, 230))
    for p in pts:
        gd.ellipse([p[0] - r_node * 0.86, p[1] - r_node * 0.86,
                    p[0] + r_node * 0.86, p[1] + r_node * 0.86], fill=(255, 255, 255, 230))
    glow = glow.filter(ImageFilter.GaussianBlur(size * 0.05))
    layer = Image.alpha_composite(layer, glow)

    d = ImageDraw.Draw(layer)
    # 实心节点：中心白、外围青白
    d.ellipse([cx - r_node, cy - r_node, cx + r_node, cy + r_node], fill=(255, 255, 255, 255))
    for p in pts:
        rr = r_node * 0.86
        d.ellipse([p[0] - rr, p[1] - rr, p[0] + rr, p[1] + rr], fill=(255, 255, 255, 255))
    return layer


def build(size):
    base = gradient(size).convert('RGBA')
    base.putalpha(rounded_mask(size))
    net = draw_net(size)
    return Image.alpha_composite(base, net)


def main():
    for folder, size in SIZES.items():
        path = os.path.join(OUT, folder, 'ic_launcher.png')
        img = build(size)
        img.save(path, 'PNG', optimize=True)
        print('wrote', os.path.normpath(path), size, os.path.getsize(path), 'B')


if __name__ == '__main__':
    main()
