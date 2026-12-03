import { test, expect, jobView } from "./desktop.fixture.js";

test("pauses an active attempt and resumes the same queued download", async ({ page, desktop }) => {
  const view = jobView(18, "https://media.example.test/transfer");
  view.job.status = "running";
  view.job.attempt = 2;
  view.progress = 45;
  desktop.state.jobs = [view];
  desktop.state.worker_active = true;
  desktop.handlers.set("pause", () => { view.job.interruption = "pause"; });
  desktop.handlers.set("resume_job", () => {
    view.job.status = "running";
    view.job.attempt++;
    desktop.state.worker_active = true;
  });
  await page.getByRole("button", { name: "Pause", exact: true }).click();
  expect(desktop.calls.at(-1)).toMatchObject({ op: "pause", id: 18, attempt: 2 });
  await expect(page.getByText("Pausing…")).toBeVisible();
  await expect(page.getByRole("button", { name: "Cancel", exact: true })).toBeDisabled();
  view.job.status = "paused";
  view.job.interruption = null;
  desktop.state.worker_active = false;
  await page.getByRole("button", { name: "Resume" }).click();
  expect(desktop.calls.at(-1)).toMatchObject({ op: "resume_job", id: 18 });
  await expect(page.getByText("Running · 45%")).toBeVisible();
});

test("previews pasted and dropped links before adding a batch to the queue", async ({ page, desktop }) => {
  const first = "https://media.example.test/one";
  const second = "https://media.example.test/two";
  desktop.handlers.set("paste_links", () => `${first}\n${first}\n${second}`);
  desktop.handlers.set("enqueue_batch", ({ sources }) => {
    desktop.state.jobs = sources.map((source, index) => jobView(index + 1, source));
    return { ids: [1, 2] };
  });

  await expect(page.getByText("Clipboard available", { exact: false })).toBeVisible();
  expect(desktop.calls).toEqual([]);
  await page.getByRole("button", { name: "Paste links" }).click();
  await expect(page.getByText("2 links ready to queue")).toBeVisible();
  await expect(page.locator("#pending-links li span")).toHaveText([first, second]);
  await expect(page.getByRole("button", { name: "Inspect formats" })).toBeDisabled();
  expect(desktop.calls.map(call => call.op)).toEqual(["paste_links"]);

  const navigation = page.getByRole("button", { name: "Downloads", exact: true });
  await navigation.focus();
  await navigation.evaluate((target, link) => {
    const clipboardData = new DataTransfer();
    clipboardData.setData("text/plain", link);
    target.dispatchEvent(new ClipboardEvent("paste", { clipboardData, bubbles: true, cancelable: true }));
  }, second);
  await expect(page.getByLabel("Source", { exact: true })).toHaveValue(second);
  await expect(page.locator("#link-review")).toBeHidden();
  expect(desktop.calls.map(call => call.op)).toEqual(["paste_links"]);

  const dataTransfer = await page.evaluateHandle(({ first, second }) => {
    const data = new DataTransfer();
    data.setData("text/uri-list", `# comment\r\n${second}\r\n${first}`);
    return data;
  }, { first, second });
  const downloads = page.locator("#downloads");
  await downloads.dispatchEvent("dragenter", { dataTransfer });
  await expect(page.locator("#composer")).toHaveClass(/accepting-drop/);
  await downloads.dispatchEvent("drop", { dataTransfer });
  await expect(page.locator("#composer")).not.toHaveClass(/accepting-drop/);
  await expect(page.locator("#pending-links li span")).toHaveText([second, first]);
  await page.locator("#composer [type=submit]").click();
  await expect(page.locator("#jobs .queue-row")).toHaveCount(2);
  expect(desktop.calls.at(-1)).toMatchObject({ op: "enqueue_batch", sources: [second, first] });
});

