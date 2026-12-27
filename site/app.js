// Install tabs: arrow keys move between them, Tab goes on to the command
document.querySelectorAll("[data-tabs]").forEach((box) => {
  const tabs = [...box.querySelectorAll("[data-tab]")];
  const select = (tab) => {
    tabs.forEach((t) => { t.setAttribute("aria-selected", String(t === tab)); t.tabIndex = t === tab ? 0 : -1; });
    box.querySelectorAll("[data-panel]").forEach((p) => (p.hidden = p.dataset.panel !== tab.dataset.tab));
  };
  tabs.forEach((tab, i) => {
    tab.addEventListener("click", () => select(tab));
    tab.addEventListener("keydown", (e) => {
      const to = { ArrowRight: i + 1, ArrowLeft: i - 1 + tabs.length, Home: 0, End: tabs.length - 1 }[e.key];
      if (to === undefined) return;
      e.preventDefault();
      const next = tabs[to % tabs.length];
      select(next);
      next.focus();
    });
  });
});
document.querySelectorAll(".copy").forEach((btn) => {
  const origLabel = btn.getAttribute("aria-label") || "Copy";
  let timer = 0;
  btn.addEventListener("click", async () => {
    clearTimeout(timer);
    try {
      await navigator.clipboard.writeText(btn.previousElementSibling.textContent);
      btn.textContent = "Copied";
      btn.setAttribute("aria-label", "Copied");
      btn.classList.add("done");
    } catch {
      btn.textContent = "Select and copy";
      btn.setAttribute("aria-label", "Select and copy");
    }
    timer = setTimeout(() => {
      btn.textContent = "Copy";
      btn.setAttribute("aria-label", origLabel);
      btn.classList.remove("done");
    }, 1600);
  });
});

// Plate I: scripted sync between two machines. The log lines are the ones syncalibur.sh writes; 'demo' lines are ours
const stage = document.querySelector(".stage");
const logEl = document.querySelector(".log");
const packet = document.querySelector(".packet");
const pauseBtn = document.querySelector("[data-pause]");
const runBtns = document.querySelectorAll("[data-run]");
const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
const node = (n) => stage.querySelector(`[data-node="${n}"]`);

let runId = 0;
let paused = false;
let instant = false; // no waiting: for visitors who asked for less motion
let clock = 0; // fake wall clock, seconds since 14:02:00

const sleep = (ms, id) =>
  new Promise((resolve, reject) => {
    const tick = (left) => {
      if (id !== runId) return reject(new Error("cancelled"));
      if (instant || left <= 0) return resolve();
      setTimeout(() => tick(paused ? left : left - 50), 50);
    };
    tick(ms);
  });

const ts = () => {
  const s = 50520 + clock; // 14:02:00 + offset
  return [Math.floor(s / 3600) % 24, Math.floor(s / 60) % 60, s % 60].map((n) => String(n).padStart(2, "0")).join(":");
};
const esc = (s) => s.replace(/[&<>]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[c]);

function log(who, text, cls = "") {
  const line = document.createElement("span");
  line.innerHTML = `<span class="t">${ts()}</span> <span class="who">${who.padEnd(6)}</span> <span class="${cls}">${esc(text)}</span>\n`;
  logEl.append(line);
  logEl.scrollTop = logEl.scrollHeight;
}

function setHead(n, hash) { node(n).querySelector("[data-head]").textContent = hash; }
function addCommit(n, hash, msg) {
  const li = document.createElement("li");
  li.innerHTML = `<b>${hash}</b><span>${esc(msg)}</span>`;
  node(n).querySelector("[data-commits]").prepend(li);
  setHead(n, hash);
}
function removeCommit(n, hash) {
  node(n).querySelectorAll("li b").forEach((b) => { if (b.textContent === hash) b.parentElement.remove(); });
}
function flag(n, cls, on) { node(n).classList.toggle(cls, on); }

