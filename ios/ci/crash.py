import json, sys

with open(sys.argv[1]) as f:
    f.readline()
    d = json.load(f)
print("[check] CRASH", d.get("captureTime"), d.get("exception"), d.get("termination"), d.get("asi"))
images = d["usedImages"]
for frame in d["threads"][d.get("faultingThread", 0)]["frames"][:45]:
    print("[check]  ", images[frame["imageIndex"]].get("name"), frame.get("symbol", hex(frame["imageOffset"])), frame.get("symbolLocation", ""), frame.get("sourceFile", ""), frame.get("sourceLine", ""))
for e in d.get("lastExceptionBacktrace", [])[:30]:
    print("[check]  ex", images[e["imageIndex"]].get("name"), e.get("symbol", hex(e["imageOffset"])))
