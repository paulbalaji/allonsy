import { test, expect, jobView } from "./desktop.fixture.js";

test("queues inspected video with an audio profile, recovers failure, and finds the file", async ({ page, desktop }) => {
  const { state, handlers, calls } = desktop;
  const source = "https://media.example.test/field-recording";
  const recording = { id: 5, job_id: 12, path: "/fixture/Movies/Field Recording.mp4" };
  const downloadError = "A job failed. Open its log for details.";
  const logLine = "ERROR: Fixture download failed";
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
  handlers.set("log", () => logLine);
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
  await button("Inspect formats").click();
  const formats = page.getByRole("region", { name: "Available formats" });
  await expect(formats.getByRole("heading", { name: "Field Recording" })).toBeVisible();
  await expect(formats.getByText("1920x1080 · mp4 · Format 137")).toBeVisible();
  await expect(formats.getByText("2 formats", { exact: true })).toBeVisible();
  await button("Use 137").click();
  await expect(formats).toBeHidden();
  await expect(page.getByText("Selected format 137")).toBeVisible();
  await button("Add to queue").click();
  await expect(queue.getByText(source, { exact: true })).toBeVisible();
  await expect(queue.getByText("Queued", { exact: true })).toBeVisible();
  await expect(page.getByLabel("Source", { exact: true })).toHaveValue("");
  expect(calls).toEqual([
    { op: "inspect", source },
    {
      op: "enqueue", source, profile: "Listening", disable_audio_extraction: true,
      options: expect.objectContaining({ format: "137+bestaudio/137" }),
    },
  ]);

  await button("Run queue").click();
  try {
    await expect(queue.getByText("Running · 35%", { exact: true })).toBeVisible();
    await expect(queue.getByRole("progressbar", { name: "Download progress for job 12" })).toHaveJSProperty("value", 35);
    await expect(button("Run queue")).toBeDisabled();
  } finally {
    failDownload();
  }
  await expect(page.getByRole("status")).toHaveText(downloadError);
  await expect(queue.getByText("Failed", { exact: true })).toBeVisible();
  await button("View log").click();
  const log = page.getByRole("region", { name: "Job 12 log" });
  await expect(log.getByText(logLine, { exact: true })).toBeVisible();
  await log.getByRole("button", { name: "Close", exact: true }).click();
  await expect(log).toBeHidden();

  await button("Retry").click();
  await expect(queue.getByText("Complete", { exact: true })).toBeVisible();
  await expect(queue.getByText("Field Recording.mp4", { exact: true })).toBeVisible();
  expect(calls.slice(-3)).toEqual([{ op: "run" }, { op: "log", id: 12 }, { op: "retry", id: 12 }]);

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

  await button("Edit profile").click();
  await expect(page.getByRole("heading", { name: "Edit Clips" })).toBeVisible();
  await expect(clipRange).toHaveValue("00:15-01:05");
  await expect(container).toHaveValue("mp4");
  await container.selectOption("webm");
  await button("Save profile").click();
  await expect(page.getByText("webm · ~/Clips")).toBeVisible();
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
