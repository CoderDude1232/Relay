"use strict";

(function () {
  const fromB64 = (s) => {
    s = s.replace(/-/g, "+").replace(/_/g, "/");
    while (s.length % 4) s += "=";
    return Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
  };
  const toB64 = (buf) => {
    const bytes = new Uint8Array(buf);
    let s = "";
    for (const b of bytes) s += String.fromCharCode(b);
    return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  };

  const post = async (path, body) => {
    const res = await fetch(path, {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body || {}),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || "Something went wrong.");
    return data;
  };

  const descriptors = (list) => (list || []).map((d) => ({ ...d, id: fromB64(d.id) }));

  // Asks for a passkey with options from the server and returns the answer
  // in the JSON shape the server reads.
  const assert = async (options) => {
    options.challenge = fromB64(options.challenge);
    options.allowCredentials = descriptors(options.allowCredentials);
    const cred = await navigator.credentials.get({ publicKey: options });
    return {
      id: cred.id,
      rawId: toB64(cred.rawId),
      type: cred.type,
      authenticatorAttachment: cred.authenticatorAttachment,
      clientExtensionResults: cred.getClientExtensionResults(),
      response: {
        clientDataJSON: toB64(cred.response.clientDataJSON),
        authenticatorData: toB64(cred.response.authenticatorData),
        signature: toB64(cred.response.signature),
        userHandle: cred.response.userHandle ? toB64(cred.response.userHandle) : null,
      },
    };
  };
  window.relayPasskey = { post, assert };

  const button = document.getElementById("go");
  const message = document.getElementById("message");
  if (!button) return;

  const show = (text, isError) => {
    message.textContent = text;
    message.className = "message" + (isError ? " error" : "");
  };

  const login = async () => {
    await post("/login/finish", await assert(await post("/login/begin")));
    window.location.replace("/");
  };

  // The enrolment token rides in the fragment, which never reaches a server
  // or a log; it's dropped from the address bar straight away.
  const token = new URLSearchParams(window.location.hash.slice(1)).get("t");
  if (button.dataset.flow === "enroll") {
    history.replaceState(null, "", window.location.pathname);
    if (!token) {
      button.disabled = true;
      show("Open the full link relayadmin enroll printed.", true);
    }
  }

  const enroll = async () => {
    const options = await post("/enroll/begin", { token });
    options.challenge = fromB64(options.challenge);
    options.user.id = fromB64(options.user.id);
    options.excludeCredentials = descriptors(options.excludeCredentials);
    const cred = await navigator.credentials.create({ publicKey: options });
    await post("/enroll/finish", {
      id: cred.id,
      rawId: toB64(cred.rawId),
      type: cred.type,
      authenticatorAttachment: cred.authenticatorAttachment,
      clientExtensionResults: cred.getClientExtensionResults(),
      response: {
        clientDataJSON: toB64(cred.response.clientDataJSON),
        attestationObject: toB64(cred.response.attestationObject),
        transports: cred.response.getTransports ? cred.response.getTransports() : [],
      },
    });
    button.remove();
    show("Passkey added. You can sign in now.");
    const link = document.createElement("a");
    link.href = "/login";
    link.textContent = "Sign in";
    message.after(link);
  };

  button.addEventListener("click", async () => {
    button.disabled = true;
    show("");
    try {
      await (button.dataset.flow === "enroll" ? enroll() : login());
    } catch (err) {
      show(err.name === "NotAllowedError" ? "Cancelled, or the passkey wasn't accepted." : err.message, true);
      button.disabled = false;
    }
  });
})();
