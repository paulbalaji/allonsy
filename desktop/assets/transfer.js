"use strict";

const transferDialog = $("#phone-transfer");
const transferTitle = $("#phone-transfer-file");
const transferSettings = $("#phone-transfer-settings");
const transferNetwork = $("#phone-transfer-network");
const transferAddress = $("#phone-transfer-address");
const transferStart = $("#start-phone-transfer");
const transferResult = $("#phone-transfer-result");
const transferCode = $("#phone-transfer-code");
const transferUrl = $("#phone-transfer-url");
const transferStop = $("#stop-phone-transfer");
const transferStatus = $("#phone-transfer-status");
let transferFile = null;
let transferSession = null;
let transferClock = null;

async function openTransfer(file) {
  const selection = { id: file.id, path: file.path };
  transferFile = selection;
  transferStart.disabled = true;
  transferAddress.disabled = false;
  transferNetwork.hidden = true;
  transferSettings.hidden = false;
  transferResult.hidden = true;
  transferTitle.textContent = fileName(file.path);
  transferStatus.textContent = "Checking local networks…";
  transferDialog.showModal();

  try {
    const networks = await request("transfer_interfaces");
    if (transferFile !== selection) return;
    transferAddress.replaceChildren(...networks.map(({ address, name }) =>
      new Option(name ? `${name} · ${address}` : address, address)));
    transferNetwork.hidden = networks.length < 2;
    transferStart.disabled = networks.length === 0;
    transferStatus.textContent = networks.length ? "" : "Connect both devices to the same Wi-Fi or private network, then reopen this dialog.";
  } catch (error) {
    if (transferFile === selection) transferStatus.textContent = error.message;
  }
}

function drawTransferCode(endpoint) {
  const code = qrcodegen.QrCode.encodeText(endpoint, qrcodegen.QrCode.Ecc.MEDIUM);
  const quietZone = 4;
  const scale = 6;
  transferCode.width = transferCode.height = (code.size + quietZone * 2) * scale;
  const context = transferCode.getContext("2d");
  context.fillStyle = "#fff";
  context.fillRect(0, 0, transferCode.width, transferCode.height);
  context.fillStyle = "#0d1214";
  for (let y = 0; y < code.size; y += 1) {
    for (let x = 0; x < code.size; x += 1) {
      if (code.getModule(x, y)) context.fillRect((x + quietZone) * scale, (y + quietZone) * scale, scale, scale);
    }
  }
}

function updateTransferCountdown() {
  const seconds = Math.max(0, Math.ceil((transferSession.expiresAt - Date.now()) / 1000));
  const text = seconds ? `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}` : "Expired";
  $("#phone-transfer-countdown").textContent = text;
  if (seconds === 0 && !transferStop.disabled) {
    clearInterval(transferClock);
    transferClock = null;
    transferSession = null;
    transferSettings.hidden = false;
    transferResult.hidden = true;
    transferStart.disabled = false;
    transferStart.focus();
    transferStatus.textContent = "This link expired. Start sharing to make a new one.";
  }
}

async function stopTransfer(session) {
  await request("transfer_stop", { port: session.port, source: session.stop_token });
}

transferSettings.addEventListener("submit", async event => {
  event.preventDefault();
  if (transferStart.disabled) return;
  const file = transferFile;
  transferStart.disabled = true;
  transferAddress.disabled = true;
  transferStatus.textContent = "Starting the share…";
  let session;
  try {
    session = await request("transfer_open", { id: file.id, address: transferAddress.value });
    if (transferFile !== file) {
      await stopTransfer(session);
      return;
    }
    drawTransferCode(session.endpoint);
    transferUrl.value = session.endpoint;
    transferSession = { ...session, expiresAt: Date.now() + session.expires_in * 1000 };
    transferSettings.hidden = true;
    transferResult.hidden = false;
    transferStatus.textContent = "Ready to scan.";
    updateTransferCountdown();
    transferClock = setInterval(updateTransferCountdown, 1000);
    transferStop.focus();
  } catch (error) {
    if (transferFile !== file) return;
    if (session) await stopTransfer(session).catch(() => {});
    transferStatus.textContent = error.message;
    transferStart.disabled = false;
  } finally {
    if (transferFile === file) transferAddress.disabled = false;
  }
});

async function closeTransfer() {
  if (!transferDialog.open || transferStop.disabled) return;
  const session = transferSession;
  if (session) {
    transferStop.disabled = true;
    try {
      await stopTransfer(session);
    } catch (error) {
      transferStatus.textContent = "Could not stop the share. Try again or let the link expire.";
      return;
    } finally {
      transferStop.disabled = false;
    }
    if (transferSession !== session) return;
  }
  clearInterval(transferClock);
  transferClock = null;
  transferSession = null;
  transferUrl.value = "";
  transferFile = null;
  transferDialog.close();
}

$("#cancel-phone-transfer").addEventListener("click", closeTransfer);
transferStop.addEventListener("click", closeTransfer);
transferDialog.addEventListener("cancel", event => {
  event.preventDefault();
  void closeTransfer();
});
$("#copy-phone-transfer-url").addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText(transferUrl.value);
    transferStatus.textContent = "Link copied.";
  } catch {
    transferUrl.select();
    transferStatus.textContent = "Link selected. Press Command+C or Ctrl+C to copy.";
  }
});
window.addEventListener("pagehide", () => {
  if (transferSession) void stopTransfer(transferSession).catch(() => {});
  transferFile = null;
});
