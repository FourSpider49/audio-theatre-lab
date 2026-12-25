"""NumPy reference of LookaheadLimiter.swift (brickwall, look-ahead, no overshoot).
Checks: output never exceeds the ceiling, the signal is untouched when it is below the ceiling,
and the gain moves smoothly (compared with hard clipping, which is what was cracking)."""
import numpy as np

FS = 44100.0

class Limiter:
    def __init__(self, ceiling=0.7, lookahead=64, release_ms=60.0):
        self.c, self.L = ceiling, lookahead
        self.rel = 1.0 - np.exp(-1.0 / (release_ms / 1000.0 * FS))
        self.dl = np.zeros(lookahead); self.dr = np.zeros(lookahead); self.dpos = 0
        self.req = np.ones(lookahead + 1); self.rpos = 0
        self.mh = np.ones(lookahead); self.mpos = 0; self.sum = float(lookahead)
        self.gain = 1.0
    def process(self, l, r):
        peak = max(abs(l), abs(r))
        req = self.c / peak if peak > self.c else 1.0
        self.req[self.rpos] = req; self.rpos = (self.rpos + 1) % (self.L + 1)
        m = self.req.min()                                  # min over the last L+1 requirements (incl. this one)
        self.sum += m - self.mh[self.mpos]; self.mh[self.mpos] = m; self.mpos = (self.mpos + 1) % self.L
        smooth = self.sum / self.L                          # boxcar average of the last L minima
        self.gain = min(smooth, self.gain + (1.0 - self.gain) * self.rel)   # instant attack (already smooth), slow release
        ol, orr = self.dl[self.dpos], self.dr[self.dpos]    # audio delayed by L samples
        self.dl[self.dpos], self.dr[self.dpos] = l, r; self.dpos = (self.dpos + 1) % self.L
        return ol * self.gain, orr * self.gain, self.gain

def run(x, **kw):
    lim = Limiter(**kw); out = np.zeros_like(x); g = np.zeros(len(x))
    for i in range(len(x)):
        out[i, 0], out[i, 1], g[i] = lim.process(x[i, 0], x[i, 1])
    return out, g

if __name__ == '__main__':
    rng = np.random.default_rng(3)
    n = int(FS * 3)
    t = np.arange(n) / FS
    # "loud master": kick-like bursts + sustained mids, peaks ~1.6 (what clipped before)
    base = 0.45 * np.sin(2 * np.pi * 220 * t) + 0.25 * np.sin(2 * np.pi * 3100 * t) + 0.05 * rng.standard_normal(n)
    kick = np.zeros(n)
    for k in range(0, n, int(FS * 0.5)):
        e = np.exp(-np.arange(min(4000, n - k)) / 900.0); kick[k:k + len(e)] += 0.9 * e * np.sin(2 * np.pi * 70 * np.arange(len(e)) / FS)
    x = np.stack([base + kick, 0.9 * base + 0.8 * kick], axis=1)
    print("input peak: %.2f (%.1f dBFS)" % (np.abs(x).max(), 20 * np.log10(np.abs(x).max())))

    ceiling = 0.7
    y, g = run(x, ceiling=ceiling)
    print("1. limiter output peak: %.4f   ceiling %.2f   -> %s" % (np.abs(y).max(), ceiling, "OK" if np.abs(y).max() <= ceiling + 1e-6 else "OVERSHOOT"))
    print("   max gain reduction: %.1f dB; mean %.2f dB" % (-20 * np.log10(g.min()), -20 * np.log10(np.mean(g))))

    quiet = (0.3 * x / np.abs(x).max()).copy()
    yq, gq = run(quiet, ceiling=ceiling)
    d = 64
    print("2. quiet signal untouched: max |out[t+L]-in[t]| = %.2e, min gain %.4f" % (np.abs(yq[d:] - quiet[:-d]).max(), gq.min()))

    # smoothness: worst sample-to-sample gain step, and spectral splatter vs hard clipping
    print("3. worst gain step per sample: %.5f" % np.abs(np.diff(g)).max())
    hard = np.clip(x, -ceiling, ceiling)
    def hf_energy(sig):                                      # energy above 8 kHz: where clip distortion shows up
        S = np.abs(np.fft.rfft(sig[:, 0] * np.hanning(len(sig)))) ** 2; f = np.fft.rfftfreq(len(sig), 1 / FS)
        return 10 * np.log10(S[f > 8000].sum() / S.sum() + 1e-12)
    print("4. energy above 8 kHz relative to total:  input %.1f dB   hard clip %.1f dB   limiter %.1f dB" % (hf_energy(x), hf_energy(hard), hf_energy(y)))
