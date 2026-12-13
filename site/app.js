// Install tabs + copy
document.querySelectorAll("[data-tabs]").forEach((box) => {
  const tabs = box.querySelectorAll("[data-tab]");
  tabs.forEach((tab) =>
    tab.addEventListener("click", () => {
      tabs.forEach((t) => t.setAttribute("aria-selected", String(t === tab)));
      box.querySelectorAll("[data-panel]").forEach((p) => (p.hidden = p.dataset.panel !== tab.dataset.tab));
    })
  );
});
document.querySelectorAll(".copy").forEach((btn) =>
  btn.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(btn.previousElementSibling.textContent);
      btn.textContent = "Copied";
      btn.classList.add("done");
    } catch {
      btn.textContent = "Select and copy";
    }
    setTimeout(() => { btn.textContent = "Copy"; btn.classList.remove("done"); }, 1600);
  })
);

// Plate I: scripted two-machine sync, log lines mirror syncalibur.sh messages
const stage = document.querySelector(".stage");
const logEl = document.querySelector(".log");
const packet = document.querySelector(".packet");
const pauseBtn = document.querySelector("[data-pause]");
const runBtns = document.querySelectorAll("[data-run]");
const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
const node = (n) => stage.querySelector(`[data-node="${n}"]`);

let runId = 0;
let paused = false;
let clock = 0; // fake wall clock, seconds since 14:02:00

