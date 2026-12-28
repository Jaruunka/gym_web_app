(() => {
    const panel = document.getElementById("rest-timer");
    const form = document.getElementById("workout-form");
    const anchor = form || document.querySelector("h1");
    if (!anchor) return;
    anchor.before(panel);

    const key = "gym:rest:" + panel.dataset.user;
    const options = panel.querySelector("#rest-options");
    const toggle = panel.querySelector("[aria-controls]");
    const duration = panel.querySelector("input[type=number]");
    const auto = panel.querySelector("input[type=checkbox]");
    const clock = panel.querySelector("[role=timer]");
    const label = panel.querySelector("strong");
    const warning = panel.querySelector("small");
    const action = name => panel.querySelector('[data-action="' + name + '"]');
    let state = { seconds: 120, auto: true, end: 0 };
    let tick;

    function render() {
        clearTimeout(tick);
        const left = state.end - Date.now();
        const running = left > 0;
        const finished = state.end > 0 && !running;
        panel.hidden = !form && !state.end;
        const seconds = state.end ? Math.max(0, Math.ceil(left / 1000)) : state.seconds;
        const pad = n => String(n).padStart(2, "0");
        clock.textContent = pad(Math.floor(seconds / 60)) + ":" + pad(seconds % 60);
        const title = finished ? "Pauza skončila" : running ? "Zbývá" : "Pauza";
        if (label.textContent !== title) label.textContent = title;
        panel.classList.toggle("finished", finished);
        action("minus").disabled = action("plus").disabled = !running;
        action("stop").disabled = !state.end;
        const stopText = finished ? "Zavřít" : "Zastavit";
        const restartText = state.end ? "Restart" : "Spustit";
        if (action("stop").textContent !== stopText) action("stop").textContent = stopText;
        if (action("restart").textContent !== restartText) action("restart").textContent = restartText;
        if (running) tick = setTimeout(render, (left - 1) % 1000 + 1);
    }

    function save() {
        try {
            localStorage.setItem(key, JSON.stringify(state));
        } catch {
            warning.hidden = false;
        }
        render();
    }

    function restore() {
        try {
            const saved = JSON.parse(localStorage.getItem(key));
            if (saved && Number.isInteger(saved.seconds) && saved.seconds >= 1 &&
                saved.seconds <= 3600 && Number.isSafeInteger(saved.end)) {
                state = saved;
            }
        } catch {
            warning.hidden = false;
        }
        // Při pozdějším otevření aplikace už nezobrazuj konec dávné pauzy.
        if (state.end && Date.now() - state.end > 5 * 60 * 1000) state.end = 0;
        duration.value = state.seconds;
        auto.checked = state.auto;
        render();
    }

    function restart(saved) {
        state.end = saved?.end ?? Date.now() + state.seconds * 1000;
        save();
        if (!saved) window.gymRest?.change("start", state.end);
    }

    function adjust(delta) {
        const now = Date.now();
        if (state.end <= now) return;
        state.end = Math.max(now, Math.min(now + 3600000, state.end + delta));
        save();
        window.gymRest?.change("adjust", state.end);
    }

    action("minus").onclick = () => adjust(-15000);
    action("plus").onclick = () => adjust(15000);
    action("restart").onclick = () => restart();
    action("stop").onclick = () => {
        state.end = 0;
        save();
        window.gymRest?.change("stop", 0);
    };
    toggle.onclick = () => {
        options.hidden = !options.hidden;
        toggle.setAttribute("aria-expanded", String(!options.hidden));
    };
    duration.onchange = () => {
        if (!duration.reportValidity()) {
            duration.value = state.seconds;
            return;
        }
        state.seconds = duration.valueAsNumber;
        save();
    };
    auto.onchange = () => {
        state.auto = auto.checked;
        save();
    };
    document.addEventListener("gym:set-saved", event => {
        if (!state.auto) return;
        const saved = window.gymRest?.saved(event.detail, state.seconds);
        if (saved !== false) restart(saved);
    });
    document.addEventListener("gym:rest-confirmed", event => {
        if (state.end === event.detail.oldEnd) {
            state.end = event.detail.end;
            save();
        }
    });
    window.addEventListener("storage", event => {
        if (event.key === key) restore();
    });
    window.addEventListener("pageshow", restore);
    document.addEventListener("visibilitychange", () => {
        if (!document.hidden) restore();
    });
    restore();
})();