async function send(from, to, id) {
  if (instant) return;
  const center = (n) => { const r = node(n).getBoundingClientRect(), s = stage.getBoundingClientRect(); return r.left - s.left + r.width / 2; };
  packet.style.transition = "none";
  packet.style.transform = `translateX(${center(from)}px)`;
  packet.getBoundingClientRect();
  packet.style.transition = "";
  packet.style.opacity = reduced ? "0" : "1";
  packet.style.transform = `translateX(${center(to)}px)`;
  await sleep(650, id);
  packet.style.opacity = "0";
}

function reset() {
  clock = 0;
  logEl.textContent = "";
  ["laptop", "origin", "vps"].forEach((n) => {
    const list = node(n).querySelector("[data-commits]");
    list.innerHTML = `<li class="old"><b>9e01b7c</b><span>chore: initial import</span></li>`;
    setHead(n, "9e01b7c");
    flag(n, "active", false);
    flag(n, "alert", false);
    flag(n, "off", false);
  });
}

const HUB = "GitHub: you/api";
const settle = "✦ Changes detected; waiting for writes to settle...";
const cooldown = "⏳ Batching rapid edits before the push (5s cooldown)...";

// One machine commits five seconds after the last edit and pushes after five more
async function commit(who, hash, msg, id) {
  log(who, settle);
  await sleep(1200, id); clock += 5;
  addCommit(who, hash, msg);
  log(who, `✓ Committed 1 file(s): ${msg}`, "ok");
  log(who, cooldown);
  await sleep(900, id); clock += 5;
}
async function push(who, commits, id) {
  flag(who, "active", true);
  log(who, `↗ Pushing 'main' -> ${HUB}...`, "gold");
  await send(who, "origin", id); clock += 1;
  for (const [hash, msg] of commits) addCommit("origin", hash, msg);
  log(who, `✓ Push succeeded (${HUB}).`, "ok");
  flag(who, "active", false);
}
async function fastForward(who, commits, id) {
  flag(who, "active", true);
  log(who, `↙ Bidirectional Sync: Remote 'origin/main' has ${commits.length} new commit(s). Fast-forwarding...`, "in");
  await send("origin", who, id);
  for (const [hash, msg] of commits) addCommit(who, hash, msg);
  log(who, `✓ Fast-forward pull succeeded (HEAD @ ${commits[commits.length - 1][0]}).`, "ok");
  flag(who, "active", false);
}