test("queues only the selected playlist positions", async ({ page, desktop }) => {
  const source = "https://media.example.test/playlist";
  desktop.handlers.set("inspect_playlist", () => [{ index: 1, title: "First" }, { index: 3, title: "Third" }]);
  desktop.handlers.set("enqueue", () => ({ id: 1 }));
  await page.getByLabel("Source", { exact: true }).fill(source);
  await page.getByRole("button", { name: "Choose playlist items" }).click();
  await page.getByRole("checkbox", { name: "3. Third" }).check();
  await page.getByRole("button", { name: "Use selection" }).click();
  await expect(page.getByText("1 playlist entry selected")).toBeVisible();
  await page.locator("#composer [type=submit]").click();
  await expect.poll(() => desktop.calls.at(-1)).toMatchObject({
    op: "enqueue", source, options: { playlist: true, playlist_items: "3" },
  });
});

test("selects multiple clip ranges with keyboard controls", async ({ page, desktop }) => {
  const source = "https://media.example.test/chapters";
  desktop.handlers.set("inspect", () => ({ title: "Chapter selections", duration: 45, formats: [] }));
  desktop.handlers.set("enqueue", () => ({ id: 1 }));
  await page.getByLabel("Source", { exact: true }).fill(source);
  await page.getByRole("button", { name: "Inspect formats" }).click();
  await page.getByRole("button", { name: "Choose clips" }).click();
  const start = page.locator("#clip-start");
  const end = page.locator("#clip-end");
  await end.press("Home");
  await end.press("ArrowRight");
  await page.getByRole("button", { name: "Add range" }).click();
  await start.press("ArrowRight");
  await start.press("ArrowRight");
  await end.press("End");
  await page.getByRole("button", { name: "Add range" }).click();
  await page.getByRole("button", { name: "Use clips" }).click();
  await expect(page.locator("#composer").getByRole("textbox", { name: /Clip ranges/ })).toHaveValue("00:00-00:02\n00:02-00:45");
  await page.locator("#composer [type=submit]").click();
  await expect.poll(() => desktop.calls.at(-1)).toMatchObject({
    op: "enqueue", source, options: { sections: ["*00:00-00:02", "*00:02-00:45"] },
  });
});

