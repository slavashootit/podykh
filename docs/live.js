/* Podykh on its own page. The heat is a toy (it comes from scrolling); the fan curve is the app's own, same as in demo.js. */
(() => {
  const en = document.documentElement.lang === "en";
  const T = en
    ? { a: "Podykh on this page", rpm: "rpm", off: "fans stopped", idle: "Scroll faster and the page heats up", warm: "Podykh speeds the fans up smoothly", hot: "Hot. Stop scrolling and it cools down", sys: "macOS: silent for a while, then a jump", smooth: "Smooth", system: "System", mode: "Mode" }
    : { a: "Подих на цій сторінці", rpm: "об/хв", off: "вентилятор стоїть", idle: "Гортай швидше, і сторінка нагріється", warm: "Подих розганяє вентилятор плавно", hot: "Гаряче. Зупинись, і сторінка охолоне", sys: "macOS: довго тихо, а потім ривок", smooth: "Плавно", system: "Система", mode: "Режим" };
  const FAN_MIN = 2317, FAN_MAX = 7826, PTS = [[62, 0], [68, .10], [74, .33], [80, .58], [86, .82], [90, 1]];
  const curve = t => { if (t <= 62) return 0; for (let i = 1; i < PTS.length; i++) if (t <= PTS[i][0]) { const [a, f] = PTS[i - 1], [b, g] = PTS[i]; return FAN_MIN + (FAN_MAX - FAN_MIN) * (f + (g - f) * (t - a) / (b - a)); } return FAN_MAX; };
  const stairs = t => t < 66 ? 0 : t < 70 ? FAN_MIN : t < 74 ? 3600 : t < 78 ? 4700 : t < 84 ? 6000 : t < 90 ? 7000 : FAN_MAX;
  const STOPS = [[54, [255, 255, 255]], [62, [255, 212, 64]], [74, [255, 140, 46]], [88, [255, 97, 90]]];
  const color = t => { if (t <= 54) return "#fff"; for (let i = 1; i < 4; i++) if (t <= STOPS[i][0]) { const [a, c] = STOPS[i - 1], [b, d] = STOPS[i], f = (t - a) / (b - a); return `rgb(${c.map((v, k) => Math.round(v + (d[k] - v) * f)).join(",")})`; } return "rgb(255,97,90)"; };
  const root = document.documentElement, calm = matchMedia("(prefers-reduced-motion: reduce)"), blade = '<path class="bl" d="M50 50C43 35 45 16 60 13C73 12 73 30 50 50z"/>';
  const box = document.createElement("aside"); box.className = "pl"; box.setAttribute("aria-label", T.a);
  box.innerHTML = `<svg class="pl-fan" viewBox="0 0 100 100" aria-hidden="true"><circle class="rim" cx="50" cy="50" r="42"/><g>${[0, 1, 2, 3, 4, 5, 6].map(i => `<g transform="rotate(${i * 360 / 7} 50 50)">${blade}</g>`).join("")}</g><circle cx="50" cy="50" r="9" fill="#e9edf2"/><circle class="heat" cx="50" cy="50" r="47" pathLength="100" stroke-dasharray="0 100" transform="rotate(-90 50 50)"/></svg><div class="pl-num"><b>38°</b><span>${T.off}</span></div><p>${T.idle}</p><div class="pl-seg" role="radiogroup" aria-label="${T.mode}"><button type="button" role="radio" aria-checked="false" data-m="system">${T.system}</button><button type="button" role="radio" aria-checked="true" data-m="smooth">${T.smooth}</button></div>`;
  const glow = document.createElement("div"); glow.className = "pl-glow"; const cv = document.createElement("canvas"); cv.className = "pl-wind"; cv.setAttribute("aria-hidden", "true");
  document.body.append(cv, glow, box);
  const spin = box.querySelector("svg g"), heat = box.querySelector(".heat"), num = box.querySelector("b"), rp = box.querySelector(".pl-num span"), line = box.querySelector("p"), g = cv.getContext("2d");
  let temp = 38, energy = 0, rpm = 0, ang = 0, mode = "smooth", y = scrollY, last = 0, raf = 0, shown = "", drawn = false;
  const puffs = Array.from({ length: 26 }, () => ({ x: Math.random(), y: Math.random(), l: .5 + Math.random(), v: .6 + Math.random() * .8, p: Math.random() * 6 }));
  const size = () => { const k = Math.min(2, devicePixelRatio || 1); cv.width = innerWidth * k; cv.height = innerHeight * k; g.setTransform(k, 0, 0, k, 0, 0); };
  size(); addEventListener("resize", size);
  const wake = () => { if (!raf && !document.hidden) { last = performance.now(); raf = requestAnimationFrame(tick); } };
  addEventListener("scroll", () => { energy = Math.min(1.25, energy + Math.min(900, Math.abs(scrollY - y)) / 5200); y = scrollY; wake(); }, { passive: true });
  function tick(now) {
    const dt = Math.min(.05, (now - last) / 1000), s = now / 1000; last = now;
    energy = Math.max(0, energy - dt * .16); temp += (38 + Math.min(1, energy) * 57 - temp) * Math.min(1, dt * 2.2);
    const want = mode === "smooth" ? curve(temp) : stairs(temp);
    rpm = mode === "smooth" ? rpm + Math.max(-2600 * dt, Math.min(2600 * dt, want - rpm)) : want; if (want === 0 && rpm < 900) rpm = 0;
    ang = (ang + rpm * dt * .16) % 360;
    const w = rpm / FAN_MAX, t = Math.round(temp), show = r10(rpm);
    box.style.setProperty("--t", color(temp)); heat.setAttribute("stroke-dasharray", `${Math.max(0, (temp - 30) / 65 * 100).toFixed(1)} 100`); num.textContent = t + "°"; rp.textContent = show ? `${String(show).replace(/\B(?=(\d{3})+(?!\d))/g, "\u202f")} ${T.rpm}` : T.off;
    const text = mode === "system" ? T.sys : temp > 80 ? T.hot : temp > 60 ? T.warm : T.idle; if (text !== shown) line.textContent = shown = text;
    glow.style.opacity = Math.max(0, (temp - 62) / 33 * .8).toFixed(3);
    if (!calm.matches) {
      spin.setAttribute("transform", `rotate(${ang.toFixed(1)} 50 50)`);
      root.classList.toggle("pl-blow", w > 0);
      root.style.setProperty("--sw", (Math.sin(s * 4.1) * 1.1 * w - .7 * w).toFixed(3) + "deg"); root.style.setProperty("--sw2", (Math.sin(s * 3.3 + 1) * 1.3 * w - .5 * w).toFixed(3) + "deg"); root.style.setProperty("--sk", (w * 1.6 + Math.sin(s * 5.2) * .8 * w).toFixed(3) + "deg");
      if (w > 0 || drawn) {
        g.clearRect(0, 0, innerWidth, innerHeight); drawn = w > 0; g.lineCap = "round"; g.lineWidth = 2;
        if (w > 0) for (const p of puffs) {
          p.x -= dt * p.v * (.15 + w * .9); if (p.x < -.3) { p.x = 1.1; p.y = Math.random(); }
          const X = p.x * innerWidth, Y = p.y * innerHeight + Math.sin(s * 1.6 + p.p) * 9, L = 60 + p.l * 170 * w, q = g.createLinearGradient(X, 0, X + L, 0);
          q.addColorStop(0, "rgba(95,190,215,0)"); q.addColorStop(.4, `rgba(95,190,215,${(.42 * w).toFixed(2)})`); q.addColorStop(1, "rgba(95,190,215,0)"); g.strokeStyle = q;
          g.beginPath(); g.moveTo(X, Y); g.bezierCurveTo(X + L * .3, Y - 9, X + L * .6, Y + 9, X + L, Y); g.stroke();
        }
      }
    }
    raf = (temp > 38.2 || rpm > 0 || energy > 0 || drawn) && !document.hidden ? requestAnimationFrame(tick) : 0;
  }
  const r10 = v => v < 100 ? 0 : Math.round(v / 10) * 10;
  box.querySelector(".pl-seg").addEventListener("click", e => { const b = e.target.closest("button"); if (!b) return; mode = b.dataset.m; box.querySelectorAll(".pl-seg button").forEach(x => x.setAttribute("aria-checked", String(x === b))); wake(); });
  document.addEventListener("visibilitychange", wake); wake();
})();