const limiter = ["a1f3c09", "feat(limit): add limit.go (+24/-0)"];
const scenarios = {
  async oneway(id) {
    const readme = ["4c7b2e1", "docs(README): update README.md (+3/-1)"];
    flag("vps", "off", true);
    log("demo", "laptop pushes only. Nobody edits on the vps, and laptop never fetches.");
    await sleep(800, id);
    await commit("laptop", ...limiter, id);
    await push("laptop", [limiter], id);
    await sleep(1400, id); clock += 92;
    await commit("laptop", ...readme, id);
    await push("laptop", [readme], id);
    log("demo", "origin has everything laptop has, about ten seconds after each edit.", "in");
  },

  async clean(id) {
    const book = ["b7e2d41", "docs(runbook): add runbook.md (+8/-0)"];
    const fixMsg = "feat(limit): update Limit() (+6/-2)";
    log("demo", "laptop and vps both push and pull.");
    await commit("laptop", ...limiter, id);
    await push("laptop", [limiter], id);
    await sleep(900, id); clock += 27;
    await fastForward("vps", [limiter], id);

    await sleep(1200, id); clock += 20;
    log("vps", settle);
    log("laptop", settle);
    await sleep(1200, id); clock += 5;
    addCommit("vps", ...book);
    log("vps", `✓ Committed 1 file(s): ${book[1]}`, "ok");
    addCommit("laptop", "c4d9a12", fixMsg);
    log("laptop", `✓ Committed 1 file(s): ${fixMsg}`, "ok");
    await sleep(900, id); clock += 5;
    await push("vps", [book], id);

    await sleep(900, id); clock += 1;
    flag("laptop", "active", true);
    log("laptop", "⇄ Bidirectional Sync: Divergent history (1 local, 1 remote).", "in");
    await send("origin", "laptop", id);
    await sleep(700, id); clock += 1;
    removeCommit("laptop", "c4d9a12");
    addCommit("laptop", ...book);
    addCommit("laptop", "e58a0f3", fixMsg);
    log("laptop", "✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.", "ok");
    await push("laptop", [["e58a0f3", fixMsg]], id);
    await sleep(1000, id); clock += 41;
    await fastForward("vps", [["e58a0f3", fixMsg]], id);
    log("demo", "laptop, origin and vps are all at e58a0f3.", "in");
  },

  async clash(id) {
    const pool = "build(pool): update pool.yaml (+1/-1)";
    const merge = ["3b8c1d7", "Merge remote-tracking branch 'refs/remotes/origin/main'"];
    log("demo", "both machines change the same line of config/pool.yaml.");
    log("vps", settle);
    log("laptop", settle);
    await sleep(1200, id); clock += 5;
    addCommit("vps", "f71e9a4", pool);
    log("vps", `✓ Committed 1 file(s): ${pool}`, "ok");
    addCommit("laptop", "d20c6b8", pool);
    log("laptop", `✓ Committed 1 file(s): ${pool}`, "ok");
    await sleep(900, id); clock += 5;
    await push("vps", [["f71e9a4", pool]], id);

    await sleep(900, id); clock += 1;
    await send("origin", "laptop", id);
    flag("laptop", "alert", true);
    log("laptop", "⛨ Merge conflict with 'origin/main' in: config/pool.yaml. Nothing was changed; local edits are still committed here, but not pushed.", "bad");
    await sleep(2200, id); clock += 74;
    log("you", "$ syncalibur resolve --theirs");
    await sleep(700, id); clock += 1;
    flag("laptop", "alert", false);
    log("laptop", "Combining 'main' with 'origin/main', the remote's version wins where they clash...");
    addCommit("laptop", "f71e9a4", pool);
    addCommit("laptop", ...merge);
    log("laptop", "✓ Combined in commit 3b8c1d7.", "ok");
    await push("laptop", [["d20c6b8", pool], merge], id);
    await sleep(900, id); clock += 41;
    await fastForward("vps", [["d20c6b8", pool], merge], id);
    log("demo", "all three are at 3b8c1d7. Both versions of the line stay in the history.", "in");
  },
};

async function play(name) {
  const id = ++runId;
  paused = false;
  pauseBtn.textContent = "Pause";
  pauseBtn.setAttribute("aria-pressed", "false");
  runBtns.forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.run === name)));
  reset();
  try { await scenarios[name](id); return true; } catch { return false; /* cancelled by a newer run */ }
}

runBtns.forEach((b) => b.addEventListener("click", () => {
  autoplay.disconnect();
  instant = false;
  // Read out only what somebody asked for, not what plays by itself
  logEl.setAttribute("aria-live", "polite");
  play(b.dataset.run);
}));
pauseBtn.addEventListener("click", () => {
  paused = !paused;
  pauseBtn.textContent = paused ? "Resume" : "Pause";
  pauseBtn.setAttribute("aria-pressed", String(paused));
});

// Play one-way, then two-way, once, when the plate scrolls into view
reset();
const autoplay = new IntersectionObserver(async (entries) => {
  if (!entries.some((e) => e.isIntersecting)) return;
  autoplay.disconnect();
  instant = reduced;
  if (!await play("oneway") || reduced) return;
  const id = runId;
  try { await sleep(3500, id); } catch { return; }
  play("clean");
}, { threshold: 0.35 });
autoplay.observe(stage);
