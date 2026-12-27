// Hero: a pencil-drawn sync web around the emblem. Gold pulses push out, blue pulses pull in; the cursor plucks the threads.
const hero = document.querySelector(".hero");
const canvas = hero && hero.querySelector(".hero-web");
if (canvas) {
  const ctx = canvas.getContext("2d");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const art = hero.querySelector(".hero-art img");
  const SPOKES = 14, RINGS = 9, LBL = 3; // machines sit on ring LBL
  const MACHINES = { 1: "laptop", 3: "github", 5: "vps", 8: "gitlab", 10: "ci runner", 12: "desktop" };
  let W, H, cx, cy, R, nodes, jitter, mouse = { x: -1e4, y: -1e4 }, pulses = [], flashes = {}, raf = 0, last = 0, spawnAt = 0;

  // Stable pencil wobble per segment so lines look drawn, not animated noise
  const rand = (() => { let s = 7; return () => ((s = (s * 16807) % 2147483647) / 2147483647); })();

  function layout() {
    const dpr = Math.min(devicePixelRatio || 1, 2);
    const r = canvas.getBoundingClientRect();
    W = r.width; H = r.height;
    canvas.width = W * dpr; canvas.height = H * dpr;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const a = art.getBoundingClientRect();
    cx = a.left - r.left + a.width / 2; cy = a.top - r.top + a.height / 2;
    R = Math.max(W, H) * 0.62;
    nodes = [];
    for (let i = 0; i < SPOKES; i++) {
      const ang = (i / SPOKES) * Math.PI * 2 + (rand() - 0.5) * 0.18;
      const ring = [];
      for (let k = 0; k < RINGS; k++) {
        const rad = (a.width * 0.52) * Math.pow(1.32, k) * (0.94 + rand() * 0.12);
        ring.push({ x: cx + Math.cos(ang) * rad, y: cy + Math.sin(ang) * rad });
      }
      ring.push({ x: cx + Math.cos(ang) * R, y: cy + Math.sin(ang) * R });
      nodes.push(ring);
    }
    jitter = Array.from({ length: SPOKES * (RINGS + 1) * 2 }, () => [(rand() - 0.5) * 2.4, (rand() - 0.5) * 2.4]);
  }

  // Nodes near the cursor lean toward it, like a plucked thread
  function pos(i, k) {
    const n = nodes[i][k];
    const dx = mouse.x - n.x, dy = mouse.y - n.y, d2 = dx * dx + dy * dy;
    const pull = Math.exp(-d2 / 14000) * 0.18;
    return { x: n.x + dx * pull, y: n.y + dy * pull, near: Math.exp(-d2 / 30000) };
  }

  function stroke(a, b, alpha, j, width) {
    for (let pass = 0; pass < 2; pass++) {
      const o = jitter[(j + pass) % jitter.length];
      ctx.globalAlpha = alpha * (pass ? 0.45 : 1);
      ctx.lineWidth = width * (pass ? 0.6 : 1);
      ctx.beginPath();
      ctx.moveTo(a.x + o[0] * pass, a.y + o[1] * pass);
      const mx = (a.x + b.x) / 2 + o[0], my = (a.y + b.y) / 2 + o[1];
      ctx.quadraticCurveTo(mx, my, b.x - o[1] * pass, b.y - o[0] * pass);
      ctx.stroke();
    }
  }

  function draw(t) {
    ctx.clearRect(0, 0, W, H);
    ctx.strokeStyle = "#ece6db";
    let j = 0;
    for (let i = 0; i < SPOKES; i++) {
      for (let k = 0; k < RINGS; k++) {
        const a = pos(i, k), b = pos(i, k + 1);
        const f = flashes[`s${i}`] ? Math.max(0, 1 - (t - flashes[`s${i}`]) / 700) : 0;
        stroke(a, b, 0.17 + a.near * 0.4 + f * 0.35, j++, 0.8);
        const c = pos((i + 1) % SPOKES, k);
        const g = flashes[`r${k}`] ? Math.max(0, 1 - (t - flashes[`r${k}`]) / 900) : 0;
        stroke(a, c, 0.12 + Math.max(a.near, c.near) * 0.4 + g * 0.3, j++, 0.7);
      }
    }
    // Machine labels sit on ring LBL of their spoke
    ctx.globalAlpha = 1;
    ctx.font = "11px 'JetBrains Mono', monospace";
    for (const [i, name] of Object.entries(MACHINES)) {
      const p = pos(+i, LBL);
      const f = flashes[`m${i}`] ? Math.max(0, 1 - (t - flashes[`m${i}`]) / 1200) : 0;
      ctx.fillStyle = f > 0 ? `rgba(242,194,58,${0.45 + f * 0.55})` : "rgba(179,173,163,0.45)";
      ctx.beginPath(); ctx.arc(p.x, p.y, 2.5 + f * 2, 0, Math.PI * 2); ctx.fill();
      ctx.fillText(name, p.x + 8, p.y - 6);
    }
    // Pulses travel along a spoke between the emblem and a machine
    for (const p of pulses) {
      const u = Math.min(1, (t - p.t0) / p.dur);
      const s = p.out ? u : 1 - u;
      const f = s * LBL, k = Math.min(LBL - 1, Math.floor(f)), w = f - k;
      const a = pos(p.i, k), b = pos(p.i, k + 1);
      const x = a.x + (b.x - a.x) * w, y = a.y + (b.y - a.y) * w;
      const col = p.out ? "242,194,58" : "74,163,236";
      const glow = ctx.createRadialGradient(x, y, 0, x, y, 14);
      glow.addColorStop(0, `rgba(${col},0.9)`); glow.addColorStop(1, `rgba(${col},0)`);
      ctx.globalAlpha = 1; ctx.fillStyle = glow;
      ctx.beginPath(); ctx.arc(x, y, 14, 0, Math.PI * 2); ctx.fill();
      ctx.fillStyle = `rgb(${col})`;
      ctx.beginPath(); ctx.arc(x, y, 2.2, 0, Math.PI * 2); ctx.fill();
      flashes[`s${p.i}`] = t - 500;
      if (u >= 1 && !p.done) {
        p.done = true;
        if (p.out) flashes[`m${p.i}`] = t; else flashes.r0 = t, flashes.r1 = t + 120, flashes.r2 = t + 240;
      }
    }
    pulses = pulses.filter((p) => !p.done);
    ctx.globalAlpha = 1;
  }

  function frame(t) {
    raf = requestAnimationFrame(frame);
    if (t - last < 30) return;
    last = t;
    if (t > spawnAt) {
      const keys = Object.keys(MACHINES);
      pulses.push({ i: +keys[Math.floor(Math.random() * keys.length)], out: Math.random() < 0.6, t0: t, dur: 1700 + Math.random() * 900 });
      spawnAt = t + 700 + Math.random() * 900;
    }
    draw(t);
  }

  layout();
  draw(0);
  addEventListener("resize", () => { layout(); draw(performance.now()); });
  art.addEventListener("load", () => { layout(); draw(performance.now()); });
  if (!reduced) {
    hero.addEventListener("pointermove", (e) => { const r = canvas.getBoundingClientRect(); mouse = { x: e.clientX - r.left, y: e.clientY - r.top }; });
    hero.addEventListener("pointerleave", () => { mouse = { x: -1e4, y: -1e4 }; });
    new IntersectionObserver((en) => {
      cancelAnimationFrame(raf);
      if (en[en.length - 1].isIntersecting) raf = requestAnimationFrame(frame);
    }).observe(hero);
  }
}
