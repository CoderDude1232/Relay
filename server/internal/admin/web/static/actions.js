"use strict";

// Account, device and appeal actions. Each button opens one dialog that says
// what will happen and asks for a reason; the passkey tap that follows
// authorizes only that action.
(function () {
  const dialog = document.getElementById("action-dialog");
  if (!dialog || !window.relayPasskey) return;
  const { post, assert } = window.relayPasskey;
  const title = document.getElementById("action-title");
  const text = document.getElementById("action-text");
  const reason = document.getElementById("action-reason");
  const message = document.getElementById("action-message");
  const confirm = document.getElementById("action-confirm");
  const cancel = document.getElementById("action-cancel");
  let current = null;
  let busy = false;

  const show = (t, isError) => {
    message.textContent = t;
    message.className = "message" + (isError ? " error" : "");
  };

  for (const button of document.querySelectorAll("button[data-action]")) {
    button.addEventListener("click", () => {
      current = {
        action: button.dataset.action,
        base: button.dataset.base,
        devices: (button.dataset.devices || "").split(",").filter(Boolean).map(Number),
      };
      title.textContent = button.dataset.title || "Confirm";
      text.textContent = button.dataset.text || "";
      confirm.textContent = button.dataset.confirm || "Confirm with passkey";
      confirm.className = button.dataset.danger !== undefined ? "danger" : "";
      reason.value = "";
      show("");
      confirm.disabled = cancel.disabled = false;
      dialog.showModal();
      reason.focus();
    });
  }

  cancel.addEventListener("click", () => { if (!busy) dialog.close(); });
  dialog.addEventListener("cancel", (e) => { if (busy) e.preventDefault(); });

  dialog.querySelector("form").addEventListener("submit", async (e) => {
    e.preventDefault();
    if (!current || busy) return;
    if (!reason.value.trim()) {
      show("Write a reason first.", true);
      reason.focus();
      return;
    }
    busy = true;
    confirm.disabled = cancel.disabled = true;
    show("Confirm with your passkey…");
    try {
      const options = await post(current.base + "begin", {
        action: current.action, reason: reason.value, csrf: dialog.dataset.csrf, devices: current.devices,
      });
      const result = await post(current.base + "finish", await assert(options));
      show(result && result.note ? "Done: " + result.note : "Done.");
      setTimeout(() => window.location.reload(), result && result.note ? 1400 : 400);
    } catch (err) {
      busy = false;
      confirm.disabled = cancel.disabled = false;
      show(err.name === "NotAllowedError" ? "Cancelled. Nothing was done." : err.message, true);
    }
  });
})();