test("queues inspected video with an audio profile, recovers failure, and finds the file", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const source = "https://media.example.test/field-recording";
  const recording = { id: 5, job_id: 12, path: "/fixture/Movies/Field Recording.mp4" };
  const downloadError = "A job failed. Open its log for details.";
  const logLine = "ERROR: Fixture download failed";
  let logText = logLine;
  let failDownload;
  const activeDownload = new Promise(resolve => { failDownload = resolve; });

  state.profiles.push({ name: "Listening", options: { audio_format: "opus" } });
  handlers.set("inspect", () => ({
    title: "Field Recording",
    formats: [
      { format_id: "18", ext: "mp4", resolution: "640x360", vcodec: "avc1", acodec: "mp4a" },
      { format_id: "137", ext: "mp4", resolution: "1920x1080", vcodec: "avc1", acodec: "none" },
    ],
  }));
  handlers.set("enqueue", ({ source: queuedSource, options }) => {
    state.jobs.push(jobView(12, queuedSource, options));
    return { id: 12 };
  });
  handlers.set("run", async () => {
    const [entry] = state.jobs;
    entry.job.status = "running";
    entry.progress = 35;
    state.worker_active = true;
    await activeDownload;
    entry.job.status = "failed";
    entry.progress = null;
    state.worker_active = false;
    throw new Error(downloadError);
  });
  handlers.set("log", () => logText);
  handlers.set("retry", () => {
    state.jobs[0].job.status = "complete";
    state.media.push(recording);
  });
  handlers.set("open", () => {});
  handlers.set("reveal", () => {});

  const button = name => page.getByRole("button", { name, exact: true });
  const queue = page.getByRole("region", { name: "Queue" });
  await expect(button("Run queue")).toBeDisabled();
  await page.getByLabel("Source", { exact: true }).fill(source);
  await page.getByRole("combobox", { name: "Profile", exact: true }).selectOption("Listening");
  const inspect = button("Inspect formats");
  await inspect.press("Enter");
  const formats = page.getByRole("region", { name: "Available formats" });
  const formatTitle = formats.getByRole("heading", { name: "Field Recording" });
  await expect(formatTitle).toBeFocused();
  await formats.getByRole("button", { name: "Close", exact: true }).press("Enter");
  await expect(formats).toBeHidden();
  await expect(inspect).toBeFocused();
  await inspect.press("Enter");
  await expect(formatTitle).toBeFocused();
  await expect(formats.getByText("1920x1080 · mp4 · Format 137")).toBeVisible();
  await expect(formats.getByText("2 formats", { exact: true })).toBeVisible();
  await button("Use 137").press("Enter");
  await expect(formats).toBeHidden();
  await expect(inspect).toBeFocused();
  await expect(page.getByText("Selected format 137")).toBeVisible();
  await button("Add to queue").click();
  await expect(queue.getByText(source, { exact: true })).toBeVisible();
  await expect(queue.getByText("Queued", { exact: true })).toBeVisible();
  await expect(page.getByLabel("Source", { exact: true })).toHaveValue("");
  expect(calls).toEqual([
    { op: "inspect", source, profile: "Listening" },
    { op: "inspect", source, profile: "Listening" },
    {
      op: "enqueue", source, profile: "Listening", disable_audio_extraction: true,
      options: expect.objectContaining({ format: "137+bestaudio/137" }),
    },
  ]);

  await button("Run queue").click();
  try {
    await expect(queue.getByText("Running · 35%", { exact: true })).toBeVisible();
    const progress = queue.getByRole("progressbar", { name: "Download progress for job 12" });
    await expect(progress).toHaveJSProperty("value", 35);
    const row = queue.locator('[data-status="running"]');
    const rowBounds = await row.boundingBox();
    const progressBounds = await progress.boundingBox();
    expect(progressBounds.width).toBeGreaterThan(rowBounds.width * 0.98);
    expect(progressBounds.height).toBeGreaterThan(rowBounds.height * 0.97);
    await expect(button("Run queue")).toBeDisabled();
  } finally {
    failDownload();
  }
  await expect(page.getByRole("status")).toHaveText(downloadError);
  await expect(queue.getByText("Failed", { exact: true })).toBeVisible();
  const viewLog = button("View log");
  await viewLog.press("Enter");
  const log = page.getByRole("region", { name: "Job 12 log" });
  await expect(log.getByRole("heading", { name: "Job 12 log" })).toBeFocused();
  await expect(log.getByText(logLine, { exact: true })).toBeVisible();
  logText = `${logLine}\nFixture log refreshed.`;
  const refreshLog = log.getByRole("button", { name: "Refresh log", exact: true });
  await refreshLog.press("Enter");
  await expect(log.getByText(/Fixture log refreshed\./)).toBeVisible();
  await expect(refreshLog).toBeFocused();
  await log.getByRole("button", { name: "Close", exact: true }).press("Enter");
  await expect(log).toBeHidden();
  await expect(viewLog).toBeFocused();

  await button("Retry").click();
  await expect(queue.getByText("Complete", { exact: true })).toBeVisible();
  await expect(queue.getByText("Field Recording.mp4", { exact: true })).toBeVisible();
  expect(calls.slice(-4)).toEqual([{ op: "run" }, { op: "log", id: 12 }, { op: "log", id: 12 }, { op: "retry", id: 12 }]);

  await button("Library").click();
  await expect(button("Library")).toHaveAttribute("aria-current", "page");
  const search = page.getByRole("searchbox", { name: "Search library" });
  await search.fill("nothing matches");
  await expect(page.getByText("No files match this search.")).toBeVisible();
  await expect(button("Open file")).toBeHidden();
  await search.fill("FIELD RECORDING");
  await expect(page.getByText("~/Movies/Field Recording.mp4", { exact: true })).toBeVisible();
  await button("Open file").click();
  await button("Show in Finder").click();
  await expect.poll(() => calls.slice(-2)).toEqual([{ op: "open", id: 5 }, { op: "reveal", id: 5 }]);
});

