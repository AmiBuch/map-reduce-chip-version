"""Make the report's figures from the tier 1 campaign results.

Run from the project root:  python3 scripts/make_figures.py
Inputs:  results/t1/e1.jsonl, results/t1/e3.jsonl, results/t1/ff.jsonl,
         results/t1/summary.md (reduce-phase critical-path table).
Outputs: results/figures/lease_sweep.pdf, results/figures/crash_anatomy.pdf
"""
import json
import os
import re

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RES = os.path.join(ROOT, "results", "t1")
OUT = os.path.join(ROOT, "results", "figures")
os.makedirs(OUT, exist_ok=True)

# Validated categorical palette (light surface), slots in fixed order.
BLUE, ORANGE, AQUA, YELLOW, MAGENTA = "#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac"
INK, INK2, GRID, AXIS = "#191919", "#666666", "#e7e7e7", "#c2c2c2"

plt.rcParams.update({
    "font.size": 8, "axes.titlesize": 8.5, "axes.labelsize": 8,
    "xtick.labelsize": 7.5, "ytick.labelsize": 7.5, "legend.fontsize": 7.5,
    "axes.edgecolor": AXIS, "axes.labelcolor": INK2, "xtick.color": INK2,
    "ytick.color": INK2, "text.color": INK, "axes.grid": True,
    "grid.color": GRID, "grid.linewidth": 0.6, "axes.axisbelow": True,
    "axes.spines.top": False, "axes.spines.right": False,
    "pdf.fonttype": 42, "lines.linewidth": 1.6,
})


def load(name):
    with open(os.path.join(RES, name)) as f:
        return [json.loads(line) for line in f if line.strip()]


def num(s):
    return float(s.replace(" ", "").replace(" ", "").replace("−", "-"))


# ---------------------------------------------------------------- lease sweep
def lease_sweep():
    runs = load("e3.jsonl")
    G = 7368
    ff_end = next(r for r in runs if r["key"] == "x1-ff")["result"]["end_cycle"]
    points = [("p0f0.2", "map 20%", BLUE, "o"), ("p0f0.4", "map 40%", ORANGE, "s"),
              ("p0f0.6", "map 60%", AQUA, "^"), ("p0f0.8", "map 80%", YELLOW, "D"),
              ("p1f0.5", "reduce 50%", MAGENTA, "v")]
    mults = [1, 1.5, 2, 4, 8, 16]

    fig, ax = plt.subplots(figsize=(5.6, 2.7))
    ax.axvspan(0.4, 1.0, color="#efefef", lw=0)
    ax.text(0.63, 66, "job never\nends\n(livelock)", ha="center", va="center",
            color=INK2, fontsize=7.5)
    ax.axvline(2, color=INK2, lw=0.8, ls=(0, (3, 3)))
    ax.text(2.08, 8, "reference lease $2G$", color=INK2, fontsize=7, va="top")

    ends = {}
    for tag, label, color, marker in points:
        ys = []
        for m in mults:
            key = f"x{m:g}-kill2-{tag}"
            r = next(r for r in runs if r["key"] == key)
            ys.append((r["result"]["end_cycle"] - ff_end) / 1000)
        ax.plot(mults, ys, color=color, marker=marker, ms=4.5,
                markeredgecolor="white", markeredgewidth=0.6, label=label)
        ends[label] = (ys[-1], color)

    # Direct labels at the right end, nudged apart where values are close.
    nudge = {"map 80%": 4, "reduce 50%": -4, "map 40%": -2}
    for label, (y, color) in ends.items():
        ax.text(17.5, y + nudge.get(label, 0), label, va="center", fontsize=7, color=INK)

    ax.set_xscale("log", base=2)
    ax.set_xlim(0.4, 34)
    ax.set_xticks([0.5, 1, 2, 4, 8, 16])
    ax.set_xticklabels(["$0.5G$", "$G$", "$2G$", "$4G$", "$8G$", "$16G$"])
    ax.minorticks_off()
    ax.set_ylim(0, 155)
    ax.set_xlabel("lease length ($G$ = largest healthy gap between signs of life, 7368 cycles)")
    ax.set_ylabel("extra cycles after the crash (thousands)")
    ax.spines["right"].set_visible(False)
    ax.grid(axis="x", visible=False)
    ax.text(17.5, 152, "crash point", fontsize=7, color=INK2, va="top")
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "lease_sweep.pdf"))
    if os.environ.get("PREVIEW_DIR"):
        fig.savefig(os.path.join(os.environ["PREVIEW_DIR"], "lease_sweep.png"), dpi=160)
    plt.close(fig)