const sleep = (ms, id) =>
  new Promise((resolve, reject) => {
    const tick = (left) => {
      if (id !== runId) return reject(new Error("cancelled"));
      if (left <= 0) return resolve();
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
  const center = (n) => { const r = node(n).getBoundingClientRect(), s = stage.getBoundingClientRect(); return r.left - s.left + r.width / 2; };
  packet.style.transition = "none";
  packet.style.transform = `translateX(${center(from)}px)`;
  packet.getBoundingClientRect();
  packet.style.transition = "";
  packet.style.opacity = "1";
  packet.style.transform = `translateX(${center(to)}px)`;
  await sleep(reduced ? 50 : 650, id);
  packet.style.opacity = "0";
}

function reset() {
  clock = 0;
  logEl.textContent = "";
  ["laptop", "origin", "vps"].forEach((n) => {
    const list = node(n).querySelector("[data-commits]");
    list.innerHTML = `<li class="old"><b>9e01b7c</b><span>chore: bump deps (+3/-3)</span></li>`;
    setHead(n, "9e01b7c");
    flag(n, "active", false);
    flag(n, "alert", false);
    flag(n, "off", false);
  });
}

const scenarios = {
  async oneway(id) {
    flag("vps", "off", true);
    log("vps", "○ Bidirectional sync off (SYNCALIBUR_BIDIRECTIONAL=false) · pull loop disabled");
    await sleep(800, id);
    log("laptop", "✎ 2 file(s) changed · settling 5s after last keystroke");
    await sleep(1200, id); clock += 6;
    log("laptop", "✓ Secret Shield clean · Syntax Gate balanced", "ok");
    addCommit("laptop", "a1f3c09", "feat(api): add rate limiter (+24/-3)");
    log("laptop", "● commit a1f3c09 feat(api): add rate limiter (+24/-3)", "gold");
    flag("laptop", "active", true);
    await send("laptop", "origin", id);
    addCommit("origin", "a1f3c09", "feat(api): add rate limiter (+24/-3)");
    log("laptop", "↗ pushed to origin/main", "ok");
    flag("laptop", "active", false);

    await sleep(1400, id); clock += 92;
    log("laptop", "✎ 1 file(s) changed · settling 5s after last keystroke");
    await sleep(1000, id); clock += 6;
    addCommit("laptop", "4c7b2e1", "test(api): cover limiter burst (+31/-0)");
    log("laptop", "● commit 4c7b2e1 test(api): cover limiter burst (+31/-0)", "gold");
    flag("laptop", "active", true);
    await send("laptop", "origin", id);
    addCommit("origin", "4c7b2e1", "test(api): cover limiter burst (+31/-0)");
    log("laptop", "↗ pushed to origin/main", "ok");
    flag("laptop", "active", false);
    log("all", "→ origin mirrors laptop · vps untouched, no background pull", "in");
  },

  async clean(id) {
    log("laptop", "✎ 3 file(s) changed · settling 5s after last keystroke");
    await sleep(1400, id); clock += 6;
    log("laptop", "✓ Secret Shield clean · Syntax Gate balanced", "ok");
    addCommit("laptop", "a1f3c09", "feat(api): add rate limiter (+24/-3)");
    log("laptop", "● commit a1f3c09 feat(api): add rate limiter (+24/-3)", "gold");
    flag("laptop", "active", true);
    await send("laptop", "origin", id);
    addCommit("origin", "a1f3c09", "feat(api): add rate limiter (+24/-3)");
    log("laptop", "↗ pushed to origin/main", "ok");
    flag("laptop", "active", false);

    await sleep(900, id); clock += 39;
    flag("vps", "active", true);
    log("vps", "⇣ fetch origin main (pull interval 45s)");
    await send("origin", "vps", id);
    log("vps", "↙ Bidirectional Sync: Remote 'origin/main' has 1 new commit(s). Fast-forwarding...", "in");
    addCommit("vps", "a1f3c09", "feat(api): add rate limiter (+24/-3)");
    log("vps", "✓ Fast-forward pull succeeded (HEAD @ a1f3c09).", "ok");
    flag("vps", "active", false);

    await sleep(1200, id); clock += 20;
    log("vps", "● commit b7e2d41 docs(ops): update runbook (+8/-1)", "gold");
    addCommit("vps", "b7e2d41", "docs(ops): update runbook (+8/-1)");
    log("laptop", "● commit c4d9a12 fix(api): handle 429 retry-after (+6/-2)", "gold");
    addCommit("laptop", "c4d9a12", "fix(api): handle 429 retry-after (+6/-2)");
    await sleep(600, id); clock += 1;
    flag("vps", "active", true);
    await send("vps", "origin", id);
    addCommit("origin", "b7e2d41", "docs(ops): update runbook (+8/-1)");
    log("vps", "↗ pushed to origin/main", "ok");
    flag("vps", "active", false);

    await sleep(800, id); clock += 4;
    flag("laptop", "active", true);
    log("laptop", "✕ push rejected: remote has new commits", "bad");
    await send("origin", "laptop", id);
    log("laptop", "⇄ Bidirectional Sync: Divergent history (1 local, 1 remote). In-memory conflict check passed. Rebasing cleanly...", "in");
    await sleep(900, id); clock += 1;
    removeCommit("laptop", "c4d9a12");
    addCommit("laptop", "b7e2d41", "docs(ops): update runbook (+8/-1)");
    addCommit("laptop", "e58a0f3", "fix(api): handle 429 retry-after (+6/-2)");
    log("laptop", "✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.", "ok");
    await send("laptop", "origin", id);
    addCommit("origin", "e58a0f3", "fix(api): handle 429 retry-after (+6/-2)");
    log("laptop", "↗ pushed to origin/main · no force-push", "ok");
    flag("laptop", "active", false);

    await sleep(1000, id); clock += 44;
    flag("vps", "active", true);
    await send("origin", "vps", id);
    addCommit("vps", "e58a0f3", "fix(api): handle 429 retry-after (+6/-2)");
    log("vps", "✓ Fast-forward pull succeeded (HEAD @ e58a0f3).", "ok");
    flag("vps", "active", false);
    log("all", "⇄ laptop, origin and vps agree on e58a0f3", "in");
  },

  async clash(id) {
    log("laptop", "● commit d20c6b8 feat(config): raise pool size to 50 (+1/-1)", "gold");
    addCommit("laptop", "d20c6b8", "feat(config): raise pool size to 50 (+1/-1)");
    log("vps", "● commit f71e9a4 fix(config): cap pool size at 20 (+1/-1)", "gold");
    addCommit("vps", "f71e9a4", "fix(config): cap pool size at 20 (+1/-1)");
    await sleep(900, id); clock += 2;
    flag("vps", "active", true);
    await send("vps", "origin", id);
    addCommit("origin", "f71e9a4", "fix(config): cap pool size at 20 (+1/-1)");
    log("vps", "↗ pushed to origin/main", "ok");
    flag("vps", "active", false);

    await sleep(900, id); clock += 5;
    flag("laptop", "active", true);
    await send("origin", "laptop", id);
    log("laptop", "⇄ Divergent history (1 local, 1 remote). Running git merge-tree --write-tree HEAD origin/main", "in");
    await sleep(1100, id); clock += 1;
    flag("laptop", "active", false);
    flag("laptop", "alert", true);
    log("laptop", "⛨ [CLASH SHIELD] Merge conflict detected in-memory with 'origin/main'; aborting rebase before disk or working tree touch.", "bad");
    log("laptop", "  conflicting: config/pool.yaml · working tree untouched · HEAD stays d20c6b8");
    log("laptop", "✉ alert sent: Telegram · webhook", "gold");
    await sleep(1600, id); clock += 74;
    log("you", "$ syncalibur resolve --theirs");
    await sleep(700, id); clock += 1;
    flag("laptop", "alert", false);
    addCommit("laptop", "3b8c1d7", "chore(sync): resolve conflicts using remote (theirs)");
    log("laptop", "✓ Conflicts resolved with --theirs and committed.", "ok");
    await send("laptop", "origin", id);
    addCommit("origin", "3b8c1d7", "chore(sync): resolve conflicts using remote (theirs)");
    log("laptop", "↗ pushed to origin/main · no force-push", "ok");
    await sleep(900, id); clock += 45;
    await send("origin", "vps", id);
    addCommit("vps", "3b8c1d7", "chore(sync): resolve conflicts using remote (theirs)");
    log("vps", "✓ Fast-forward pull succeeded (HEAD @ 3b8c1d7).", "ok");
    log("all", "⇄ laptop, origin and vps agree on 3b8c1d7", "in");
  },
};

async function play(name) {
  const id = ++runId;
  paused = false;
  pauseBtn.textContent = "Pause";
  pauseBtn.setAttribute("aria-pressed", "false");
  runBtns.forEach((b) => b.setAttribute("aria-current", String(b.dataset.run === name)));
  reset();
  try { await scenarios[name](id); } catch { /* cancelled by a newer run */ }
}

runBtns.forEach((b) => b.addEventListener("click", () => { autoplay.disconnect(); play(b.dataset.run); }));
pauseBtn.addEventListener("click", () => {
  paused = !paused;
  pauseBtn.textContent = paused ? "Resume" : "Pause";
  pauseBtn.setAttribute("aria-pressed", String(paused));
});

// Play once when the plate scrolls into view
reset();
const autoplay = new IntersectionObserver((entries) => {
  if (entries.some((e) => e.isIntersecting)) { autoplay.disconnect(); play("clean"); }
}, { threshold: 0.35 });
autoplay.observe(stage);