test("polls for queue and worker updates from outside the desktop app", async ({ page, desktop }) => {
  const { state, calls } = desktop;
  const queue = page.getByRole("region", { name: "Queue" });
  const runQueue = queue.getByRole("button", { name: "Run queue" });
  await expect(queue.getByText("No downloads yet")).toBeVisible();
  await expect(runQueue).toBeDisabled();

  // Simulate changes to the state returned by the engine, without a browser action or reload.
  const source = "https://media.example.test/queued-in-cli";
  const external = jobView(42, source);
  state.jobs.push(external);
  await expect(queue.getByText(source, { exact: true })).toBeVisible();
  await expect(runQueue).toBeEnabled();

  state.jobs.push(jobView(43, "https://media.example.test/waiting"));
  state.worker_active = true;
  external.job.status = "running";
  await expect(queue.getByText("Running", { exact: true })).toBeVisible();
  await expect(runQueue).toBeDisabled();

  state.worker_active = false;
  await expect(queue.getByText("Interrupted", { exact: true })).toBeVisible();
  await expect(queue.getByRole("button", { name: "Retry" })).toBeEnabled();
  await expect(runQueue).toBeEnabled();
  expect(calls).toEqual([]);
});

test("opening a job's files clears an earlier library search", async ({ page, desktop }) => {
  const { state, calls } = desktop;
  const entry = jobView(12, "https://media.example.test/playlist");
  entry.job.status = "complete";
  state.jobs.push(entry);
  state.media.push(
    { id: 1, job_id: 12, path: "/fixture/Movies/Track One.mp4" },
    { id: 2, job_id: 12, path: "/fixture/Movies/Track Two.mp4" },
  );

  const button = name => page.getByRole("button", { name, exact: true });
  await button("Library").click();
  await expect(page.getByText("Track One.mp4", { exact: true })).toBeVisible();
  const search = page.getByRole("searchbox", { name: "Search library" });
  await search.fill("nothing matches");
  await expect(page.getByText("No files match this search.")).toBeVisible();

  await button("Downloads").click();
  await button("View files").press("Enter");
  await expect(search).toHaveValue("");
  await expect(page.getByText("Track One.mp4", { exact: true })).toBeVisible();
  await expect(page.getByText("Track Two.mp4", { exact: true })).toBeVisible();
  await expect(search).toBeFocused();
  expect(calls).toEqual([]);
});