# ------------------------------------------------------------- crash anatomy
def reduce_model_rows():
    """Rows of the summary's reduce-phase critical-path table: (job, input, excess, model)."""
    rows = []
    in_table = False
    with open(os.path.join(RES, "summary.md")) as f:
        for line in f:
            if line.startswith("### P2' check"):
                in_table = True
                continue
            if in_table and line.startswith("###"):
                break
            if in_table and re.match(r"^\| (wordcount|sort) \|", line):
                c = [x.strip() for x in line.strip().strip("|").split("|")]
                rows.append((c[0], c[1], num(c[5]), num(c[7])))
    return rows


def crash_anatomy():
    ff = {(r["job"], r["input"]): r["result"] for r in load("ff.jsonl")}
    singles = [r for r in load("e1.jsonl") if r["meta"]["ncrash"] == 1]
    assert len(singles) == 200, len(singles)
    color = {"uniform": BLUE, "skewed": ORANGE}

    fig, axes = plt.subplots(1, 3, figsize=(6.6, 2.7),
                             gridspec_kw={"width_ratios": [1, 1, 1.05]})
    for ax, job, title in [(axes[0], "wordcount", "(a) word count"),
                           (axes[1], "sort", "(b) sort")]:
        for inp in ("uniform", "skewed"):
            base = ff[(job, inp)]
            red_start = base["ph_cycle1"]
            xs_m, ys_m, xs_r, ys_r = [], [], [], []
            for r in singles:
                if (r["job"], r["input"]) != (job, inp):
                    continue
                kill = r["meta"]["crashes"][0]["cycle"]
                x = kill / base["cycles"]
                y = 100 * (r["result"]["cycles"] - base["cycles"]) / base["cycles"]
                if kill >= red_start:
                    xs_r.append(x); ys_r.append(y)
                else:
                    xs_m.append(x); ys_m.append(y)
            ax.scatter(xs_m, ys_m, s=14, color=color[inp], edgecolor="white",
                       linewidth=0.5, label=f"{inp}, map phase", zorder=3)
            ax.scatter(xs_r, ys_r, s=14, facecolor="white", edgecolor=color[inp],
                       linewidth=1.0, label=f"{inp}, reduce phase", zorder=3)
        ax.set_title(title, loc="left", color=INK)
        ax.set_xlim(0, 1)
        ax.set_xlabel("crash time (fraction of fault-free job)")
        ax.axhline(0, color=AXIS, lw=0.8)
    axes[0].set_ylabel("extra job time (% of fault-free)")
    hs, ls = axes[0].get_legend_handles_labels()
    fig.legend(hs, ls, loc="upper center", ncol=4, frameon=False, handletextpad=0.2,
               bbox_to_anchor=(0.5, 1.0))

    ax = axes[2]
    rows = reduce_model_rows()
    assert len(rows) == 78, len(rows)
    lim = 230
    ax.fill_between([0, lim], [0, 0.9 * lim], [0, 1.1 * lim], color="#efefef", lw=0)
    ax.plot([0, lim], [0, lim], color=INK2, lw=0.8, ls=(0, (3, 3)))
    marker = {"wordcount": "o", "sort": "s"}
    for job in ("wordcount", "sort"):
        for inp in ("uniform", "skewed"):
            pts = [(m / 1000, e / 1000) for j, i, e, m in rows if (j, i) == (job, inp)]
            if pts:
                ax.scatter(*zip(*pts), s=14, marker=marker[job], color=color[inp],
                           edgecolor="white", linewidth=0.5, zorder=3)
    zero = sum(1 for *_, e, m in rows if m == 0)
    ax.annotate(f"{zero} crashes\ncost nothing", xy=(3, 3), xytext=(95, 25),
                fontsize=7, color=INK2,
                arrowprops=dict(arrowstyle="-", color=INK2, lw=0.6))
    ax.text(185, 140, "model\n±10%", fontsize=7, color=INK2, ha="center")
    ax.set_xlim(0, lim)
    ax.set_ylim(-5, lim)
    ax.set_title("(c) reduce-phase crashes", loc="left", color=INK)
    ax.set_xlabel("critical-path model (kcycles)")
    ax.set_ylabel("measured extra cycles (kcycles)")
    h = [plt.Line2D([], [], ls="", marker="o", color=INK2, ms=4, label="word count"),
         plt.Line2D([], [], ls="", marker="s", color=INK2, ms=4, label="sort")]
    ax.legend(handles=h, loc="upper left", frameon=False, handletextpad=0.2)

    fig.tight_layout(w_pad=1.0, rect=(0, 0, 1, 0.92))
    fig.savefig(os.path.join(OUT, "crash_anatomy.pdf"))
    if os.environ.get("PREVIEW_DIR"):
        fig.savefig(os.path.join(os.environ["PREVIEW_DIR"], "crash_anatomy.png"), dpi=160)
    plt.close(fig)


if __name__ == "__main__":
    lease_sweep()
    crash_anatomy()
    print("wrote", os.listdir(OUT))
