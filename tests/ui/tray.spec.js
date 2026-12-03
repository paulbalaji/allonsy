import { test, expect, jobView } from "./desktop.fixture.js";

test("shows the close-to-tray preference only when the native tray is reachable", async ({ page, desktop }) => {
  desktop.handlers.set("tray_get", () => ({ available: true, enabled: false }));
  desktop.handlers.set("tray_set", ({ enabled }) => ({ available: true, enabled }));
  desktop.handlers.set("tray_status", () => null);

  const setting = page.getByRole("checkbox", { name: "Keep running in tray" });
  await expect(setting).toBeHidden();
  await page.evaluate(() => {
    window.allonsyHasTray = true;
    return initializeTray();
  });
  await expect(setting).toBeVisible();
  await expect(setting).not.toBeChecked();
  await setting.check();
  await expect(setting).toBeEnabled();
  await expect(setting).toBeChecked();
  expect(desktop.calls).toContainEqual({ op: "tray_set", enabled: true });

  await page.evaluate(() => window.allonsyTrayAvailability(false, true));
  await expect(setting).toBeHidden();
  await page.evaluate(() => window.allonsyTrayAvailability(true, true));
  await expect(setting).toBeChecked();
});

test("runs, pauses and resumes through the queue and previews tray clipboard links", async ({ page, desktop }) => {
  const transfer = jobView(7, "https://media.example.test/transfer");
  desktop.state.jobs = [transfer];
  desktop.handlers.set("tray_get", () => ({ available: true, enabled: false }));
  desktop.handlers.set("tray_status", () => null);
  desktop.handlers.set("run", () => {
    transfer.job.status = "running";
    transfer.job.attempt = 1;
    transfer.progress = 62;
    desktop.state.worker_active = true;
  });
  desktop.handlers.set("pause", () => {
    transfer.job.status = "paused";
    desktop.state.worker_active = false;
  });
  desktop.handlers.set("resume_job", () => {
    transfer.job.status = "running";
    transfer.job.attempt++;
    desktop.state.worker_active = true;
  });
  const links = ["https://media.example.test/one", "https://media.example.test/two"];
  desktop.handlers.set("paste_links", () => links.join("\n"));
  await page.evaluate(() => {
    window.allonsyHasTray = true;
    return initializeTray();
  });
  const trayStatus = () => desktop.calls.filter(call => call.op === "tray_status").at(-1);
  await expect.poll(trayStatus).toMatchObject({ run: true, pause: false, resume: false });

  await page.evaluate(() => window.allonsyTrayAction("run"));
  await expect.poll(trayStatus).toMatchObject({ summary: "Downloading · 62% · 0 queued", run: false, pause: true, resume: false });
  await page.evaluate(() => window.allonsyTrayAction("pause"));
  await expect.poll(trayStatus).toMatchObject({ run: false, pause: false, resume: true });
  expect(desktop.calls).toContainEqual({ op: "pause", id: 7, attempt: 1 });

  await page.evaluate(() => window.allonsyTrayAction("resume"));
  await expect.poll(trayStatus).toMatchObject({ pause: true, resume: false });
  expect(desktop.calls).toContainEqual({ op: "resume_job", id: 7 });

  await page.getByRole("button", { name: "Library", exact: true }).click();
  await page.evaluate(() => window.allonsyTrayAction("paste"));
  await expect(page.locator("#pending-links li span")).toHaveText(links);
});
