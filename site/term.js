// Plate II: a small demo shell. What `syncalibur ...` prints here was copied from the real commands, run on a throwaway
// repository; the monitor has the layout of renderWatch in watch.go. The state behind it is made up.
const plate = document.querySelector(".shell");
if (plate) {
  const VERSION = "v2.28.2"; // only shown by `syncalibur status`
  const TARGET = "GitHub: you/api";
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const narrowQuery = matchMedia("(max-width: 640px)");
  let narrow = narrowQuery.matches;
  let COLS = narrow ? 60 : 78;
  const ROWS_LOG = 12, TRACK = 30;
  const screen = plate.querySelector(".term-screen");
  const scroller = plate.querySelector(".term-scroll");
  const promptRow = plate.querySelector(".term-prompt");
  const input = plate.querySelector(".term-input");
  const keyBtns = plate.querySelectorAll("[data-key]");
  const pauseKeyBtn = plate.querySelector('[data-key="p"]');
  const live = plate.querySelector("[aria-live]");
  narrowQuery.addEventListener("change", (e) => { narrow = e.matches; COLS = narrow ? 60 : 78; paint(); });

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
  const cells = (s) => [...s].length;
  const trunc = (s, n) => (cells(s) > n ? [...s].slice(0, n - 1).join("") + "…" : s);
  const pad = (s, n) => s + " ".repeat(Math.max(0, n - cells(s)));
  const RULE = "─".repeat(72);
  const PS1 = `${span("ok", "you@laptop")}:${span("sync", "~/code/api")}$ `;

  // ---- state shared by the shell and the monitor
  const st = {
    twoWay: true, paused: false, mode: "autopilot", pushing: false,
    commits: [ // newest first; the first `ahead` ones are not pushed
      { h: "9e01b7c", m: "feat(limit): add limit.go (+24/-0)" },
      { h: "4c2a1d0", m: "docs(README): update README.md (+3/-1)" },
      { h: "17be0f3", m: "chore: initial import" },
    ],
    ahead: 0, behind: 0, lastPush: "14:01:41",
    dirty: [],        // [{ path, kind: "ok" | "secret" | "syntax", isNew }]
    undone: [],       // one entry per undo: { commits, ahead }
    conflict: null,   // the remote's commit that doesn't fit
    events: [], packet: { row: 0, frame: -1 }, errUntil: 0, notice: "", noticeUntil: 0,
  };
  let scroll = [];      // shell scrollback, HTML lines
  let watching = false;
  let run = 0;          // bumps to cancel a running replay
  let hidden = true;    // off-screen pauses the replay without touching the p state
  let clock = 14 * 3600 + 2 * 60;
  const time = (after = 0) => {
    clock += after;
    return [Math.floor(clock / 3600) % 24, Math.floor(clock / 60) % 60, clock % 60].map((n) => String(n).padStart(2, "0")).join(":");
  };
  const today = () => { const d = new Date(); return [d.getFullYear(), d.getMonth() + 1, d.getDate()].map((n) => String(n).padStart(2, "0")).join("-"); };
  const hash = () => (Math.floor(Math.random() * 0xfffffff) + 0x10000000).toString(16).slice(-7);
  const head = () => st.commits[0].h;

  const header = () => `<span class="w-mark">${esc(wordmark.join("\n"))}</span>`;

  function greeting() {
    const side = ["", "", span("text", narrow ? "A demo of Syncalibur" : "A demo of Syncalibur in your browser"), "",
      ...(narrow ? ["The answers are copied from", "the real commands."] : ["The answers are copied from the real commands."]), "",
      `Type ${span("sync", "help")}${narrow ? "" : ", or"}`, narrow ? `or ${span("sync", "syncalibur watch")}` : span("sync", "syncalibur watch")];
    return emblem.map((e, i) => `  <span class="w-emblem">${esc(e)}</span>    ${side[i] || ""}`).join("\n") + "\n";
  }

  // ---- the monitor
  function lane(prefix, arrow, left, suffix, row) {
    const t = Array(TRACK - (narrow ? 8 : 0)).fill("─");
    if (st.packet.row === row && st.packet.frame >= 0) {
      let pos = Math.floor((st.packet.frame * (t.length - 1)) / 11);
      if (row === 1) pos = t.length - 1 - pos;
      t[pos] = "●";
    }
    return left ? prefix + arrow + t.join("") + suffix : prefix + t.join("") + arrow + suffix;
  }

  // Same order as repoState.label in state.go
  function label() {
    if (st.paused) return "⏸ PAUSED";
    if (st.conflict) return "⚔ CONFLICT";
    if (st.pushing) return "↗ PUSHING";
    if (st.mode === "manual") return "⏸ MANUAL";
    return st.ahead ? `↑ QUEUED ${st.ahead}` : "✓ IN SYNC";
  }

  const kindCls = { commit: "ok", pushed: "ok", pull: "ok", rebase: "ok", clash: "err", error: "err", warn: "warn", push: "gold" };
  function monitor() {
    const now = performance.now();
    const red = now < st.errUntil;
    const rule = span("dim", "─".repeat(COLS));
    const out = [span("head", trunc(`Syncalibur watch · api · main · ${st.twoWay ? "two-way" : "one-way"} · ${st.mode}`, COLS)), rule];
    out.push(span(red ? "err" : "gold", lane("  this machine  ", "▶", false, "  origin", 0)));
    out.push(st.twoWay ? span(red ? "err" : "sync", lane("                ", "◀", true, "  pull every 45s", 1)) : span("dim", "                pull off"));
    out.push(rule);
    const evs = st.events.slice(-ROWS_LOG);
    for (let i = 0; i < ROWS_LOG - evs.length; i++) out.push("");
    for (const e of evs) {
      const suffix = e.count > 1 ? ` · ×${e.count}` : "";
      out.push(span(kindCls[e.kind] || "slate", `${e.time}  ${trunc(e.text, COLS - 10 - cells(suffix))}${suffix}`));
    }
    out.push(rule);
    if (st.notice && now > st.noticeUntil) st.notice = "";
    const tail = st.notice || "q quit  s sync  p pause";
    out.push(span("bar", pad(trunc(`${tail} · ${label()} · ahead ${st.ahead} · behind ${st.behind} · HEAD ${head()} · last push ${st.lastPush}`, COLS), COLS)));
    return out.join("\n");
  }

  function paint() {
    screen.innerHTML = watching ? monitor() : scroll.join("\n");
    promptRow.hidden = watching;
    keyBtns.forEach((b) => { b.hidden = (b.dataset.key === "watch") === watching; });
    if (pauseKeyBtn) {
      pauseKeyBtn.textContent = st.paused ? "Resume" : "Pause";
    }
    scroller.scrollTop = watching ? 0 : scroller.scrollHeight;
  }
  let captureBuf = null;
  const stripHTML = (html) => { const d = document.createElement("div"); d.innerHTML = html; return d.textContent; };
  const print = (...lines) => {
    scroll.push(...lines);
    if (scroll.length > 400) scroll = scroll.slice(-400);
    if (captureBuf) captureBuf.push(...lines);
    paint();
  };

  // ---- the replay
  function add(kind, text, after = 0) {
    const last = st.events[st.events.length - 1];
    if (kind === "settle" && last && last.kind === "settle") { last.count++; last.time = time(after); }
    else st.events.push({ kind, text, time: time(after), count: 1 });
    if (kind === "clash" || kind === "error") { st.errUntil = performance.now() + 1000; setTimeout(() => { if (watching) paint(); }, 1050); }
    paint();
  }
  function notify(text) { st.notice = text; st.noticeUntil = performance.now() + 3000; setTimeout(() => { if (watching) paint(); }, 3050); paint(); }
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
  const COOLDOWN = "⏳ Batching rapid edits before the push (5s cooldown)...";
  const conflictLine = () => `⛨ Merge conflict with 'origin/main' in: config/pool.yaml. Nothing was changed; local edits are still committed here, but not pushed.`;
  async function commit(msg, id) {
    for (let i = 0; i < 4; i++) { add("settle", "✦ Changes detected; waiting for writes to settle...", 1); await sleep(400, id); }
    st.commits.unshift({ h: hash(), m: msg }); st.ahead++;
    add("commit", `✓ Committed 1 file(s): ${msg}`, 6); await sleep(500, id);
    add("batch", COOLDOWN); await sleep(1000, id);
  }
  async function push(id) {
    st.pushing = true;
    add("push", `↗ Pushing 'main' -> ${TARGET}...`, 5);
    await packet(0, id);
    st.pushing = false; st.ahead = 0; st.lastPush = time(1);
    add("pushed", `✓ Push succeeded (${TARGET}).`); await sleep(1800, id);
  }
  async function scene(id) {
    await sleep(600, id);
    st.dirty = st.dirty.filter((f) => f.kind !== "ok"); // the daemon got there first
    await commit("feat(limit): update Limit() (+4/-1)", id);
    await push(id);
    if (!st.twoWay) {
      clock += 95;
      await commit("docs(README): update README.md (+6/-0)", id);
      await push(id);
      clock += 40;
      return commit("fix(limit): update window.go (+2/-2)", id).then(() => push(id));
    }
    clock += 25; st.behind = 1;
    add("pull", "↙ Bidirectional Sync: Remote 'origin/main' has 1 new commit(s). Fast-forwarding...");
    await packet(1, id);
    st.behind = 0; st.commits.unshift({ h: hash(), m: "docs(runbook): add runbook.md (+8/-0)" });
    add("pull", `✓ Fast-forward pull succeeded (HEAD @ ${head()}).`); await sleep(1800, id);
    clock += 50;
    await commit("docs(README): update README.md (+6/-0)", id);
    st.behind = 1; clock += 5;
    add("rebase", "⇄ Bidirectional Sync: Divergent history (1 local, 1 remote).");
    await packet(1, id);
    st.behind = 0;
    st.commits.splice(0, 1, { h: hash(), m: st.commits[0].m }, { h: hash(), m: "fix(runbook): update runbook.md (+1/-1)" });
    add("rebase", "✓ Rebase succeeded! Replayed 1 local commit(s) onto 'origin/main'.", 1);
    await push(id);
    clock += 70;
    await commit("build(pool): update pool.yaml (+1/-1)", id);
    st.behind = 1; st.conflict = { h: hash(), m: "build(pool): update pool.yaml (+1/-1)" };
    add("clash", conflictLine(), 5);
  }
  async function startWatch(byUser) {
    const id = ++run;
    watching = true; st.pushing = false; st.packet.frame = -1; st.notice = "";
    st.behind = st.conflict ? 1 : 0;
    st.events = [
      { kind: "info", text: "● Syncalibur started. Repo: /home/you/code/api (scope: ., watcher: inotifywait)", time: "14:01:12", count: 1 },
      { kind: "info", text: `◆ Targets: ${TARGET}`, time: "14:01:12", count: 1 },
      { kind: "pushed", text: `✓ Push succeeded (${TARGET}).`, time: "14:01:41", count: 1 },
    ];
    if (st.conflict) st.events.push({ kind: "clash", text: conflictLine(), time: time(), count: 1 });
    paint();
    // Never take the focus from somebody who is only reading
    if (byUser) scroller.focus({ preventScroll: true });
    if (st.conflict || st.undone.length || st.mode === "manual") return; // nothing happens until the visitor acts
    try { await scene(id); } catch { /* cancelled */ }
  }
  function stopWatch() {
    run++; watching = false;
    if (!st.paused && (st.pushing || (st.ahead && !st.conflict))) { st.pushing = false; st.ahead = 0; st.lastPush = time(6); } // the daemon goes on
    st.behind = st.conflict ? 1 : 0;
    if (scroll.length) paint(); else print(greeting());
  }
  function key(k) {
    if (k === "q") { stopWatch(); live.textContent = "Monitor closed. Back in shell."; return; }
    if (k === "s") {
      const msg = st.paused ? "paused: press p to resume first" : "✦  Asked the daemon to sync api now.";
      notify(msg); live.textContent = msg; return;
    }
    if (k === "p") {
      if (st.paused) { resume(); const msg = "▶  Syncalibur resumed for api."; notify(msg); live.textContent = msg; return; }
      st.paused = true;
      add("warn", "▲  Paused by user. Run 'syncalibur resume' or press [p] in 'syncalibur status' to resume.", 1);
      const msg = "▲  Syncalibur paused for api. Run 'syncalibur resume' to continue.";
      notify(msg); live.textContent = msg;
    }
  }

  // ---- the shell
  const row = (cmd, text) => `    ${span("sync", pad(cmd, 26))}${esc(text)}`;
  const note = (text) => span("dim", text);
  const log = (cls, text) => `${note(`[${today()} ${time(1)}]`)} ${span(cls, text)}`;
  const inspect = [span("sync", "◈ Syncalibur Preflight & Safety Inspection") + " [api @ main]", note(RULE)];

  const usage = [
    "",
    `  Syncalibur ${VERSION} - git autopilot, one way or both`,
    "",
    "  Usage: syncalibur <command> [options] [repo path]",
    "  Without a path, a command is about the repository you are in, else about the configured one.",
    "",
    "  Save and sync:",
    row("save | push [msg]", "Commit what is safe to commit, pull, push"),
    row("pull", "Get the remote's new commits, without overwriting your work"),
    row("sync", "Ask the running daemon to sync now"),
    row("pause | resume", "Stop and restart auto-sync without stopping the daemon"),
    row("mode [autopilot|manual]", "Show or set the mode (--local: only on this machine, --global: the default)"),
    "",
    "  Check and protect:",
    row("check", "What would be committed, and what is held back (exit code 2: syntax, 3: secrets)"),
    "",
    "  Go back:",
    row("undo [N]", "Take the last N commits off this branch and pause auto-sync; your files stay as they are"),
    row("undo --revert [N]", "Take the last N commits back with a new commit, also on the other machines"),
    row("redo [N|--list]", "Bring undone commits back"),
    row("resolve", "Show conflicting files; keep --ours, --theirs (the remote's) or --both"),
    row("abort", "Cancel a merge or rebase that is in progress"),
    "",
    "  Look:",
    row("status [--static]", "Live dashboard (--static: print it once)"),
    row("watch [--plain]", "Live list of pushes, pulls and conflicts"),
    "",
    note("  (the demo knows these; the real list also has shield, hook, fleet, doctor, pr, release and more)"),
  ];
  const elsewhere = "commit shield hook checkpoint tidy pr release logs prompt doctor alert notify install start stop restart fleet uninstall version".split(" ");
  const wrongArg = (cmd, arg, known) => print(span("err", `✕ '${cmd}' does not know '${arg}'${known ? ` (${known})` : ""}.`), "  See 'syncalibur --help'.");

  const pushedLines = (n) => [`  ↗ Pushing ${n} commit(s) -> ${esc(TARGET)}...`, log("gold", `↗ Pushing 'main' -> ${TARGET}...`), log("ok", `✓ Push succeeded (${TARGET}).`)];
  // Back onto undone commits that are on the remote already
  function reattach() {
    const pushed = st.undone.some((u) => u.commits.length > u.ahead);
    if (!st.undone.length) return [];
    while (st.undone.length) { const u = st.undone.pop(); st.commits.unshift(...u.commits); st.ahead += u.ahead; }
    return pushed ? [log("sync", `↺ The undone commit(s) are already on the remote: 'main' is back at ${head()}. Edits made since then stay as they are.`)] : [];
  }
  function resume() { st.paused = false; return reattach(); }

  function takeUndo(n) {
    const commits = st.commits.splice(0, n);
    const ahead = Math.min(st.ahead, n);
    st.ahead -= ahead;
    st.undone.push({ commits, ahead });
    st.paused = true;
    return commits;
  }
  const withMerged = (list) => list.flatMap((c) => (c.merged ? [c, c.merged] : [c]));

  function save(args) {
    const out = [`${span("sync", "◈ Syncalibur Quicksave & Push")} [api @ main]`];
    const words = [];
    for (let i = 0; i < args.length; i++) {
      if (args[i] === "-m") continue;
      if (args[i] === "--dry-run") return print(...out, span("warn", "  ✦ --dry-run: nothing is committed or pushed"), ...check());
      if (args[i] === "--tidy" || args[i] === "--no-shield") return print(note(`(--no-shield and --tidy are not part of this demo)`));
      if (args[i].startsWith("-")) return wrongArg("save", args[i]);
      words.push(args[i]);
    }
    const undone = st.undone.length > 0;
    out.push(...reattach());
    if (undone) st.paused = false;
    const good = st.dirty.filter((f) => f.kind === "ok"), held = st.dirty.filter((f) => f.kind !== "ok");
    for (const f of held) {
      out.push(f.kind === "secret"
        ? log("err", `⛨ [SECRET SHIELD] Quarantined '${f.path}' (credential detected; excluded from commit, other files keep syncing)`)
        : log("warn", `▲ [SYNTAX HOLD] '${f.path}' looks unfinished (line 3: expected '}'); holding it back, other files keep syncing`));
    }
    if (good.length) {
      const msg = words.join(" ") || "feat(limit): update Rate() (+1/-1)";
      st.commits.unshift({ h: hash(), m: msg }); st.ahead++;
      st.dirty = held;
      out.push(log("ok", `✓ Committed ${good.length} file(s): ${msg}`));
    } else if (!held.length) out.push("  • Working tree clean (no new changes to commit)");
    if (held.length) {
      for (const f of held) out.push(f.kind === "secret"
        ? span("err", `  ⛨ Held back: ${f.path} (looks like it contains a password or key)`)
        : span("warn", `  ▲ Held back: ${f.path} (syntax error or conflict markers)`));
      out.push(`  ${held.length} file(s) held back and not committed. Fix them or add them to .gitignore.`,
        "  False alarm? 'syncalibur save --no-shield' commits them anyway, this one time.");
    }
    if (st.conflict) {
      out.push(log("err", conflictLine()), span("err", "  ✕ Not pushed: the remote has new commits that could not be combined with yours."),
        "    syncalibur resolve shows the files and lets you choose. Your commits are safe.");
    } else if (st.ahead) {
      out.push(...pushedLines(st.ahead), span("ok", `  ✓ PUSH SUCCESS  : main -> ${TARGET}`));
      st.ahead = 0; st.lastPush = time();
    } else out.push(span("ok", `  ✓ IN SYNC       : nothing to push ('main' is on ${TARGET}).`));
    if (undone) out.push(span("ok", "  ▶ Auto-sync is on again (it was paused by 'undo')."));
    if (held.length && !good.length) out.push(span("err", "  ✕ Nothing new was committed: every changed file was held back."));
    print(...out);
  }

  function check() {
    const secret = st.dirty.filter((f) => f.kind === "secret"), broken = st.dirty.filter((f) => f.kind === "syntax");
    const staged = st.undone.length ? 1 : 0;
    const out = [...inspect];
    if (secret.length) out.push(span("err", "⛨ QUARANTINED FILES (1)"), "  ✕ api/keys.py: GitHub token, line 1, ghp_…A2", ...(broken.length ? [""] : []));
    if (broken.length) out.push(span("warn", "▲ SYNTAX / CONFLICT ERRORS DETECTED (1)"), "  ✕ api/half.go:3: expected '}'");
    if (!secret.length && !broken.length) out.push(`  ⛨ Secret Shield : ${span("ok", "Clean")}`, `  ▲ Syntax Hold   : ${span("ok", "Valid")}`);
    out.push(`  ✦ Working Tree  : ${st.dirty.length + staged} changed file(s)`, ...(staged ? ["    • M  api/limit.go"] : []), ...st.dirty.map((f) => `    • ${f.isNew ? "??" : " M"} ${f.path}`));
    if (st.dirty.length + staged) out.push(`  ✦ Proposed Msg  : chore: auto-sync (${time(1)})`);
    const behind = st.behind + st.undone.reduce((n, u) => n + u.commits.length - u.ahead, 0);
    out.push(`  ⇄ Remote Status : Behind: ${behind} | Ahead: ${st.ahead} commit(s), as of the last fetch`, `  ↗ Push Targets  : ${TARGET}`, note(RULE));
    out.push("  Status: " + (secret.length ? "files that look like they contain secrets will be held back."
      : broken.length ? "files with syntax errors or conflict markers will be held back."
      : st.dirty.length + staged ? "Ready to sync. 'syncalibur save' commits and pushes."
      : st.conflict ? "this branch and the remote both have new commits. 'syncalibur save' combines them."
      : "All files are committed and pushed."));
    return out;
  }

  function status() {
    const holds = (kind) => st.dirty.some((f) => f.kind === kind);
    const blocked = holds("secret") ? "⛨ BLOCKED BY SECRET SHIELD (1 file(s) held back, the rest syncs)"
      : holds("syntax") ? "▲ BLOCKED BY SYNTAX HOLD (1 file(s) held back, the rest syncs)" : "";
    const line = (name, text) => `    ◈ ${pad(name, 10)}: ${text}`;
    return [
      "",
      note("  ╭" + "─".repeat(70) + "╮"),
      `${note("  │")}  ${span("gold", pad(`S Y N C A L I B U R ${VERSION}  •  Git Autopilot, One Way or Both`, 68))}${note("│")}`,
      note("  ╰" + "─".repeat(70) + "╯"),
      line("Status", st.paused ? span("warn", "▲ PAUSED (PID 4211 • continue with 'syncalibur resume')") + "  •  Go Engine + inotifywait"
        : span("ok", "● ONLINE (PID 4211)") + " [syncalibur • CPU 0.0% • RAM 10.0 MB]  •  Go Engine + inotifywait"),
      line("Sync Mode", st.mode === "manual" ? "⏸ manual (nothing is committed or pushed until 'syncalibur save')" : "⚡ autopilot (commits 5s after the last edit, then pushes)"),
      line("Watching", "/home/you/code/api (scope: .)"),
      line("Remote", "origin (1 target(s) • branch 'main')"),
      line("Push #1", "GitHub → you/api [main • SSH]"),
      line("Features", `${st.twoWay ? "✓ Two-way sync" : "○ One-way (push only)"} • ✓ Semantic Commits • ○ No failure alerts`),
      line("Push State", st.conflict ? span("err", `✕ BLOCKED BY A MERGE CONFLICT (Merge conflict with 'origin/main' in: config/pool.yaml • ${st.ahead} unpushed commit(s))`)
        : blocked ? span("err", blocked) : span("ok", `✓ IN SYNC (Pushed at ${st.lastPush} • ${head()} → ${TARGET})`)),
      line("Shield", "Poll 3s • Debounce 5s • ≤ 50 MiB & Secret Guard"),
      note("  (status --static, without the lines about your system; in a terminal, plain 'status' is a live dashboard)"),
    ];
  }

  function resolve(side) {
    if (!st.conflict) return print(span("ok", "✓ Nothing to resolve: 'main' already has everything that is on 'origin'."));
    if (!side) return print(
      span("warn", "▲ 'main' and 'origin/main' both changed these files, in ways that don't fit together:"),
      span("err", "    ✕ config/pool.yaml"), "",
      `  ${span("sync", "syncalibur resolve --ours")}     keep your version of these files`,
      `  ${span("sync", "syncalibur resolve --theirs")}   take the remote's version of these files`,
      `  ${span("sync", "syncalibur resolve --both")}     keep the lines of both, one after the other (good for notes and lists)`,
      "  Changes in all other files are kept from both sides, and the version you don't take stays in the history.",
      "  Or combine them by hand: git merge origin/main, edit the files, 'git add' them, then 'syncalibur resolve'.");
    const both = side === "--both";
    const whose = both ? "the lines of both versions" : side === "--ours" ? "your version" : "the remote's version";
    const merge = { h: hash(), m: "Merge remote-tracking branch 'refs/remotes/origin/main'", merged: st.conflict };
    st.commits.unshift(merge);
    print(`Combining 'main' with 'origin/main', ${both ? "with the lines of both" : `${whose} wins`} where they clash...`, `  ${whose} of:`, "    • config/pool.yaml",
      span("ok", `✓ Combined in commit ${merge.h}.`),
      ...(both ? ["  Look through these files when you have a moment: lines that say the same in two ways are both there."] : []),
      note(`  Both versions stay in the history. Yours: git show refs/syncalibur/backup-resolve-${Math.floor(Date.now() / 1000)}-000:<file>   The remote's: git show ${merge.merged.h}:<file>`),
      ...pushedLines(1).slice(1), span("ok", "✓ Pushed; the other machines get it with their next sync."));
    st.conflict = null; st.ahead = 0; st.behind = 0; st.lastPush = time();
  }

  const sub = {
    help: () => print(...usage),
    watch: () => startWatch(byHand),
    save, push: save,
    check: () => print(...check()),
    status: () => print(...status()),
    pull: () => {
      const title = `${span("sync", "◈ Syncalibur Safe Pull")} [api @ main]`;
      if (st.conflict) return print(title, log("err", conflictLine()), span("err", "  ✕ Not pulled: the remote has new commits that could not be combined with yours."),
        "    syncalibur resolve shows the files and lets you choose. Your commits are safe.");
      print(title, span("ok", "  ✓ Up to date with 'origin/main'."));
    },
    sync: () => print(st.paused ? `${span("err", "✕ Nothing was synced: auto-sync is paused for api.")} 'syncalibur resume' turns it on.` : span("sync", "✦  Asked the daemon to sync api now.")),
    pause: () => { st.paused = true; print(span("warn", "▲  Syncalibur paused for api. Run 'syncalibur resume' to continue.")); },
    resume: () => print(...resume(), span("ok", "▶  Syncalibur resumed for api.")),
    mode: ([m, ...rest]) => {
      if (m === "status") m = "";
      if (m && !["autopilot", "manual"].includes(m)) return print(span("err", `✕ '${m}' is not a mode. Use: syncalibur mode autopilot | manual | status`), "  See 'syncalibur --help'.");
      if (rest.length) return print(note("(--local and --global are not part of this demo)"));
      if (m) {
        st.mode = m; st.modeSet = true;
        return print(span("ok", `✓ Mode is now '${m}' for api (.syncalibur).`), "  ▲ .syncalibur is synced like any other file, so this changes your other machines too.",
          `    Only here? 'syncalibur mode ${m} --local', and undo the change to .syncalibur.`, "  The running daemon picks it up within a few seconds.");
      }
      print(`${span("sync", "◈ Syncalibur Mode")} [api]`, `  Mode : ${span("gold", st.mode)} (from: ${st.modeSet ? ".syncalibur in the repository" : "/home/you/Syncalibur/syncalibur.env"})`, "",
        "  autopilot  commits and pushes on its own, and pulls what other machines pushed",
        "  manual     does nothing in the background; 'syncalibur save [msg]' commits and pushes", "",
        "  Change it : syncalibur mode autopilot | manual   for this repository, on all your machines",
        "                ... --local                     on this machine only",
        "                ... --global                    the default for repositories without their own setting");
    },
    undo: (a) => {
      if (a[0] === "--revert") {
        if (a.length > 1 || st.undone.length) return print(note("(the demo can take back the last commit only: syncalibur undo --revert)"));
        const c = st.commits[0];
        if (c.merged || st.conflict) return print(note("(not part of this demo in the middle of a merge)"));
        const r = { h: hash(), m: `Revert "${c.m}"` };
        st.commits.unshift(r); st.lastPush = time(5);
        return print(`${span("sync", "◈ Syncalibur Undo (new commit)")} [taking back 1 commit(s)]`, `  - ${c.h} ${esc(c.m)}`,
          span("ok", `  ✓ Taken back in commit ${r.h}: ${r.m}`), "  The running daemon pushes it now.");
      }
      if (a[0] && !/^[1-9]\d{0,3}$/.test(a[0])) return wrongArg("undo", a[0]);
      const n = Number(a[0] || 1);
      if (n >= st.commits.length) return print(span("warn", `▲ Cannot undo ${n} commit(s): the history has no commit before that. Nothing was changed.`));
      const from = head(), onRemote = n > st.ahead;
      const gone = takeUndo(n);
      print(`${span("sync", "◈ Syncalibur Time Machine Undo")} [${n} commit(s): ${from} ➔ ${head()}]`, ...withMerged(gone).map((c) => `  - ${c.h} ${esc(c.m)}`),
        span("ok", "  ✓ Rolled back. Your files are unchanged; the undone changes are staged."), "  'syncalibur redo' brings the commit(s) back.",
        ...(onRemote ? [span("warn", "  ▲ These commits are already on the remote, and this undo does not remove them there."),
          "    'syncalibur resume' goes back to them and commits your new edits on top.",
          "    'syncalibur undo --revert' takes them back everywhere, with a new commit."] : []),
        "  ⏸ Auto-sync is paused. 'syncalibur resume' turns it on again.");
    },
    redo: (a) => {
      if (a[0] === "--list") {
        const list = [...st.undone].reverse().map((u, i) => `  [${i + 1}] ${u.commits[0].h} - ${esc(u.commits[0].m)}`);
        return print(span("sync", "◈ Undone commits, newest undo first:"), ...(list.length ? list : ["  (nothing to redo)"]));
      }
      if (a[0] && a[0] !== "1") return print(note("(the demo brings back one undo at a time: syncalibur redo)"));
      if (!st.undone.length) return print(span("warn", "▲ Cannot redo: there are 0 undo(s) to bring back. 'syncalibur redo --list' shows them."));
      const from = head(), u = st.undone.pop();
      st.commits.unshift(...u.commits); st.ahead += u.ahead;
      if (!st.undone.length) st.paused = false;
      print(`${span("sync", "◈ Syncalibur Time Machine Redo")} [${from} ➔ ${head()}]`, span("ok", `  ✓ Back at ${head()}. Your files are unchanged.`),
        ...(st.undone.length ? ["  There is an earlier undo as well; 'syncalibur redo' brings that back too.", "  ⏸ Auto-sync stays paused. 'syncalibur resume' turns it on."]
          : ["  ▶ Auto-sync is on again (it was paused by 'undo')."]));
    },
    resolve: (a) => {
      if (a[0] === "--abort" || a[0] === "abort") return sub.abort();
      if (!a[0]) return resolve("");
      if (a[0] === "--ours" || a[0] === "ours") return resolve("--ours");
      if (a[0] === "--theirs" || a[0] === "theirs") return resolve("--theirs");
      if (a[0] === "--both" || a[0] === "both") return resolve("--both");
      return wrongArg("resolve", a[0], "--ours, --theirs, --both, --abort");
    },
    abort: () => (st.conflict
      ? print(span("sync", "ℹ Nothing to abort in api: a sync stops before it changes your files."), "  Your branch and the remote both have new commits. 'syncalibur resolve' shows what is in the way.")
      : print(span("sync", "ℹ Nothing to abort: no merge or rebase is in progress in api."))),
  };

  const edits = {
    "": { path: "api/limit.go", kind: "ok", isNew: false, say: "Changed a line in api/limit.go." },
    secret: { path: "api/keys.py", kind: "secret", isNew: true, say: "Wrote an access token into api/keys.py." },
    broken: { path: "api/half.go", kind: "syntax", isNew: true, say: "Wrote half a function into api/half.go." },
  };
  const cmds = {
    help: () => print(
      "Commands in this demo:",
      `  ${span("sync", "syncalibur")} ${note("watch | status | save | check | pull | sync | pause | resume | mode")}`,
      `             ${note("undo | redo | resolve | abort | help")}`,
      `  ${span("sync", "edit")}       ${note("[secret | broken]  change a file, then try save or check")}`,
      `  ${span("sync", "git")}        ${note("status | log")}`,
      `  ${span("sync", "ls")}   ${span("sync", "pwd")}   ${span("sync", "clear")}`,
      note("Up and Down walk the history. Inside watch: q quit, s sync, p pause.")),
    clear: () => { scroll = []; paint(); },
    pwd: () => print("/home/you/code/api"),
    ls: () => print(`${span("sync", "api")}  ${span("sync", "config")}  ${span("sync", "docs")}  go.mod  README.md`),
    edit: ([what = ""]) => {
      const e = Object.hasOwn(edits, what) ? edits[what] : null;
      if (!e) return print("edit is only in this demo: edit, edit secret, edit broken");
      if (!st.dirty.some((f) => f.path === e.path)) st.dirty.push(e);
      print(`${e.say} ${note("(demo only)")}`, note("A running daemon commits what is safe after 5 seconds; here it waits for syncalibur save."));
    },
    git: ([a]) => {
      if (a === "log") {
        const out = [];
        let later = null;
        for (const [i, c] of st.commits.entries()) {
          const refs = (i ? [] : ["HEAD -> main"]).concat(i === st.ahead && !st.conflict && !st.undone.length ? ["origin/main"] : []);
          out.push(`${span("gold", c.h)} ${refs.length ? `(${refs.join(", ")}) ` : ""}${esc(c.m)}`);
          if (later) out.push(`${span("gold", later.h)} ${esc(later.m)}`);
          later = c.merged || null;
        }
        return print(note("(git log --oneline)"), ...out);
      }
      if (a === "status") {
        const behind = st.behind + st.undone.reduce((n, u) => n + u.commits.length - u.ahead, 0);
        const diff = [st.ahead ? `ahead ${st.ahead}` : "", behind ? `behind ${behind}` : ""].filter(Boolean).join(", ");
        return print(note("(git status --short --branch)"), `## main...origin/main${diff ? ` [${diff}]` : ""}`,
          ...(st.undone.length ? ["M  api/limit.go"] : []), ...st.dirty.map((f) => `${f.isNew ? "??" : " M"} ${f.path}`));
      }
      print(note("(of git, this demo knows status and log)"));
    },
    syncalibur: ([name = "help", ...rest]) => {
      if (name === "-h" || name === "--help") name = "help";
      if (name === "-v" || name === "--version" || name === "version") return print(`Syncalibur ${VERSION}`);
      if (Object.hasOwn(sub, name)) return sub[name](rest);
      if (elsewhere.includes(name)) return print(note(`('syncalibur ${name}' exists, but not in this demo)`));
      print(span("err", `✕ Unknown command '${name}'. Run 'syncalibur --help' for the list.`));
    },
  };
  const history = [];
  let hpos = 0;
  let byHand = true; // false: the demo typed it, or a button did
  function exec(line, byUser = true) {
    byHand = byUser;
    print(PS1 + esc(line));
    const words = (line.match(/"[^"]*"|'[^']*'|\S+/g) || []).map((w) => w.replace(/^(["'])(.*)\1$/, "$2"));
    if (!words.length) return;
    history.push(line); hpos = history.length;
    captureBuf = [];
    Object.hasOwn(cmds, words[0]) ? cmds[words[0]](words.slice(1)) : print(`bash: ${esc(words[0])}: command not found`);
    const captured = captureBuf;
    captureBuf = null;
    // Screen readers hear the answer, not the whole scrollback
    if (byUser) live.textContent = watching ? "Monitor open. q quits, s syncs, p pauses." : stripHTML(captured.join("\n"));
  }

  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); const v = input.value; input.value = ""; exec(v); }
    else if (e.key === "ArrowUp" && hpos > 0) { e.preventDefault(); input.value = history[--hpos]; }
    else if (e.key === "ArrowUp") e.preventDefault();
    else if (e.key === "ArrowDown") { e.preventDefault(); hpos = Math.min(history.length, hpos + 1); input.value = history[hpos] || ""; }
    else if (e.key === "l" && e.ctrlKey) { e.preventDefault(); cmds.clear(); }
  });
  plate.addEventListener("keydown", (e) => {
    if (!watching || e.target === input) return;
    const k = e.key.toLowerCase();
    // Leave the browser's own shortcuts alone, and Ctrl+C while something is selected
    const quit = k === "c" && e.ctrlKey && !getSelection().toString();
    if (!quit && (e.ctrlKey || e.metaKey || e.altKey || !["q", "s", "p"].includes(k))) return;
    e.preventDefault();
    key(quit ? "q" : k);
    if (!watching) input.focus({ preventScroll: true });
  });
  scroller.addEventListener("click", () => { if (!watching && !getSelection().toString()) input.focus({ preventScroll: true }); });

  // The same keys as buttons, for a screen without a keyboard
  keyBtns.forEach((b) => b.addEventListener("click", () => {
    typed = true;
    const hadFocus = document.activeElement === b;
    if (b.dataset.key === "watch") { input.value = ""; exec("syncalibur watch", true); }
    else key(b.dataset.key);
    // The pressed button may be hidden now
    if (hadFocus && b.hidden) plate.querySelector("[data-key]:not([hidden])").focus({ preventScroll: true });
  }));

  plate.querySelectorAll("[data-watch-dir]").forEach((b) => b.addEventListener("click", () => {
    st.twoWay = b.dataset.watchDir === "two";
    if (!st.twoWay) st.conflict = null;
    st.ahead = 0; st.paused = false; st.undone = [];
    plate.querySelectorAll("[data-watch-dir]").forEach((x) => x.setAttribute("aria-pressed", String(x === b)));
    live.textContent = st.twoWay ? "Two-way sync selected." : "One-way sync selected.";
    if (watching) startWatch(false); else paint();
  }));

  // Type the first command by itself, once, unless the visitor got there first
  let typed = reduced;
  input.addEventListener("focus", () => { if (!typed) { typed = true; input.value = ""; } });
  async function autoType() {
    const cmd = "syncalibur watch";
    for (const ch of cmd) {
      if (typed) return;
      input.value += ch;
      await new Promise((r) => setTimeout(r, 70));
    }
    await new Promise((r) => setTimeout(r, 300));
    if (!typed) { typed = true; input.value = ""; exec(cmd, false); }
  }

  plate.querySelector(".term-head").innerHTML = header();
  print(greeting());
  let started = false;
  new IntersectionObserver((entries) => {
    hidden = !entries[entries.length - 1].isIntersecting;
    if (!hidden && !started) { started = true; autoType(); }
  }, { threshold: 0.25 }).observe(plate);
}
