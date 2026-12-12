// Podykh demo: the same curve, levels, widget colours and wind icon as in the app (App.swift / Shared.swift),
// driven by a "load" slider instead of a real chip. Language comes from <html lang>.
(() => {
  const L = document.documentElement.lang === "en" ? "en" : "uk";
  const T = {
    uk: {
      levels: ["Найтихіше", "Тихіше", "Звичайно", "Холодніше", "Ще холодніше", "Сильний обдув", "Дуже сильний", "На повну"],
      from: "від", rpm: "об/хв",
      head: { smooth: "Плавно: веду вентилятори", idle: "Плавно: спокій — вентилятори веде система", max: "Дуже гаряче — вентилятори на максимум", sys: "Система керує сама" },
      ex: {
        smooth: (t, r, l) => `Чип <b>${t} °C</b>. Подих веде вентилятори плавно: <b>${r}</b> об/хв, і оберти змінюються без східців.`,
        idle: t => `Чип <b>${t} °C</b>, холодніше за 62 °C. Вентиляторам нема чого крутитись, їх веде система, і вони стоять.`,
        sys: (t, r) => `Режим «Система»: macOS міняє оберти східцями (схематично, за моїми вимірами на M4 Pro). Тепер <b>${r}</b> об/хв. Переключи на «Плавно» й порівняй.`
      }
    },
    en: {
      levels: ["Quietest", "Quieter", "Normal", "Cooler", "Even cooler", "Strong blow", "Very strong", "Full speed"],
      from: "from", rpm: "rpm",
      head: { smooth: "Smooth: driving the fans", idle: "Smooth: calm — macOS runs the fans", max: "Very hot — fans at maximum", sys: "macOS is in control" },
      ex: {
        smooth: (t, r) => `Chip <b>${t} °C</b>. Podykh drives the fans smoothly: <b>${r}</b> rpm, changing without steps.`,
        idle: t => `Chip <b>${t} °C</b>, below 62 °C. Nothing for the fans to do: macOS runs them and they stand still.`,
        sys: (t, r) => `“System” mode: macOS changes speed in steps (schematic, from my measurements on an M4 Pro). Now <b>${r}</b> rpm. Switch to “Smooth” and compare.`
      }
    }
  }[L];

  // --- the app's numbers ---
  const FAN_MIN = 2317, FAN_MAX = 7826;
  const PTS = [[62, 0], [68, 0.10], [74, 0.33], [80, 0.58], [86, 0.82], [90, 1]];
  const BIAS_STEP = 4, FLOORS = [0.35, 0.65, 1], MAX_BIAS = 5;
  const boostFloor = b => (b > 2 ? FLOORS[Math.min(b, MAX_BIAS) - 3] : 0);
  function shifted(t, b) {
    const x = t + Math.max(-2, Math.min(2, b)) * BIAS_STEP;
    if (x <= PTS[0][0]) return PTS[0][1];
    for (let i = 1; i < PTS.length; i++) {
      if (x <= PTS[i][0]) { const [t0, f0] = PTS[i - 1], [t1, f1] = PTS[i]; return f0 + (f1 - f0) * (x - t0) / (t1 - t0); }
    }
    return 1;
  }
  const fraction = (t, b) => Math.max(boostFloor(b), shifted(t, b));
  // macOS-like staircase (schematic)
  const sysRpm = t => (t < 66 ? 0 : t < 70 ? FAN_MIN : t < 74 ? 3600 : t < 78 ? 4700 : t < 84 ? 6000 : t < 90 ? 7000 : FAN_MAX);

  // --- menu bar widget (BarLook in App.swift, dark bar) ---
  const STOPS = [[54, [255, 255, 255]], [62, [255, 212, 64]], [74, [255, 140, 46]], [88, [255, 77, 71]]];
  function tempColor(t) {
    if (t < 54) return null;
    for (let i = 1; i < STOPS.length; i++) {
      if (t <= STOPS[i][0]) {
        const [t0, a] = STOPS[i - 1], [t1, b] = STOPS[i], f = (t - t0) / (t1 - t0);
        return `rgb(${a.map((v, k) => Math.round(v + (b[k] - v) * f)).join(",")})`;
      }
    }
    return `rgb(${STOPS[3][1].join(",")})`;
  }
  const fanLevel = rpm => (rpm < 300 ? 0 : (r => (r < 0.34 ? 1 : r < 0.67 ? 2 : 3))((rpm - FAN_MIN) / (FAN_MAX - FAN_MIN)));
  const windSvg = level => `<svg viewBox="0 0 18 18" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
    <path opacity="${level >= 3 ? 1 : 0.3}" d="M2.5 5.4H10.2A2 2 0 1 0 8.32 2.72"/>
    <path opacity="${level >= 2 ? 1 : 0.3}" d="M1.5 9.2H13.6A2 2 0 1 0 11.72 6.52"/>
    <path opacity="${level >= 1 ? 1 : 0.3}" d="M3.5 13H10.2A2 2 0 1 1 8.32 15.68"/></svg>`;
  const fanSvg = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
    <circle cx="12" cy="12" r="1.6"/>
    <path d="M12 10.4C12 6.5 13.4 3.5 16 3.5c1.6 0 2.3 1.3 1.7 2.6-.8 1.7-3 3.2-5.7 4.3"/>
    <path d="M13.5 13c3.4 2 4.6 5 3.4 7.3-.8 1.4-2.3 1.4-3.3.3-1.3-1.4-1.7-3.9-1.6-7.1"/>
    <path d="M10.2 13.1c-3.9.7-7 .1-7.7-2.5-.4-1.6.8-2.5 2.2-2.3 1.9.2 3.9 1.9 5.9 4.3"/></svg>`;

  // --- static legends ---
  const barDemo = document.getElementById("bar-demo");
  if (barDemo) barDemo.innerHTML = [45, 56, 62, 68, 74, 81, 88, 95].map(t => `<span style="color:${tempColor(t) || "#fff"}">${t}°</span>`).join("");
  const iconsDemo = document.getElementById("icons-demo");
  if (iconsDemo) {
    const caps = L === "uk" ? ["стоять", "слабко", "середньо", "сильно"] : ["stopped", "low", "medium", "high"];
    iconsDemo.innerHTML = caps.map((c, i) => `<div>${windSvg(i)}<small>${c}</small></div>`).join("");
  }

  // --- the live demo ---
  const $ = id => document.getElementById(id);
  if (!$("load")) return;
  const N = 120;
  const st = { target: +$("load").value, temp: +$("load").value, rpm: 0, mode: "smooth", bias: +$("bias").value, temps: Array(N).fill(+$("load").value), rpms: Array(N).fill(0) };

  function targetRpm() {
    if (st.mode === "system") return sysRpm(st.temp);
    const f = fraction(st.temp, st.bias);
    return f > 0 ? FAN_MIN + f * (FAN_MAX - FAN_MIN) : 0;
  }
  const r10 = v => (v < 100 ? 0 : Math.round(v / 10) * 10);
  const fmt = n => String(n).replace(/\B(?=(\d{3})+(?!\d))/g, " ");

  function step() {
    st.temp += (st.target - st.temp) * 0.35;
    if (Math.abs(st.target - st.temp) < 0.05) st.temp = st.target;
    const tg = targetRpm();
    if (tg === 0) { st.rpm = Math.max(0, st.rpm - 700); if (st.rpm < FAN_MIN * 0.9) st.rpm = 0; }
    else if (st.rpm < FAN_MIN * 0.9) st.rpm = FAN_MIN;
    else st.rpm += Math.max(-700, Math.min(450, tg - st.rpm));
    st.temps.push(st.temp); st.temps.shift(); st.rpms.push(st.rpm); st.rpms.shift();
    render();
  }

  function render() {
    const t = Math.round(st.temp), smooth = st.mode === "smooth";
    $("temp-out").textContent = Math.round(st.target) + " °C";
    $("chip").textContent = t + " °C";
    const r1 = r10(st.rpm), r2 = r10(Math.min(FAN_MAX, st.rpm * 1.06));
    $("fans").textContent = `${r1} · ${r2}`;
    // widget in the menu bar
    $("w-icon").innerHTML = smooth ? windSvg(fanLevel(st.rpm)) : fanSvg;
    const dg = $("w-digits"); dg.textContent = t + "°"; dg.style.color = tempColor(st.temp) || "";
    // headline + explanation
    const maxed = smooth && st.temp >= 90;
    const idle = smooth && fraction(st.temp, st.bias) === 0;
    $("head").textContent = !smooth ? T.head.sys : maxed ? T.head.max : idle ? T.head.idle : T.head.smooth;
    $("explain").innerHTML = !smooth ? T.ex.sys(t, fmt(r1)) : idle ? T.ex.idle(t) : T.ex.smooth(t, fmt(r1));
    // level label under the slider
    const fl = boostFloor(st.bias);
    const name = T.levels[st.bias + 2];
    $("lvl").textContent = fl > 0 ? `${name}: ${fl < 1 ? T.from + " " : ""}${Math.round((FAN_MIN + fl * (FAN_MAX - FAN_MIN)) / 10) * 10}` : name;
    // chart
    const W = 268, H = 48;
    const x = i => (W * i / (N - 1)).toFixed(1);
    const ty = v => (H * (1 - (Math.min(115, Math.max(45, v)) - 45) / 70)).toFixed(1);
    const ry = v => (H * (1 - Math.min(1, Math.max(0, v / FAN_MAX)))).toFixed(1);
    $("c-temp").setAttribute("points", st.temps.map((v, i) => `${x(i)},${ty(v)}`).join(" "));
    $("c-rpm").setAttribute("points", st.rpms.map((v, i) => `${x(i)},${ry(v)}`).join(" "));
  }

  $("load").addEventListener("input", e => { st.target = +e.target.value; document.querySelectorAll(".pre").forEach(b => b.setAttribute("aria-pressed", String(+b.dataset.t === st.target))); step(); });
  $("bias").addEventListener("input", e => { st.bias = +e.target.value; render(); });
  document.querySelectorAll(".pre").forEach(b => b.addEventListener("click", () => {
    st.target = +b.dataset.t; $("load").value = st.target;
    document.querySelectorAll(".pre").forEach(x => x.setAttribute("aria-pressed", String(x === b)));
    render();
  }));
  document.querySelectorAll(".seg button").forEach(b => b.addEventListener("click", () => {
    st.mode = b.dataset.m;
    document.querySelectorAll(".seg button").forEach(x => x.setAttribute("aria-checked", String(x === b)));
    $("bias").disabled = st.mode !== "smooth";
    render();
  }));
  render();
  setInterval(step, 1000);
})();
