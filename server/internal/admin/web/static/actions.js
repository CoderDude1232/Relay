"use strict";

// Account actions on a report page, and appeal decisions: each button asks
// for the passkey, and the tap authorizes only that action.
(function () {
  if (!window.relayPasskey) return;
  const { post, assert } = window.relayPasskey;
  const forms = document.querySelectorAll("#account-actions, form.account-actions");
  for (const form of forms) {
    const reason = form.querySelector("textarea[name=reason]");
    const message = form.querySelector(".message");
    const buttons = form.querySelectorAll("button[data-action]");
    const base = form.dataset.base || "/reports/" + form.dataset.report + "/action/";

    const show = (text, isError) => {
      message.textContent = text;
      message.className = "message" + (isError ? " error" : "");
    };

    form.addEventListener("submit", (e) => e.preventDefault());
    for (const button of buttons) {
      button.addEventListener("click", async () => {
        const action = button.dataset.action;
        if (!reason.value.trim()) {
          show("Write a reason first. It goes in the audit log.", true);
          reason.focus();
          return;
        }
        const devices = Array.from(form.querySelectorAll("input[name=device]:checked"), (c) => Number(c.value));
        if (button.dataset.needsDevices !== undefined && devices.length === 0) {
          show("Choose at least one device.", true);
          return;
        }
        if (button.dataset.confirm && !window.confirm(button.dataset.confirm)) return;
        buttons.forEach((b) => (b.disabled = true));
        show("Confirm with your passkey…");
        try {
          const options = await post(base + "begin", { action, reason: reason.value, csrf: form.dataset.csrf, devices });
          await post(base + "finish", await assert(options));
          window.location.reload();
        } catch (err) {
          show(err.name === "NotAllowedError" ? "Cancelled. Nothing was done." : err.message, true);
          buttons.forEach((b) => (b.disabled = false));
        }
      });
    }
  }
})();