test("creates, edits, and applies a reusable download profile", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const destination = "/fixture/Clips";
  handlers.set("choose_directory", () => destination);
  handlers.set("profile_save", profile => { state.profiles = [profile]; });
  handlers.set("enqueue", ({ source, options, profile }) => {
    const saved = state.profiles.find(({ name }) => name === profile);
    state.jobs.push(jobView(1, source, { ...saved?.options, ...options }));
    return { id: 1 };
  });

  const button = name => page.getByRole("button", { name, exact: true });
  await button("Profiles").click();
  await button("New profile").press("Enter");
  await expect(page.getByLabel("Profile name")).toBeFocused();
  await button("Cancel").press("Enter");
  await expect(button("New profile")).toBeFocused();
  await button("New profile").click();
  await page.getByLabel("Profile name").fill("Clips");
  await button("Choose destination").click();
  await expect(page.getByText(destination, { exact: true })).toBeVisible();
  const container = page.getByRole("combobox", { name: "Container" });
  const clipRange = page.getByRole("textbox", { name: "Clip range" });
  await container.selectOption("mp4");
  await clipRange.fill("00:15-01:05");
  await button("Save profile").click();
  await expect(page.getByRole("status")).toHaveText("Profile saved.");
  await expect(button("New profile")).toBeFocused();

  await button("Edit profile").press("Enter");
  await expect(page.getByLabel("Profile name")).toBeFocused();
  await button("Cancel").press("Enter");
  await expect(button("Edit profile")).toBeFocused();
  await button("Edit profile").click();
  await expect(page.getByRole("heading", { name: "Edit Clips" })).toBeVisible();
  await expect(clipRange).toHaveValue("00:15-01:05");
  await expect(container).toHaveValue("mp4");
  await container.selectOption("webm");
  await button("Save profile").click();
  await expect(page.getByText("webm · ~/Clips")).toBeVisible();
  await expect(button("Edit profile")).toBeFocused();
  expect(calls.filter(({ op }) => op === "profile_save")).toEqual([
    { op: "profile_save", name: "Clips", options: expect.objectContaining({ container: "mp4", section: "*00:15-01:05", output_dir: destination }) },
    { op: "profile_save", name: "Clips", options: expect.objectContaining({ container: "webm", section: "*00:15-01:05", output_dir: destination }) },
  ]);

  await button("Downloads").click();
  await page.getByRole("combobox", { name: "Profile", exact: true }).selectOption("Clips");
  await page.getByLabel("Source", { exact: true }).fill("https://media.example.test/clips");
  await button("Add to queue").click();
  await expect(page.getByText("Job 1 · ~/Clips", { exact: true })).toBeVisible();
  expect(calls.at(-1)).toMatchObject({ op: "enqueue", profile: "Clips" });
  expect(calls.at(-1)).not.toHaveProperty("disable_audio_extraction");
});

test("resets a destination override in both downloads and saved profiles", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const source = "https://media.example.test/track";
  const override = "/fixture/Temporary";
  const profileDestination = "/fixture/Archive";
  state.profiles.push({ name: "Archive", options: { output_dir: profileDestination } });
  handlers.set("choose_directory", () => override);
  handlers.set("enqueue", () => ({ id: 1 }));
  handlers.set("profile_save", profile => { state.profiles = [profile]; });

  const downloads = page.locator("#composer");
  const chooseDestination = downloads.getByRole("button", { name: "Choose destination" });
  const resetDestination = downloads.getByRole("button", { name: "Reset destination" });
  await downloads.getByRole("combobox", { name: "Profile", exact: true }).selectOption("Archive");
  await expect(resetDestination).toBeHidden();
  await chooseDestination.click();
  await expect(downloads.getByText(override, { exact: true })).toBeVisible();
  await resetDestination.press("Enter");
  await expect(chooseDestination).toBeFocused();
  await expect(resetDestination).toBeHidden();
  await expect(downloads.getByText("Profile or default destination", { exact: true })).toBeVisible();

  await downloads.getByLabel("Source", { exact: true }).fill(source);
  await downloads.getByRole("button", { name: "Add to queue" }).click();
  await expect(page.getByRole("status")).toHaveText("Added to queue.");
  expect(calls.at(-1)).toMatchObject({ op: "enqueue", profile: "Archive", source });
  expect(calls.at(-1).options).not.toHaveProperty("output_dir");

  await page.getByRole("button", { name: "Profiles", exact: true }).click();
  await page.getByRole("button", { name: "Edit profile" }).click();
  const editor = page.locator("#profile-editor");
  await expect(editor.getByText(profileDestination, { exact: true })).toBeVisible();
  const resetProfileDestination = editor.getByRole("button", { name: "Reset destination" });
  await resetProfileDestination.press("Enter");
  await expect(editor.getByRole("button", { name: "Choose destination" })).toBeFocused();
  await expect(editor.getByText("Default destination", { exact: true })).toBeVisible();
  await expect(resetProfileDestination).toBeHidden();
  await editor.getByRole("button", { name: "Save profile" }).click();
  await expect(page.getByRole("status")).toHaveText("Profile saved.");
  expect(calls.at(-1)).toMatchObject({ op: "profile_save", name: "Archive" });
  expect(calls.at(-1).options).not.toHaveProperty("output_dir");
});

