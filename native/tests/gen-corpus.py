#!/usr/bin/env python3
"""Corpus for the filter-versus-dnsmasq comparison (stop criterion 3).
usage: gen-corpus.py TYPED OUTDIR [N_BLOCK]
TYPED: lines "B name" (block) / "A name" (allow exception). Writes into OUTDIR:
  typed-sub.txt   the subset (for `abl-engine mkindex`)
  dnsmasq.conf    the same subset as dnsmasq rules: local=/n/ for blocks, server=/n/# for exceptions
  corpus.txt      query names: blocks, subdomains, exceptions and their subdomains, parents, random unlisted"""
import random, sys, os
typed, out = sys.argv[1], sys.argv[2]
nb = int(sys.argv[3]) if len(sys.argv) > 3 else 300000
random.seed(20261205)
B, A = [], []
for l in open(typed):
    t, n = l.rstrip("\n").split(" ", 1)
    (A if t == "A" else B).append(n)
random.shuffle(B)
B = B[:nb]
os.makedirs(out, exist_ok=True)
EDGE_B = ["*.wild1.test", "blk1.test", "tie1.test"]
EDGE_A = ["sub.blk1.test", "tie1.test", "deep.ex1.test"]
EDGE_B2 = ["ex1.test"]  # an exception below a block, and an exception that is itself below another exception
B += EDGE_B + EDGE_B2
A += EDGE_A
with open(f"{out}/typed-sub.txt", "w") as f:
    f.writelines(f"B {n}\n" for n in B); f.writelines(f"A {n}\n" for n in A)
with open(f"{out}/dnsmasq.conf", "w") as f:
    f.write("port=5420\nno-resolv\nserver=127.0.0.1#5401\ncache-size=0\nno-hosts\nno-daemon\n")
    f.writelines(f"local=/{n}/\n" for n in B); f.writelines(f"server=/{n}/#\n" for n in A)
q = []
for n in random.sample(B, min(4000, len(B))):
    q += [n, "www." + n, "a.b." + n.upper()]
    if "." in n: q.append(n.split(".", 1)[1])  # the parent: not blocked unless listed itself
for n in A:
    q += [n, "x." + n]
for _ in range(4000):
    q.append("".join(random.choice("abcdefghijklmnopqrstuvwxyz0123456789-") for _ in range(random.randint(3, 14))) + random.choice([".example", ".test", ".com", ".net"]))
q += ["a.wild1.test", "b.a.wild1.test", "wild1.test", "xwild1.test", "blk1.test", "x.blk1.test", "sub.blk1.test", "deep.sub.blk1.test", "other.blk1.test", "tie1.test", "x.tie1.test", "ex1.test", "a.ex1.test", "deep.ex1.test", "x.deep.ex1.test", "A.WILD1.TEST", "xn--nxasmq6b.blk1.test", ("l" * 60 + ".") * 3 + "blk1.test"]
random.shuffle(q)
open(f"{out}/corpus.txt", "w").write("\n".join(q) + "\n")
print("blocks", len(B), "exceptions", len(A), "queries", len(q))
