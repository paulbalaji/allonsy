import { test, expect } from "./desktop.fixture.js";

test("packaged macOS uses bundled tools and updates only when asked", async ({ page, desktop }) => {
  let updated = false;
  desktop.handlers.set("setup_status", () => ({ platform: "macos", manager_available: false, missing: [], bundled_tools: true, bundled_yt_dlp: "2026.11.23" }));
  desktop.handlers.set("ytdlp_update", () => {
    if (!updated) {
      updated = true;
      throw new Error("Allonsy could not verify the yt-dlp update.");
    }
    return { status: "updated", version: "2026.12.01" };
  });
  desktop.handlers.set("ytdlp_reset", () => ({ version: "2026.11.23" }));
  await page.reload();
  await expect(page.getByRole("region", { name: "Set up download tools" })).toBeHidden();
  await page.getByText("Download engine", { exact: true }).click();
  const status = page.locator("#download-engine-status");
  const update = page.getByRole("button", { name: "Check for yt-dlp update" });
  expect(desktop.calls.some(call => call.op === "ytdlp_update")).toBe(false);
  await update.click();
  await expect(status).toHaveText("Allonsy could not verify the yt-dlp update.");
  await update.click();
  await expect(status).toHaveText("Updated to yt-dlp 2026.12.01.");
  await page.getByRole("button", { name: "Use bundled yt-dlp" }).click();
  await expect(status).toHaveText("Using bundled yt-dlp 2026.11.23.");
});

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

test("setup recovers from an unavailable first check and a partial installation", async ({ page, desktop }) => {
  let state = "unavailable";
  desktop.handlers.set("setup_status", () => {
    if (state === "unavailable") throw new Error("The tool check timed out.");
    return { platform: "macos", manager_available: true, missing: state === "partial" ? ["Deno"] : ["FFmpeg", "Deno"] };
  });
  desktop.handlers.set("setup_install", () => {
    if (state === "partial") return { platform: "macos", manager_available: true, missing: [] };
    state = "partial";
    throw new Error("Could not install Deno.");
  });
  await page.reload();
  const setup = page.getByRole("region", { name: "Set up download tools" });
  await expect(setup.getByRole("alert")).toHaveText("The tool check timed out.");
  state = "available";
  await setup.getByRole("button", { name: "Check again" }).click();
  await expect(setup.getByRole("status")).toHaveText("Missing FFmpeg, Deno.");
  await expect(setup.getByRole("alert")).toBeHidden();
  await setup.getByRole("button", { name: "Install download tools" }).click();
  await expect(setup.getByRole("alert")).toHaveText("Could not install Deno.");
  await expect(setup.getByRole("status")).toHaveText("Missing Deno.");
  await setup.getByRole("button", { name: "Install download tools" }).click();
  await expect(setup).toBeHidden();
  await expect(page.getByText("Download tools are ready.")).toBeVisible();
});
