(() => {
    const container = document.querySelector("#rest-timer .rest-push");
    if (!container) return;
    const key = container.dataset.key;
    const enable = container.querySelector("#push-enable");
    const test = container.querySelector("#push-test");
    const remove = container.querySelector("#push-remove");
    const status = container.querySelector("#push-status");
    const say = message => { status.textContent = message; };
    const iphone = /iPhone|iPad|iPod/.test(navigator.userAgent);
    if (iphone && !navigator.standalone && !matchMedia("(display-mode: standalone)").matches) {
        return say("V Safari přidej aplikaci na plochu a otevři ji přes její ikonu.");
    }
    if (!window.isSecureContext || !("Notification" in window) ||
        !("PushManager" in window) || !("serviceWorker" in navigator)) {
        return say("Oznámení vyžadují podporovaný prohlížeč a HTTPS.");
    }
    if (!key) return;

    let registration, busy = false;
    function refresh() {
        if (busy) return;
        const denied = Notification.permission === "denied";
        enable.disabled = !registration || !navigator.onLine || denied;
        test.disabled = enable.disabled || Notification.permission !== "granted";
        if (remove) {
            remove.hidden = Notification.permission !== "granted";
            remove.disabled = enable.disabled;
        }
        if (!navigator.onLine) say("Pro oznámení je potřeba internet.");
        else if (denied) say("Oznámení jsou zablokovaná. Povol je v nastavení zařízení.");
        else if (!registration) say("Čekám na aktivaci aplikace…");
        else if (test.disabled) say("Zatím lze poslat jen ruční test.");
        else say("Po stisknutí testu zamkni telefon. Zprávu odešleme za 10 sekund.");
    }

    async function send(isTest, removing = false) {
        busy = true;
        enable.disabled = test.disabled = true;
        if (remove) remove.disabled = true;
        let message;
        try {
            // iOS requires the permission prompt directly inside the tap handler.
            if (Notification.permission !== "granted" &&
                await Notification.requestPermission() !== "granted") return;
            const subscription = removing ? await registration.pushManager.getSubscription()
                : await registration.pushManager.subscribe({
                userVisibleOnly: true, applicationServerKey: key
            });
            if (!subscription) throw new Error();
            const csrf = await fetch("/api/push/csrf", {
                method: "POST", redirect: "error", cache: "no-store",
                headers: { "X-Gym-Push": "1" }
            });
            if (!csrf.ok) throw new Error();
            const { token } = await csrf.json();
            const action = removing ? "unsubscribe" : isTest ? "test" : "subscribe";
            const response = await fetch("/api/push/" + action, {
                method: "POST", redirect: "error", cache: "no-store",
                headers: { "Content-Type": "application/json", "X-Gym-Push": "1", "X-CSRF-Token": token },
                body: JSON.stringify(subscription)
            });
            if (removing && response.ok) {
                document.dispatchEvent(new Event("gym:unsubscribed"));
                await subscription.unsubscribe();
                message = "Odběr tohoto zařízení byl odhlášen.";
            }
            else if (response.status === 429) message = "Další test zkus za minutu.";
            else if (response.status === 404) message = "Nejdřív klepni na Povolit oznámení pro tento účet.";
            else if (response.status === 409) message = "Zařízení nelze přidat. Zkontroluj účet a počet odběrů.";
            else if (!response.ok) throw new Error();
            else message = isTest ? "Test přijat. Teď zamkni telefon." :
                "Odběr uložen. Po stisknutí testu máš 10 sekund na zamknutí telefonu.";
        } catch {
            message = "Akce se nezdařila. Zkontroluj připojení, přihlášení a oprávnění.";
        } finally {
            busy = false;
            refresh();
            if (message) say(message);
        }
    }
    enable.onclick = () => send(false);
    test.onclick = () => send(true);
    if (remove) remove.onclick = () => {
        if (confirm("Odhlásit oznámení na tomto zařízení a zrušit plánované upozornění?")) {
            send(false, true);
        }
    };
    window.addEventListener("online", refresh);
    window.addEventListener("offline", refresh);
    window.addEventListener("pageshow", refresh);
    navigator.serviceWorker.ready.then(active => {
        registration = active;
        refresh();
    });
    refresh();
})();