test("preserves a stored profile name and formats when editing another setting", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const name = " Imported ";
  state.profiles.push({ name, options: { audio_format: "aac", container: "mkv/mp4" } });
  handlers.set("profile_save", profile => { state.profiles = [profile]; });

  await page.getByRole("button", { name: "Profiles", exact: true }).click();
  await page.getByRole("button", { name: "Edit profile", exact: true }).click();
  await expect(page.getByRole("combobox", { name: "Audio extraction" })).toHaveValue("aac");
  await expect(page.getByRole("combobox", { name: "Container" })).toHaveValue("mkv/mp4");
  await page.getByRole("textbox", { name: "Rate limit" }).fill("2M");
  await page.getByRole("button", { name: "Save profile", exact: true }).click();
  await expect(page.getByRole("status")).toHaveText("Profile saved.");
  expect(calls).toEqual([
    { op: "profile_save", name, options: expect.objectContaining({ audio_format: "aac", container: "mkv/mp4", rate_limit: "2M" }) },
  ]);
});

test("adds, checks, and removes a subscription", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const source = "https://media.example.test/playlist";
  state.profiles.push({ name: "Listening", options: { audio_format: "opus" } });
  handlers.set("subscription_add", subscription => {
    state.subscriptions.push({ ...subscription, next_due: 0 });
  });
  handlers.set("subscription_run", () => { state.subscriptions[0].next_due = 2_000_000_000; });
  handlers.set("subscription_remove", () => { state.subscriptions = []; });

  const button = name => page.getByRole("button", { name, exact: true });
  const runDue = button("Check due sources");
  await button("Subscriptions").click();
  await expect(runDue).toBeDisabled();
  await page.getByLabel("Name", { exact: true }).fill("Weekly picks");
  await page.getByLabel("Source URL").fill(source);
  await page.getByLabel("Check interval in hours").fill("168");
  await page.getByRole("combobox", { name: "Profile", exact: true }).selectOption("Listening");
  await button("Add subscription").click();
  await expect(page.getByText(`${source} · Every 168h · Ready to check`)).toBeVisible();

  await button("Check now").click();
  await expect(page.getByText(/Every 168h · Next check/)).toBeVisible();
  await runDue.click();
  await button("Remove").click();
  await expect(page.getByText("No subscription sources yet.")).toBeVisible();
  await expect(runDue).toBeDisabled();
  expect(calls).toEqual([
    { op: "subscription_add", name: "Weekly picks", source, profile: "Listening", every_hours: 168 },
    { op: "subscription_run", name: "Weekly picks" },
    { op: "subscription_run" },
    { op: "subscription_remove", name: "Weekly picks" },
  ]);
});

test("requires enabling checks for a restored subscription", async ({ page, desktop }) => {
  const subscription = { name: "Restored feed", source: "https://media.example.test/feed", every_hours: 12, next_due: 0, enabled: false };
  desktop.state.auto_check_subscriptions = true;
  desktop.state.subscriptions = [subscription];
  desktop.handlers.set("subscription_active", ({ enabled }) => {
    subscription.enabled = enabled;
    subscription.next_due = 2_000_000_000;
  });
  desktop.handlers.set("subscription_run", () => {});
  await page.getByRole("button", { name: "Subscriptions" }).click();
  await expect(page.getByRole("button", { name: "Check now", exact: true })).toBeDisabled();
  await expect(page.getByRole("button", { name: "Check due sources", exact: true })).toBeDisabled();
  expect(desktop.calls).toEqual([]);
  await page.getByRole("button", { name: "Enable checks", exact: true }).click();
  await page.getByRole("button", { name: "Check now", exact: true }).click();
  expect(desktop.calls).toEqual([
    { op: "subscription_active", name: subscription.name, enabled: true },
    { op: "subscription_run", name: subscription.name },
  ]);
});
