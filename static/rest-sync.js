// The last desired state replaces earlier offline controls. Never replay a series
// to schedule a notification. Only an unexpired deadline may be reconciled.
(() => {
    const panel = document.getElementById("rest-timer");
    const toggle = document.getElementById("rest-notify");
    if (!panel || !crypto.randomUUID) return;
    const owner = panel.dataset.user;
    const key = "gym:notify:" + owner;
    const notice = document.getElementById("rest-notice");
    const show = text => {
        notice.hidden = !text;
        notice.textContent = text;
    };
    function read(k = key) {
        try { return JSON.parse(localStorage.getItem(k)) || {}; }
        catch { return {}; }
    }
    function write(value) {
        try { localStorage.setItem(key, JSON.stringify(value)); }
        catch { show("Předvolby nelze uložit."); return false; }
        if (toggle) toggle.checked = !!value.enabled;
        return true;
    }

    let csrf, loading, lastRevision = 0, serverOffset = 0;
    function token() {
        if (!loading) loading = fetch("/api/push/csrf", {
            method: "POST", redirect: "error", cache: "no-store",
            headers: { "X-Gym-Push": "1" }
        }).then(async response => {
            if (!response.ok) throw new Error();
            const data = await response.json();
            csrf = data.token;
            if (Number.isFinite(data.server_ms)) serverOffset = data.server_ms - Date.now();
            return csrf;
        }).finally(() => { loading = null; });
        return loading;
    }
    const headers = () => ({ "X-Gym-Push": "1", "X-CSRF-Token": csrf,
        "Content-Type": "application/json" });
    async function post(action, body) {
        if (!csrf) await token();
        const response = await fetch("/api/timer/" + action, {
            method: "POST", redirect: "error", cache: "no-store", keepalive: true,
            headers: headers(), body: JSON.stringify(body)
        });
        if (!response.ok) {
            if (response.status === 403) csrf = null;
            throw new Error(String(response.status));
        }
        return response.json();
    }
    function command(action, end, id = crypto.randomUUID()) {
        const previous = read();
        // Keep order even under rapid taps, a clock correction or page reload.
        lastRevision = Math.max(Date.now(), lastRevision + 1, (previous.revision || 0) + 1);
        return { binding: previous.binding, enabled: action !== "disable", action, end,
            revision: lastRevision, command: id, pending: true };
    }
    function current(plan) {
        const latest = read();
        return latest.binding === plan.binding && latest.command === plan.command;
    }
    function confirm(plan, result) {
        if (!current(plan) || result.command !== plan.command) return;
        const oldEnd = plan.end;
        const active = result.status === "pending" || result.status === "queued";
        if (active) plan.end = result.end - serverOffset;
        plan.pending = false;
        write(plan);
        if (active && plan.end !== oldEnd) {
            document.dispatchEvent(new CustomEvent("gym:rest-confirmed", {
                detail: { oldEnd, end: plan.end }
            }));
        }
        show(active ? "Upozornění naplánováno." :
            result.status === "failed" ? "Upozornění se nepodařilo odeslat." : "");
    }
    function unavailable(plan, error) {
        if (!current(plan)) return;
        if (["403", "404", "409"].includes(error.message)) {
            write({});
            show("Ověř přihlášení a znovu zapni upozornění. Předchozí pauza může upozornit.");
        } else {
            show("Změna upozornění nepotvrzena. Zkus se znovu připojit.");
        }
    }
    async function sync(plan) {
        if (!plan.pending || !current(plan)) return;
        show(plan.end ? "Upozornění zatím nepotvrzeno." : "Zrušení zatím nepotvrzeno.");
        if (!navigator.onLine) return;
        try {
            if (!csrf) await token();
            if (!current(plan)) return;
            if (plan.end && plan.end <= Date.now() &&
                !(plan.action === "adjust" && Date.now() - plan.end < 1000)) {
                change("stop", 0);
                return;
            }
            const result = await post(plan.action, { ...plan,
                end: plan.end ? plan.end + serverOffset : 0,
                remaining_ms: Math.min(3600000, Math.max(0, plan.end - Date.now())) });
            confirm(plan, result);
        } catch (error) {
            unavailable(plan, error);
        }
    }
    function change(action, end) {
        if (!read().enabled) return;
        const plan = command(action, end);
        if (write(plan)) void sync(plan);
    }
    window.gymRest = {
        change,
        prepare(data, requestHeaders) {
            const id = crypto.randomUUID();
            data.set("gym_command", id);
            data.set("gym_owner", owner);
            const local = read("gym:rest:" + owner);
            if (!read().enabled || local.auto === false || data.get("exercise") === "Běh na pásu") return;
            const plan = command("start", 0, id);
            if (csrf) {
                requestHeaders["X-CSRF-Token"] = csrf;
                requestHeaders["X-Gym-Push"] = "1";
                data.set("gym_rest", JSON.stringify({ ...plan, remaining_ms: (local.seconds || 120) * 1000 }));
            }
            return plan;
        },
        saved(detail, seconds) {
            const plan = detail?.plan;
            if (!plan) return;
            const latest = read();
            if (!latest.enabled || latest.binding !== plan.binding || latest.revision >= plan.revision) return false;
            plan.end = Date.now() + seconds * 1000;
            if (!write(plan)) return;
            if (detail.timer) confirm(plan, detail.timer);
            else if (detail.queued) show("Offline. Upozornění zatím nepotvrzeno.");
            else void sync(plan);
            return { end: plan.end };
        }
    };
    if (!toggle) return;
    document.addEventListener("gym:unsubscribed", () => { write({}); show(""); });
    navigator.serviceWorker?.addEventListener("message", event => {
        if (event.data?.type === "GYM_LOGOUT" && event.data.userId === owner) {
            write({});
            const local = read("gym:rest:" + owner);
            local.end = 0;
            localStorage.setItem("gym:rest:" + owner, JSON.stringify(local));
        }
    });
    toggle.onchange = async () => {
        if (!toggle.checked) { change("disable", 0); return; }
        toggle.disabled = true;
        try {
            if (!navigator.onLine || !navigator.serviceWorker || Notification.permission !== "granted") {
                throw new Error();
            }
            const registration = await navigator.serviceWorker.getRegistration();
            const sub = await registration?.pushManager.getSubscription();
            if (!sub) throw new Error();
            const { binding } = await post("enable", sub);
            if (write({ enabled: true, binding, revision: 0 })) {
                show("Upozornění zapnuta od příští pauzy.");
            }
        } catch {
            toggle.checked = false;
            show("Připoj se a nejdřív zvol Povolit oznámení.");
        } finally { toggle.disabled = false; }
    };
    let checking = false;
    async function restore() {
        const latest = read();
        toggle.checked = !!latest.enabled;
        if (latest.pending) return sync(latest);
        if (!latest.enabled || !navigator.onLine || checking) return;
        checking = true;
        try {
            if (!csrf) await token();
            if (latest.end && latest.end > Date.now() - 15000 && current(latest)) {
                const result = await post("status", { binding: latest.binding });
                if (current(latest) && result.command === latest.command) confirm(latest, result);
            }
        } catch (error) {
            unavailable(latest, error);
        } finally { checking = false; }
    }
    window.addEventListener("online", restore);
    window.addEventListener("pageshow", restore);
    window.addEventListener("storage", event => {
        if (event.key === key) toggle.checked = !!read().enabled;
    });
    document.addEventListener("visibilitychange", () => {
        if (!document.hidden) restore();
    });
    restore();
})();
