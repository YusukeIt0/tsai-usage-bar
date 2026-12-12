/// Poll the dedicated Muse view in an isolated WKContentWorld. Only activate the
/// controls leading to Settings → General. Never export page text or form values.
enum MusePage {
    static let script = #"""
    (() => {
        const waiting = {state: "waiting"};
        if (window !== window.top || location.origin !== "https://muse.ai") return waiting;

        const ignore = 'article,[role="log"],[role="feed"],[data-message-id],[contenteditable="true"],[aria-hidden="true"],[hidden]';
        const visible = el => !el.closest(ignore) && el.getClientRects().length && getComputedStyle(el).visibility === "visible";
        const all = (root, selector) => Array.from(root.querySelectorAll(selector)).filter(visible);
        const clean = s => (s || "").normalize("NFKC").trim().replace(/\s+/g, " ");
        const label = el => clean(el.getAttribute("aria-label") || el.innerText);
        const heading = 'h1,h2,h3,h4,h5,h6,[role="heading"]';
        const settings = /^(?:settings|設定)$/i;
        const general = /^(?:general|一般)$/i;
        const usage = /^(?:usage|利用状況|使用状況|使用量)$/i;
        const meter = '[role="progressbar"]';
        const additional = /^(?:additional tokens|追加の?トークン)$/i;
        const plan = name => {
            if (/^(?:free(?: plan)?|無料(?:プラン)?)$/i.test(name)) return "Free";
            if (/^(?:power|パワー)(?: plan|プラン)?$/i.test(name)) return "Power";
            if (/^(?:maximum|マキシマム)(?: plan|プラン)?$/i.test(name)) return "Maximum";
        };

        // Read only the matching row. An adjacent Additional tokens gauge can
        // have its own percentage, balance and expiry unrelated to the plan.
        function details(bar, section) {
            let row = bar;
            while (row.parentElement !== section && all(row.parentElement, meter).length === 1) {
                row = row.parentElement;
            }
            if (row === bar && row.nextElementSibling?.matches("p,span,small") && visible(row.nextElementSibling)) {
                return row.nextElementSibling;
            }
            return row;
        }

        function reset(row) {
            const info = {};
            const months = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];
            const text = clean(row.innerText);
            const en = text.match(/\bweekly limit resets(?: on)?\s+([a-z]{3,9})\.? (\d{1,2})\b/i);
            const ja = text.match(/(?:1週間|週)の上限は\s*(\d{1,2})月\s*(\d{1,2})日\s*にリセット/);
            const month = en ? months.findIndex(m => m.toLowerCase() === en[1].slice(0,3).toLowerCase()) + 1
                             : ja ? Number(ja[1]) : 0;
            const day = Number((en || ja || [])[2]);
            if (month && day >= 1 && day <= [31,29,31,30,31,30,31,31,30,31,30,31][month-1]) {
                info.resetLabel = en ? months[month-1] + " " + day : month + "月" + day + "日";
            }
            // A date label alone never implies midnight. Only an explicit
            // time with a UTC offset in the reset line supports a countdown.
            for (const time of all(row, "time[datetime]")) {
                const stamp = time.getAttribute("datetime");
                const line = clean(time.parentElement.innerText);
                if (!/^(?:weekly limit resets(?: on)?\s+|(?:1週間|週)の上限は.*リセット)/i.test(line)) continue;
                if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:\d{2})$/.test(stamp)) continue;
                const seconds = Date.parse(stamp) / 1000;
                if (Number.isFinite(seconds)) info.resetsAt = seconds;
            }
            return info;
        }

        function read(section) {
            const bars = all(section, meter);
            const weekly = bars.filter(bar => plan(label(bar)));
            if (weekly.length !== 1) return waiting;
            const bar = weekly[0];
            const value = clean(bar.getAttribute("aria-valuenow"));
            if (!/^\d{1,3}(?:\.\d+)?$/.test(value) || Number(value) > 100 ||
                Number(bar.getAttribute("aria-valuemin") ?? 0) !== 0 ||
                Number(bar.getAttribute("aria-valuemax") ?? 100) !== 100) return waiting;
            const result = {state: "usage", plan: plan(label(bar)), usedPercent: Number(value),
                            ...reset(details(bar, section))};
            const extra = bars.filter(b => additional.test(label(b)));
            if (extra.length === 1) {
                const text = clean(details(extra[0], section).innerText);
                const amount = text.match(/\b(\d[\d,]*(?:\.\d+)?[KMBT]?)\s+tokens? left\b/i)
                            || text.match(/残り\s*(\d[\d,]*(?:\.\d+)?[万億兆]?)\s*トークン/);
                if (amount && amount[1].length <= 24) result.additionalTokens = amount[1];
            }
            return result;
        }

        // The app evaluates this repeatedly as the page renders. Keep the
        // navigation state in the isolated world, not the website's storage.
        const steps = globalThis.tsaiMuseSteps ??= new Map();
        function activate(step, button) {
            if (!button || button.matches(':disabled,[aria-disabled="true"]')) return;
            const previous = steps.get(step);
            if (previous && (previous.count >= 3 || Date.now() - previous.at < 2500)) return;
            steps.set(step, {count: (previous?.count || 0) + 1, at: Date.now()});
            // Menus can open on pointer down. Do not toggle an open menu shut.
            if (step === "menu" && button.getAttribute("aria-haspopup") === "menu") {
                button.dispatchEvent(new PointerEvent("pointerdown", {bubbles:true, button:0, pointerType:"mouse"}));
                if (button.getAttribute("aria-expanded") === "true") return;
            }
            button.click();
        }
        const dialogs = all(document, 'dialog[open],[role="dialog"],[aria-modal="true"]');
        const panels = dialogs.length ? dialogs : all(document, '[role="tabpanel"]');
        for (const panel of panels) {
            const headings = all(panel, heading);
            const name = clean(panel.getAttribute("aria-label"));
            const opened = settings.test(name) ||
                           (steps.has("settings") && !name && all(panel,'[role="tab"],nav button').some(b => general.test(label(b)))) ||
                           (panel.matches('[role="tabpanel"]') && general.test(name)) ||
                           headings.some(h => settings.test(label(h)));
            if (!opened) continue;
            const title = headings.find(h => usage.test(label(h)));
            if (title) {
                // Stop at the first enclosing usage group. The remainder of
                // Settings may include the account name and unrelated meters.
                for (let group = title.parentElement; group && group !== panel; group = group.parentElement) {
                    if (all(group, meter).length) return read(group);
                }
                if (all(panel, meter).length) return read(panel);
                return waiting;
            }
            const tab = all(panel, '[role="tab"],nav button').find(b => general.test(label(b)));
            if (tab?.getAttribute("aria-selected") !== "true") activate("general", tab);
            return waiting;
        }

        if (dialogs.length) return waiting;
        const chrome = selector => all(document, selector)
            .filter(el => !el.closest('main,[role="main"],form,dialog,[role="dialog"]'));
        const login = /^(?:log in|sign in|ログイン)$/i;
        // The public landing page puts its header inside main. Require the
        // login form as well before treating that header as a session expiry.
        const landing = all(document, 'main header button').some(el => login.test(clean(el.innerText))) &&
                        all(document, 'main input').length > 0;
        if (landing || chrome('header button,nav button,button[aria-label],header a').some(el => login.test(label(el)))) {
            return {state: "login"};
        }
        const item = chrome('[role="menuitem"],[role="menu"] button').find(b =>
            settings.test(label(b)) || all(b, 'span,div').some(x => settings.test(clean(x.innerText))) ||
            /^(?:設定|settings)(?:…|\.\.\.)?(?:\s*[⌘,，]+)?$/i.test(clean(b.innerText)));
        if (item) {
            activate("settings", item);
        } else if (!steps.has("settings")) {
            const isMenu = b => /^(?:settings|menu|設定|メニュー)$/i.test(label(b));
            const trigger = chrome('nav button,aside button,[role="navigation"] button').find(isMenu) ||
                chrome('button[aria-haspopup],[role="button"][aria-haspopup]').find(isMenu);
            if (trigger?.getAttribute("aria-expanded") !== "true") activate("menu", trigger);
        }
        return waiting;
    })()
    """#
}
