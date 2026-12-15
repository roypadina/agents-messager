#!/usr/bin/env python3
"""Fill the CSP hashes of the page: sha256 of the exact <style> and <script> bodies. Usage: build.py template out.html | build.py --check index.html"""
import base64, hashlib, re, sys
def h(b): return base64.b64encode(hashlib.sha256(b.encode()).digest()).decode()
def parts(t):
    return re.search(r"<style>(.*?)</style>", t, re.S).group(1), re.search(r"<script>(.*?)</script>", t, re.S).group(1)
if sys.argv[1] == "--check":
    t = open(sys.argv[2]).read(); st, sc = parts(t)
    csp = re.search(r"Content-Security-Policy\" content=\"([^\"]*)\"", t).group(1)
    ok = f"script-src 'sha256-{h(sc)}'" in csp and f"style-src 'sha256-{h(st)}'" in csp
    print("CSP hashes OK" if ok else "CSP hashes STALE: run build"); sys.exit(0 if ok else 1)
t = open(sys.argv[1]).read(); st, sc = parts(t)
open(sys.argv[2], "w").write(t.replace("__STYLE__", h(st)).replace("__SCRIPT__", h(sc)))
