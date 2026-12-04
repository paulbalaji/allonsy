import { test, expect } from "./desktop.fixture.js";

test("scans indexed files and shows metadata only when requested", async ({ page, desktop }) => {
  desktop.state.media.push(
    { id: 8, path: "/fixture/Movies/Field recording.mkv", tags: ["Coast"] },
    { id: 9, path: "/fixture/Backup/Field recording.mkv" },
  );
  desktop.handlers.set("library_metrics", () => ({
    available: 2, missing: 1, unreadable: 0, bytes: 2_000_000,
    duplicates: [{ bytes: 1_000_000, ids: [8, 9] }],
  }));
  desktop.handlers.set("library_metadata", () => ({
    format: { format_name: "matroska", duration: "42.5", tags: { title: "Field recording" } },
    streams: [{ codec_type: "audio", codec_name: "opus", channels: 2 }],
  }));
  await page.getByRole("button", { name: "Library", exact: true }).click();
  const original = page.locator("#media .row").filter({ hasText: "~/Movies/Field recording.mkv" });
  await original.getByRole("button", { name: "Details", exact: true }).click();
  expect(desktop.calls.some(({ op }) => op === "library_metadata")).toBe(false);
  await page.getByRole("button", { name: "Read media metadata" }).click();
  await expect(page.getByText("audio · opus · 2 channels")).toBeVisible();
  expect(desktop.calls).toContainEqual({ op: "library_metadata", id: 8 });
  await page.getByRole("button", { name: "Cancel", exact: true }).click();

  await page.getByRole("button", { name: "Scan usage" }).click();
  const panel = page.getByRole("region", { name: "Library usage" });
  await expect(panel.getByText(/2 available · 1 missing.*1 duplicate group/)).toBeVisible();
  await expect(panel.getByText("~/Movies/Field recording.mkv · ~/Backup/Field recording.mkv")).toBeVisible();
  await page.getByLabel("Group by").selectOption("tag");
  await expect(page.getByRole("heading", { name: "Coast", exact: true })).toBeVisible();
});

test("reconciliation is only available for enabled subscriptions", async ({ page, desktop }) => {
  const enabled = { name: "Field recordings", source: "https://media.example.test/series", enabled: true, every_hours: 24 };
  const paused = { name: "Restored", source: "https://media.example.test/restored", enabled: false, every_hours: 24 };
  desktop.state.subscriptions.push(enabled, paused);
  desktop.handlers.set("subscription_reconcile", () => {});
  await page.getByRole("button", { name: "Subscriptions", exact: true }).click();
  await expect(page.locator("#subscription-list .row").filter({ hasText: "Restored" })
    .getByRole("button", { name: "Reconcile" })).toBeDisabled();
  await page.locator("#subscription-list .row").filter({ hasText: "Field recordings" })
    .getByRole("button", { name: "Reconcile" }).click();
  await expect.poll(() => desktop.calls).toContainEqual({ op: "subscription_reconcile", name: "Field recordings" });
});

test("searches subtitle phrases and lists matching files at the caption time", async ({ page, desktop }) => {
  desktop.state.media.push({ id: 12, path: "/fixture/Movies/Field recording.mkv", tags: ["été"] });
  desktop.handlers.set("library_search_subtitles", ({ embedded }) => {
    const hits = [{ id: 12, track: "Field recording.en.vtt", seconds: 2.5 }];
    return embedded ? { hits, complete: false } : hits;
  });
  await page.getByRole("button", { name: "Library", exact: true }).click();
  await expect(page.locator("#media").getByText("Field recording.mkv", { exact: true })).toBeVisible();
  await page.getByText("Search subtitles", { exact: true }).click();
  await page.getByLabel("Caption phrase").fill("coastal survey");
  await page.getByRole("button", { name: "Find captions" }).click();
  await expect(page.getByText("1 matching file")).toBeVisible();
  await expect(page.getByRole("button", { name: "Field recording.mkv · 2.5s" })).toBeVisible();
  await expect(page.getByText("Field recording.en.vtt")).toBeVisible();
  expect(desktop.calls).toContainEqual({ op: "library_search_subtitles", source: "coastal survey" });
  await page.getByLabel("Search library", { exact: true }).fill("ÉTÉ");
  await page.getByLabel("Subtitle language", { exact: true }).fill("en");
  await page.getByLabel("Include embedded text subtitles").check();
  await page.getByRole("button", { name: "Find captions" }).click();
  await expect.poll(() => desktop.calls).toContainEqual({
    op: "library_search_subtitles", source: "coastal survey", language: "en", embedded: true, media_ids: [12],
  });
  await expect(page.getByText(/1 match before the scan timed out/)).toBeVisible();
});
