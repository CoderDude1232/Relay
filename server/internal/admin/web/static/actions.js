"use strict";

// Account actions on a report page: each button asks for the passkey, and
// the tap authorizes only that action.
(function () {
  const form = document.getElementById("account-actions");
  if (!form || !window.relayPasskey) return;
  const { post, assert } = window.relayPasskey;
  const reason = form.querySelector("textarea[name=reason]");
  const message = document.getElementById("action-message");
  const buttons = form.querySelectorAll("button[data-action]");
  const base = "/reports/" + form.dataset.report + "/action/";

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
      if (button.dataset.confirm && !window.confirm(button.dataset.confirm)) return;
      buttons.forEach((b) => (b.disabled = true));
      show("Confirm with your passkey…");
      try {
        const options = await post(base + "begin", { action, reason: reason.value, csrf: form.dataset.csrf });
        await post(base + "finish", await assert(options));
        window.location.reload();
      } catch (err) {
        show(err.name === "NotAllowedError" ? "Cancelled. Nothing was done." : err.message, true);
        buttons.forEach((b) => (b.disabled = false));
      }
    });
  }
})();
