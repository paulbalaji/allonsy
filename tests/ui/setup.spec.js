import { test, expect } from "./desktop.fixture.js";

test("download setup checks tools and installs after an explicit click", async ({ page, desktop }) => {
  desktop.handlers.set("setup_status", () => ({ platform: "macos", manager_available: true, missing: ["FFmpeg", "ffprobe"] }));
  desktop.handlers.set("setup_install", () => ({ platform: "macos", manager_available: true, missing: [] }));
  await page.reload();
  const setup = page.getByRole("region", { name: "Set up download tools" });
  await expect(setup.getByRole("status")).toHaveText("Missing FFmpeg, ffprobe.");
  expect(desktop.calls.some(call => call.op === "setup_install")).toBe(false);
  await setup.getByRole("button", { name: "Install download tools" }).click();
  await expect(setup).toBeHidden();
  await expect(page.getByText("Download tools are ready.")).toBeVisible();
  await expect(page.getByLabel("Source", { exact: true })).toBeFocused();
  expect(desktop.calls.filter(call => call.op === "setup_install")).toHaveLength(1);
});

test("setup guide is available before Homebrew and after installing it users can recheck", async ({ page, desktop }) => {
  let ready = false;
  desktop.handlers.set("setup_status", () => ({ platform: "macos", manager_available: ready, missing: ["Deno"] }));
  desktop.handlers.set("setup_guide", () => null);
  await page.reload();
  const setup = page.getByRole("region", { name: "Set up download tools" });
  await expect(setup.getByRole("button", { name: "Install download tools" })).toBeHidden();
  await setup.getByRole("button", { name: "Setup guide" }).click();
  await expect.poll(() => desktop.calls.some(call => call.op === "setup_guide")).toBe(true);
  ready = true;
  await setup.getByRole("button", { name: "Check again" }).click();
  await expect(setup.getByRole("button", { name: "Install download tools" })).toBeVisible();
});
