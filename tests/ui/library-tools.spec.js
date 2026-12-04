import { test, expect } from "./desktop.fixture.js";

test("portable backup includes playback by choice and restores relocated media", async ({ page, desktop }) => {
  desktop.handlers.set("save_file", () => "/fixture/backup.json");
  desktop.handlers.set("choose_file", () => "/fixture/backup.json");
  desktop.handlers.set("choose_directory", () => "/fixture/new");
  desktop.handlers.set("backup_save", () => null);
  desktop.handlers.set("backup_restore", () => null);
  await page.getByRole("button", { name: "Profiles", exact: true }).click();
  await page.getByLabel("Include playback and bookmarks").check();
  await page.getByRole("button", { name: "Save backup", exact: true }).click();
  await expect(page.getByText("Backup saved.")).toBeVisible();
  expect(desktop.calls).toContainEqual({ op: "backup_save", output: "/fixture/backup.json", include_playback: true });

  await page.getByRole("button", { name: "Restore backup", exact: true }).click();
  await page.getByText("Files moved to a different folder").click();
  await page.getByLabel("Original folder").fill("/fixture/old");
  await page.getByRole("button", { name: "Choose new folder" }).click();
  await expect(page.getByText("/fixture/new", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Restore", exact: true }).click();
  await expect(page.getByText("Backup entries added.")).toBeVisible();
  expect(desktop.calls).toContainEqual({ op: "backup_restore", source: "/fixture/backup.json", old_root: "/fixture/old", new_root: "/fixture/new" });
});

test("failed restore keeps its source and can be retried", async ({ page, desktop }) => {
  desktop.handlers.set("choose_file", () => "/fixture/backup.json");
  let failRestore;
  desktop.handlers.set("backup_restore", () => new Promise((_, reject) => { failRestore = reject; }));
  await page.getByRole("button", { name: "Profiles", exact: true }).click();
  const opener = page.getByRole("button", { name: "Restore backup", exact: true });
  await opener.click();
  await page.getByRole("button", { name: "Restore", exact: true }).click();
  await expect(opener).toBeDisabled();
  await expect(page.getByRole("button", { name: "Cancel", exact: true })).toBeDisabled();
  await expect(page.getByRole("button", { name: "Restoring…", exact: true })).toBeDisabled();
  await expect.poll(() => typeof failRestore).toBe("function");
  failRestore(new Error("Could not read backup."));
  await expect(page.getByText("Could not read backup.")).toBeVisible();
  await expect(page.getByText("backup.json", { exact: true })).toBeVisible();
  desktop.handlers.set("backup_restore", () => null);
  await page.getByRole("button", { name: "Restore", exact: true }).click();
  await expect(page.getByText("Backup entries added.")).toBeVisible();
  await expect(opener).toBeFocused();
});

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
