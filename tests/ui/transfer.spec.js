import { test, expect } from "./desktop.fixture.js";

const links = [
  { address: "192.168.1.20", name: "wlan0" },
  { address: "10.0.0.8", name: "eth0" },
];
const item = { id: 35, path: "/fixture/Field recording.mp4", bytes: 12600 };
const share = {
  endpoint: "http://10.0.0.8:34010/4dad0e7f532904a9b1c7ea4ef85ab260",
  port: 34011,
  stop_token: "6cac25d8e73102041338d185f1475105",
  expires_in: 600,
};

async function openTransfer(page, desktop) {
  desktop.state.media = [item];
  await page.getByRole("button", { name: "Library", exact: true }).click();
  await page.getByRole("button", { name: "Send to phone", exact: true }).click();
  return page.getByRole("dialog", { name: "Send to phone" });
}

test("shares the chosen file only after confirmation and draws the local QR", async ({ page, desktop }) => {
  desktop.handlers.set("transfer_interfaces", () => links);
  desktop.handlers.set("transfer_open", () => share);
  desktop.handlers.set("transfer_stop", () => null);
  const dialog = await openTransfer(page, desktop);
  await expect(dialog).toContainText("Field recording.mp4");
  await expect(dialog).toContainText("same trusted Wi-Fi");
  expect(desktop.calls.some(call => call.op === "transfer_open")).toBe(false);

  await dialog.getByLabel("Computer’s network address").selectOption(links[1].address);
  await dialog.getByRole("button", { name: "Start sharing" }).click();
  await expect(dialog.getByLabel("Download link")).toHaveValue(share.endpoint);
  expect(desktop.calls).toContainEqual({ op: "transfer_open", id: item.id, address: links[1].address });
  const canvas = dialog.getByRole("img", { name: "Download QR code" });
  await expect(canvas).toBeVisible();
  const points = await canvas.evaluate(code => {
    const context = code.getContext("2d");
    return [0, 27].map(value => [...context.getImageData(value, value, 1, 1).data]);
  });
  expect(points).toEqual([[255, 255, 255, 255], [13, 18, 20, 255]]);

  await dialog.getByRole("button", { name: "Stop sharing" }).click();
  await expect(dialog).toBeHidden();
  expect(desktop.calls).toContainEqual({ op: "transfer_stop", port: share.port, source: share.stop_token });
});

test("asks for a local network and never creates a link when offline", async ({ page, desktop }) => {
  desktop.handlers.set("transfer_interfaces", () => []);
  const dialog = await openTransfer(page, desktop);
  await expect(dialog.getByRole("status")).toContainText("Connect both devices");
  await expect(dialog.getByRole("button", { name: "Start sharing" })).toBeDisabled();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  expect(desktop.calls.some(call => call.op === "transfer_open")).toBe(false);
});

test("cancels a receipt that arrives after the share dialog closes", async ({ page, desktop }) => {
  desktop.handlers.set("transfer_interfaces", () => links);
  let publish;
  const receipt = new Promise(resolve => { publish = resolve; });
  desktop.handlers.set("transfer_open", () => receipt);
  desktop.handlers.set("transfer_stop", () => null);
  const dialog = await openTransfer(page, desktop);
  await dialog.getByRole("button", { name: "Start sharing" }).click();
  await expect(dialog.getByRole("status")).toHaveText("Starting the share…");
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await expect(dialog).toBeHidden();
  await page.getByRole("button", { name: "Send to phone", exact: true }).click();
  publish(share);
  await expect.poll(() => desktop.calls).toContainEqual({ op: "transfer_stop", port: share.port, source: share.stop_token });
  await expect(dialog.getByRole("img", { name: "Download QR code" })).toBeHidden();
  await dialog.getByLabel("Computer’s network address").selectOption(links[1].address);
});

test("hides the expired QR and lets the user restart", async ({ page, desktop }) => {
  desktop.handlers.set("transfer_interfaces", () => [links[1]]);
  desktop.handlers.set("transfer_open", () => ({ ...share, expires_in: 1 }));
  const dialog = await openTransfer(page, desktop);
  await dialog.getByRole("button", { name: "Start sharing" }).click();
  await expect(dialog.getByLabel("Download link")).toBeVisible();
  await expect(dialog.getByRole("status")).toHaveText("This link expired. Start sharing to make a new one.");
  await expect(dialog.getByRole("img", { name: "Download QR code" })).toBeHidden();
  await expect(dialog.getByRole("button", { name: "Start sharing" })).toBeEnabled();
});

test("does not restart a share while stopping an expired link", async ({ page, desktop }) => {
  desktop.handlers.set("transfer_interfaces", () => [links[1]]);
  desktop.handlers.set("transfer_open", () => ({ ...share, expires_in: 2 }));
  let stopped;
  const response = new Promise(resolve => { stopped = resolve; });
  desktop.handlers.set("transfer_stop", () => response);
  const dialog = await openTransfer(page, desktop);
  const start = dialog.getByRole("button", { name: "Start sharing" });
  await start.click();
  await dialog.getByRole("button", { name: "Stop sharing" }).click();
  await expect(dialog.getByText("Expired", { exact: true })).toBeVisible();
  await expect(start).toBeHidden();
  stopped();
  await expect(dialog).toBeHidden();
});
