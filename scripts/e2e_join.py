# See e2e-join.
import array, os, re, shutil, subprocess, sys, wave

RATE, RUNS = 16000, 2
MODEL = os.environ.get("MODEL", "0.6b")  # quicker on GitHub's slow Macs
PHRASES = {
    "Samantha": [
        "I was thinking about the small tools that we build for the whole team, and I believe that the first worker in the group should always",
        "take the next job from the front of the long line, because then nobody in the office has to wait for more than a minute, and all of it is",
        "much easier to test on a normal day, which is what we all want in the end, and it is also what we promised to",
        "the people upstairs when they asked us for a plan last week, although they did not say how much of the money we could",
        "spend on new machines, or who would look after them during the long summer holidays.",
    ],
    "Daniel": [
        "The old plan was to rewrite the whole page before the meeting on Monday, but then I looked at it with a friend, and we could also",
        "keep the old page and only change the top part of it, so that people see the new date first when they come in, and then",
        "read the rest when they have more time for it in the evening, or on the train back home after a long day of",
        "work in the city, where most of them have a desk near the window and a small lamp that they never turn off because",
        "the switch is hidden behind a heavy shelf full of books that nobody has opened for years.",
    ],
}


def say(voice, text, path):
    """The phrase and a pause, 9.6 s together: wstt cuts at the first pause after 8 s, and two pieces fit in 20 s."""
    subprocess.run(["say", "-v", voice, "-o", path, "--data-format=LEI16@16000", text], check=True)
    with wave.open(path) as w:
        x = array.array("h", w.readframes(w.getnframes()))
    loud = [i for i, v in enumerate(x) if abs(v) > 200]
    x = x[loud[0] : loud[-1] + 1]
    print(f"  phrase of {len(x) / RATE:.2f} s")
    if len(x) / RATE > 8.8:
        sys.exit("FAIL: the phrase is too long for the test")
    return x + array.array("h", [0] * (int(9.6 * RATE) - len(x)))


def words(text):
    return re.findall(r"[a-z']+", text.lower())


def main():
    out, binary = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    os.makedirs(out, exist_ok=True)
    # Only the MLX engine joins; GitHub's virtual Macs take Core ML by themselves.
    os.environ.update(WSTT_TRACE="1", WSTT_BACKEND="mlx")
    subprocess.run([binary, "setup", "--model", MODEL], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    failed = False
    for voice, phrases in PHRASES.items():
        x = array.array("h")
        for p in phrases:
            x += say(voice, p, f"{out}/phrase.wav")
        clip = f"{out}/{voice}.wav"
        # The second one ends while the speaker talks, for measuring how long the last words take.
        for path, sound in ((clip, x + array.array("h", [0] * 10 * RATE)), (f"{out}/{voice}_talking.wav", x[: 45 * RATE])):
            with wave.open(path, "wb") as w:
                w.setparams((1, 2, RATE, 0, "NONE", ""))
                w.writeframes(sound.tobytes())
        for run in range(RUNS):
            r = subprocess.run(
                [binary, "record", "--input", clip, "--no-clipboard", "--no-kws", "--language", "en", "--model", MODEL, "--join"],
                capture_output=True, timeout=600,
            )
            lines = [l for l in re.split(r"\r\x1b\[2K|\n", r.stderr.decode("utf8", "replace")) if l.startswith(("seg: ", "join: "))]
            joins = [(int(a), int(b), t) for a, b, t in (l.split(" ", 3)[1:] for l in lines if l.startswith("join: "))]
            print(f"{voice} run {run}: exit {r.returncode}, {len(joins)} joins")
            print("\n".join("   " + l for l in lines))
            if not joins:
                print("FAIL: nothing was joined")
                failed = True
                continue
            first, last, text = joins[-1]
            said = words(" ".join(phrases[first : last + 1]))
            heard = words(text)
            missing = len([w for w in set(said) if heard.count(w) < said.count(w)])
            extra = len([w for w in set(heard) if heard.count(w) > said.count(w)])
            left = sum(1 for p in phrases[first + 1 : last + 1] if re.search(r"[.?!]\s+" + re.escape(" ".join(p.split()[:2])), text, re.I))
            print(f"   last join {first}-{last}: words missing {missing}, extra {extra}; stops left at {left} of {last - first} cuts")
            grew = any(b - a >= 2 for a, b, _ in joins)
            if not grew or missing + extra > len(said) // 10:
                print("FAIL: no join grew over 2 cuts" if not grew else "FAIL: words lost or doubled")
                failed = True
    shutil.copy(os.path.expanduser("~/.config/wstt/serve.log"), f"{out}/serve.log")
    sys.exit(failed)


main()
