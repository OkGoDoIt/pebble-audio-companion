"""Puts index.html, its styles, and its scripts in one file, to open anywhere: one-file.py OUT.html"""
import re, sys
from pathlib import Path
root = Path(__file__).resolve().parent.parent
page = (root / 'index.html').read_text()
page = re.sub(r'<link rel="stylesheet" href="([^"]+)">', lambda m: f'<style>{(root / m[1]).read_text()}</style>', page)
page = re.sub(r'<script src="([^"]+)"></script>', lambda m: f'<script>{(root / m[1]).read_text()}</script>', page)
Path(sys.argv[1]).write_text(page)
