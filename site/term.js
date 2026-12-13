// Plate II: a small working shell. `syncalibur watch` replays the real monitor (same layout as renderWatch in watch.go)
const plate = document.querySelector(".shell");
if (plate) {
  const COLS = 78, ROWS_LOG = 8, TRACK = 30;
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const screen = plate.querySelector(".term-screen");
  const scroller = plate.querySelector(".term-scroll");
  const promptRow = plate.querySelector(".term-prompt");
  const input = plate.querySelector(".term-input");

  const wordmark = [
    " ████  █   █  █   █   ████   ███   █      ███  ████   █   █  ████ ",
    "█       █ █   ██  █  █      █   █  █       █   █   █  █   █  █   █",
    " ███     █    █ █ █  █      █████  █       █   ████   █   █  ████ ",
    "    █    █    █  ██  █      █   █  █       █   █   █  █   █  █  █ ",
    "████     █    █   █   ████  █   █  █████  ███  ████    ███   █   █",
  ];
  // logo.png rendered as braille, 22x11 cells
  const emblem = [
    "⠀⠀⠀⠀⠀⠀⣀⠤⠴⠒⠠⠄⠒⠤⢤⣀⠀⠀⠀⠀⠀⠀", "⠀⠀⠀⢀⠔⠋⠀⠀⠀⠀⣼⣧⠀⠀⠀⠈⠙⢦⡀⠀⠀⠀", "⠀⢀⡴⠁⠀⠀⠀⠀⠠⡇⢻⡟⠀⢀⠀⢐⡄⠀⠙⣦⠀⠀",
    "⠀⡾⠀⣀⡿⠀⠰⣤⡀⠁⠉⠋⠈⠀⣤⣼⠁⠾⣅⠈⣧⠀", "⢸⣧⡤⠅⠀⠘⠁⠹⡷⠠⠠⡄⠂⢺⡿⠁⠴⠀⠨⢥⣼⡆", "⢸⠀⠀⠓⠾⣷⣦⡀⠀⡔⡫⢭⢳⡁⢂⣴⣾⡿⠞⠁⢸⡇",
    "⢸⡄⠀⠀⠀⠸⢿⣯⣁⢣⡣⠜⡱⣃⣹⡿⠟⠀⠀⠀⢸⡇", "⠀⢧⠀⠀⠀⠀⠀⢠⠽⣷⣶⣶⡶⡿⡄⠀⠀⠀⠀⢀⡿⠀", "⠀⠈⢷⡀⢀⡠⡀⠀⠀⠈⠻⠟⠁⠂⠀⢀⢄⣀⢠⠞⠁⠀",
    "⠀⠀⠀⠙⢦⣙⠺⢶⣤⣄⣀⣀⣠⣤⡶⠗⣫⠖⠋⠀⠀⠀", "⠀⠀⠀⠀⠀⠈⠙⠒⠦⠬⠬⠥⠥⠴⠒⠋⠀⠀⠀⠀⠀⠀",
  ];

  const esc = (s) => s.replace(/[&<>]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[c]);
  const span = (cls, s) => `<span class="w-${cls}">${esc(s)}</span>`;
  const trunc = (s, n) => { const r = [...s]; return r.length > n ? r.slice(0, n - 1).join("") + "…" : s; };
  const pad = (s, n) => s + " ".repeat(Math.max(0, n - [...s].length));
  const PS1 = `${span("ok", "yusuf@laptop")}:${span("sync", "~/code/api")}$ `;

  // ---- state shared by the shell and the monitor
  const st = {
    twoWay: true, paused: false, head: "9e01b7c", ahead: 0, behind: 0, lastPush: "14:01:40",
    events: [], packet: { row: 0, frame: -1 }, errUntil: 0, notice: "", noticeUntil: 0,
  };
  let scroll = [];      // shell scrollback, HTML lines
  let watching = false;
  let run = 0;          // bumps to cancel a running replay
  let hidden = true;    // off-screen pauses the replay without touching the p state
  let clock = 14 * 3600 + 2 * 60;
  const ts = () => {
    clock += 1 + Math.floor(Math.random() * 3);
    const h = Math.floor(clock / 3600), m = Math.floor(clock / 60) % 60, s = clock % 60;
    return [h, m, s].map((n) => String(n).padStart(2, "0")).join(":");
  };
  const hash = () => Math.random().toString(16).slice(2, 9);

  const header = () => [
    `<span class="w-mark">${esc(wordmark.join("\n"))}</span>`,
    span("text", pad("syncalibur 2.28.2 · git autopilot", 52)) + span("dim", "type help, or syncalibur watch"),
    span("dim", "─".repeat(COLS)),
  ].join("\n");

  function welcome() {
    const side = ["", "", "", `Welcome to ${span("text", "syncalibur 2.28.2")}  ${span("dim", "live monitor")}`, "",
      span("dim", "watching ~/code/api"), span("dim", "q quit · s sync · p pause"), "", "", "", ""];
    const plain = (h) => h.replace(/<[^>]+>/g, "").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">");
    const rows = [span("dim", "╭" + "─".repeat(COLS - 2) + "╮")];
    emblem.forEach((e, i) => {
      const left = `  <span class="w-emblem">${esc(e)}</span>    ${side[i]}`;
      const width = 2 + 22 + 4 + [...plain(side[i])].length;
      rows.push(span("dim", "│") + left + " ".repeat(Math.max(0, COLS - 2 - width)) + span("dim", "│"));
    });
    rows.push(span("dim", "╰" + "─".repeat(COLS - 2) + "╯"));
    return rows.join("\n");
  }

  function lane(prefix, arrow, left, suffix, row) {
    const t = Array(TRACK).fill("─");
    if (st.packet.row === row && st.packet.frame >= 0) {
      let pos = Math.floor((st.packet.frame * (TRACK - 1)) / 11);
      if (row === 1) pos = TRACK - 1 - pos;
      t[pos] = "●";
    }
    return left ? prefix + arrow + t.join("") + suffix : prefix + t.join("") + arrow + suffix;
  }

  const kindCls = { commit: "ok", pushed: "ok", pull: "ok", rebase: "ok", clash: "err", error: "err", warn: "warn", push: "gold" };
  function monitor() {
    const now = performance.now();
    const red = now < st.errUntil;
    const rule = span("dim", "─".repeat(COLS));
    const out = [span("head", trunc(`Syncalibur watch · api · main · ${st.twoWay ? "two-way" : "one-way"} · autopilot`, COLS)), rule];
    out.push(span(red ? "err" : "gold", lane("  this machine  ", "▶", false, "  origin · gitlab", 0)));
    out.push(st.twoWay ? span(red ? "err" : "sync", lane("                ", "◀", true, "  pull every 45s", 1)) : span("dim", "                pull off"));
    out.push(rule);
    const evs = st.events.slice(-ROWS_LOG);
    for (let i = 0; i < ROWS_LOG - evs.length; i++) out.push("");
    for (const e of evs) out.push(span(kindCls[e.kind] || "slate", trunc(`${e.time}  ${e.text}${e.count > 1 ? ` · ×${e.count}` : ""}`, COLS)));
    out.push(rule);
    if (st.notice && now > st.noticeUntil) st.notice = "";
    const tail = st.notice || "q quit  s sync  p pause";
    const daemon = st.paused ? "paused" : "running";
    out.push(span("bar", pad(trunc(`${tail} · daemon ${daemon} · ahead ${st.ahead} · behind ${st.behind} · HEAD ${st.head} · last push ${st.lastPush}`, COLS), COLS)));
    return out.join("\n");
  }

  function paint() {
    const body = scroll.join("\n");
    screen.innerHTML = body + (watching ? (body ? "\n" : "") + welcome() + "\n" + monitor() : "");
    promptRow.hidden = watching;
    scroller.scrollTop = scroller.scrollHeight;
  }
  const print = (...lines) => { scroll.push(...lines); if (scroll.length > 400) scroll = scroll.slice(-400); paint(); };

  // ---- the replay
  function add(kind, text) {
    const last = st.events[st.events.length - 1];
    if (kind === "settle" && last && last.kind === "settle") { last.count++; last.time = ts(); }
    else st.events.push({ kind, text, time: ts(), count: 1 });
    if (kind === "clash" || kind === "error") st.errUntil = performance.now() + 1000;
    paint();
  }
  function notify(text) { st.notice = text; st.noticeUntil = performance.now() + 3000; paint(); }
  const sleep = (ms, id) => new Promise((res, rej) => {
    const tick = () => {
      if (id !== run) return rej(new Error("cancel"));
      if (st.paused || hidden) return setTimeout(tick, 100);
      ms -= 50;
      ms <= 0 ? res() : setTimeout(tick, 50);
    };
    setTimeout(tick, 50);
  });
  async function packet(row, id) {
    st.packet.row = row;
    if (!reduced) for (let f = 0; f <= 11; f++) { st.packet.frame = f; paint(); await sleep(60, id); }
    st.packet.frame = -1; paint();
  }
  const TARGETS = "GitHub: YusufKaya00/api, GitLab: yusuf/api";
  async function pushed(id) {
    add("push", `↗ Pushing 'main' -> ${TARGETS}`);
    await packet(0, id);
    add("pushed", `✓ Push succeeded (${TARGETS}).`);
    st.ahead = 0; st.lastPush = st.events[st.events.length - 1].time; paint();
  }
  async function scene(id) {
    for (let i = 0; i < 4; i++) { add("settle", "✦ Changes detected; waiting for writes to settle..."); await sleep(500, id); }
    add("batch", "⏳ Batching rapid edits (cooldown: 4s remaining before push)"); await sleep(900, id);
    add("commit", "✓ [Smart Stage: api] Committed 2 file(s): feat(api): add rate limit (+41/-3)");
    st.ahead = 1; st.head = hash(); paint(); await sleep(600, id);
    await pushed(id); await sleep(1600, id);
    if (!st.twoWay) { await sleep(1400, id); return; }
    st.behind = 1; paint();
    add("pull", "↙ Bidirectional Sync: Remote 'origin/main' has 1 new commit(s). Fast-forwarding...");
    await packet(1, id);
    st.behind = 0; st.head = hash();
    add("pull", `✓ Fast-forward pull succeeded (HEAD @ ${st.head}).`); await sleep(1800, id);
    for (let i = 0; i < 2; i++) { add("settle", "✦ Changes detected; waiting for writes to settle..."); await sleep(450, id); }
    add("commit", "✓ [Smart Stage: docs] Committed 1 file(s): docs: note rate limit (+6/-0)");
    st.ahead = 1; st.behind = 1; paint(); await sleep(700, id);
    add("rebase", "⇄ Bidirectional Sync: Divergent history (1 local, 1 remote). In-memory conflict check passed. Rebasing cleanly...");
    await packet(1, id);
    st.behind = 0; st.head = hash();
    add("rebase", "✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.");
    await pushed(id); await sleep(1800, id);
    add("commit", "✓ [Smart Stage: api] Committed 1 file(s): fix(api): limit window (+2/-2)");
    st.ahead = 1; st.behind = 1; paint(); await sleep(700, id);
    add("clash", "⛨ [CLASH SHIELD] Merge conflict detected in-memory with 'origin/main'; aborting rebase before disk or working tree touch.");
    add("warn", "▲ Your working tree is untouched. Run 'syncalibur resolve --ours|--theirs' when ready.");
    await sleep(3200, id);
  }
  async function startWatch() {
    const id = ++run;
    watching = true; st.paused = false; st.packet.frame = -1;
    st.events = [
      { kind: "info", text: `◆ Targets: ${TARGETS}`, time: "14:01:12", count: 1 },
      { kind: "pushed", text: `✓ Push succeeded (${TARGETS}).`, time: "14:01:40", count: 1 },
    ];
    paint();
    plate.focus({ preventScroll: true });
    try { for (;;) await scene(id); } catch { /* cancelled */ }
  }
  function stopWatch() {
    run++; watching = false;
    print(span("dim", "watch: stopped"));
    input.focus({ preventScroll: true });
  }

  // ---- the shell
  const usage = [
    `  ${span("gold", "Usage:")} syncalibur {save|push|status|watch|pull|pause|resume|mode|version|...}`,
    "",
    `    ${span("sync", pad("save [msg]", 22))} One-shot quicksave: secret scan + syntax check + commit + push`,
    `    ${span("sync", pad("undo [N]", 22))} Revert N commits via soft reset (keeps the working tree)`,
    `    ${span("sync", pad("status", 22))} Dashboard for this repository`,
    `    ${span("sync", pad("watch [path]", 22))} Live monitor: pushes, pulls and conflicts as they happen`,
    `    ${span("sync", pad("pull", 22))} Fetch now and rebase only if the merge is clean in memory`,
    `    ${span("sync", pad("pause | resume", 22))} Pause or resume auto-commits without stopping the daemon`,
    `    ${span("sync", pad("mode [name]", 22))} autopilot | manual`,
    `    ${span("sync", pad("resolve [--ours|--theirs]", 22))} Settle a conflict the Clash Shield stopped`,
    `    ${span("sync", pad("version", 22))} Print the release version`,
  ];
  const cmds = {
    help: () => print(
      "Commands in this demo:",
      `  ${span("sync", "syncalibur")} ${span("dim", "[watch|status|pull|pause|resume|mode|version|help]")}`,
      `  ${span("sync", "git")} ${span("dim", "[status|log]")}   ${span("sync", "ls")}   ${span("sync", "pwd")}   ${span("sync", "clear")}`,
      span("dim", "Up and Down walk the history. Inside watch: q quit, s sync, p pause.")),
    clear: () => { scroll = []; paint(); },
    pwd: () => print("/home/yusuf/code/api"),
    ls: () => print(`${span("sync", "cmd")}  ${span("sync", "internal")}  go.mod  go.sum  README.md  .syncalibur`),
    git: (a) => {
      if (a[0] === "log") return print(`${span("gold", st.head)} (HEAD -> main, origin/main) feat(api): add rate limit`,
        `${span("gold", "9e01b7c")} chore: bump deps`, `${span("gold", "4c2a1d0")} docs: describe the limiter`);
      if (a[0] === "status") return print("On branch main", "Your branch is up to date with 'origin/main'.", "", "nothing to commit, working tree clean");
      print(`git: '${esc(a[0] || "")}' is not covered by this demo. Try git status or git log`);
    },
    syncalibur: (a) => {
      const sub = a[0] || "help";
      if (sub === "watch") return startWatch();
      if (sub === "help" || sub === "-h" || sub === "--help") return print(...usage);
      if (sub === "version" || sub === "-v") return print(`Syncalibur ${span("gold", "v2.28.2")} · linux/amd64`);
      if (sub === "mode") return print(`Mode: ${span("gold", "autopilot")} ${span("dim", "(commits and pushes when you pause typing)")}`);
      if (sub === "pause") { st.paused = true; return print(`${span("warn", "⏸")} Auto-commits paused for api. The daemon keeps running.`); }
      if (sub === "resume") { st.paused = false; return print(`${span("ok", "▶")} Auto-commits resumed for api.`); }
      if (sub === "pull") {
        if (!st.twoWay) return print(`${span("warn", "▲")} Two-way sync is off for this repository; nothing to pull.`);
        return print(`${span("sync", "↙")} Fetching origin/main...`, `${span("ok", "✓")} Already up to date (HEAD @ ${st.head}).`);
      }
      if (sub === "status") return print(
        `${span("gold", "◆ api")}  main · ${st.twoWay ? "two-way" : "one-way"} · autopilot`,
        `  daemon    ${span("ok", st.paused ? "paused" : "running")}`,
        `  remotes   origin (GitHub) · gitlab`,
        `  ahead 0 · behind 0 · HEAD ${st.head} · last push ${st.lastPush}`,
        `  shields   ${span("ok", "secret on")} · ${span("ok", "syntax on")} · ${span("ok", "clash on")}`);
      print(`${span("err", "✕")} Unknown command '${esc(sub)}'. Run 'syncalibur help'.`);
    },
  };
  const history = [];
  let hpos = 0;
  function exec(line) {
    print(PS1 + esc(line));
    const words = line.trim().split(/\s+/).filter(Boolean);
    if (!words.length) return;
    history.push(line); hpos = history.length;
    const fn = cmds[words[0]];
    fn ? fn(words.slice(1)) : print(`bash: ${esc(words[0])}: command not found`);
  }

  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); const v = input.value; input.value = ""; exec(v); }
    else if (e.key === "ArrowUp" && hpos > 0) { e.preventDefault(); input.value = history[--hpos]; }
    else if (e.key === "ArrowDown") { e.preventDefault(); hpos = Math.min(history.length, hpos + 1); input.value = history[hpos] || ""; }
    else if (e.key === "l" && e.ctrlKey) { e.preventDefault(); cmds.clear(); }
  });
  plate.addEventListener("keydown", (e) => {
    if (!watching || e.target === input) return;
    const k = e.key.toLowerCase();
    if (k === "q" || (k === "c" && e.ctrlKey)) { e.preventDefault(); stopWatch(); }
    else if (k === "s") { e.preventDefault(); notify(st.twoWay ? "sync requested" : "pull is off for this repo"); }
    else if (k === "p") { e.preventDefault(); st.paused = !st.paused; notify(st.paused ? "paused" : "resumed"); }
  });
  scroller.addEventListener("click", () => { if (!watching && !getSelection().toString()) input.focus({ preventScroll: true }); });

  plate.querySelectorAll("[data-watch-dir]").forEach((b) => b.addEventListener("click", () => {
    st.twoWay = b.dataset.watchDir === "two";
    plate.querySelectorAll("[data-watch-dir]").forEach((x) => x.setAttribute("aria-pressed", String(x === b)));
    if (watching) startWatch(); else paint();
  }));

  // Type the first command by itself, once, unless the visitor already typed
  let typed = false;
  input.addEventListener("input", () => { typed = true; });
  async function autoType() {
    const cmd = "syncalibur watch";
    for (const ch of cmd) {
      if (typed) return;
      input.value += ch;
      await new Promise((r) => setTimeout(r, reduced ? 0 : 70));
    }
    await new Promise((r) => setTimeout(r, 300));
    if (!typed) { input.value = ""; exec(cmd); }
  }

  plate.querySelector(".term-head").innerHTML = header();
  paint();
  let started = false;
  new IntersectionObserver((entries) => {
    hidden = !entries.some((e) => e.isIntersecting);
    if (!hidden && !started) { started = true; autoType(); }
  }, { threshold: 0.25 }).observe(plate);
}
