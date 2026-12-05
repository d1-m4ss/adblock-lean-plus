import random, os, sys
seed=int(sys.argv[1]); n=int(sys.argv[2]); d=sys.argv[3]
os.makedirs(d,exist_ok=True)
T=[b"||",b"|",b"@@",b"$",b",",b"important",b"badfilter",b"dnsrewrite=nxdomain",b"dnsrewrite=::.",b"^",b".",b"a",b"b",b"com",b"x.com",b"0.0.0.0",b"::",b" ",b"\t",b"#",b"##",b"#@#",b"!",b"[",b"\r",b"-",b"_",b"*",b"A",b"IMPORTANT",b"1",b"localhost",b"\xc3\xa4",b"\xff",b"\xef\xbb\xbf",b"\x0b",b"\x0c",b"Com",b"$important",b"$badfilter",b"9",b"%",b"?",b"@"]
D=[b"a.com",b"b.a.com",b"x.y.a.com",b"c.org",b"a-b.com",b"a.com.b.com",b"A.Com",b"1.2.3.4",b"localhost.x"]
def dom(): return random.choice(D)
def line():
    k=random.random()
    if k<0.35:
        pre=random.choice([b"||",b"|",b".",b"",b"@@||",b"@@",b"0.0.0.0 ",b":: ",b"0.0.0.0\t",b"  ",b"\t"])
        suf=random.choice([b"^",b"",b"^|",b"|",b"|^"])
        mods=random.sample([b"important",b"badfilter",b"dnsrewrite=nxdomain",b"dnsrewrite=refused.",b"Important",b"BADFILTER",b"third-party",b""],random.randint(0,3))
        m=(b"$"+b",".join(mods)) if mods and random.random()<0.7 else b""
        tail=random.choice([b"",b"",b" # c",b"\r",b" ",b"#x"])
        return pre+dom()+suf+m+tail
    return b"".join(random.choice(T) for _ in range(random.randint(0,8)))
random.seed(seed)
for i in range(n):
    L=[line() for _ in range(random.randint(0,40))]
    # add badfilter twins
    for j in range(len(L)):
        if random.random()<0.15: L.append(L[j]+(b",badfilter" if b"$" in L[j] else b"$badfilter"))
    random.shuffle(L)
    body=b"\n".join(L)+(b"\n" if random.random()<0.8 else b"")
    open(os.path.join(d,"f%04d.txt"%i),"wb").write(body)
