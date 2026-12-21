import { test, expect, jobView } from "./desktop.fixture.js";

test("sorts queue titles and current progress without changing execution order", async ({ page, desktop }) => {
  const first = jobView(1, "https://media.example.test/part-2");
  const last = jobView(2, "https://media.example.test/part-10");
  last.job.status = "running";
  last.progress = 65;
  desktop.state.jobs = [first, last];
  desktop.state.worker_active = true;
  const titles = page.locator("#jobs .item-title");
  const order = page.getByLabel("Queue display order");
  await expect(titles).toHaveText([last.job.sources[0], first.job.sources[0]]);
  await order.selectOption("title");
  await expect(titles).toHaveText([first.job.sources[0], last.job.sources[0]]);
  await order.selectOption("progress");
  await expect(titles).toHaveText([last.job.sources[0], first.job.sources[0]]);
  expect(desktop.calls).toEqual([]);
});

test("sorts subscriptions by name, source, interval and next check", async ({ page, desktop }) => {
  desktop.state.subscriptions = [
    { name: "Zine", source: "https://media.example.test/pending", every_hours: 12, next_due: 2_000_000_000 },
    { name: "Birds", source: "https://media.example.test/suspended", every_hours: 2, next_due: 0, enabled: false },
    { name: "Archive", source: "https://media.example.test/new", every_hours: 24, next_due: 0 },
  ];
  await page.getByRole("button", { name: "Subscriptions", exact: true }).click();
  const titles = page.locator("#subscription-list .item-title");
  const order = page.getByLabel("Subscription display order");
  await expect(titles).toHaveText(["Zine", "Birds", "Archive"]);
  await order.selectOption("name");
  await expect(titles).toHaveText(["Archive", "Birds", "Zine"]);
  await order.selectOption("source");
  await expect(titles).toHaveText(["Archive", "Zine", "Birds"]);
  await order.selectOption("interval");
  await expect(titles).toHaveText(["Birds", "Zine", "Archive"]);
  await order.selectOption("next");
  await expect(titles).toHaveText(["Archive", "Zine", "Birds"]);
  expect(desktop.calls).toEqual([]);
});

test("groups files by live modification day and keeps missing dates last", async ({ page, desktop }) => {
  const earlier = Date.UTC(2026, 6, 10, 12) / 1000;
  const later = Date.UTC(2026, 6, 12, 12) / 1000;
  const dateNames = await page.evaluate(timestamps => timestamps.map(seconds =>
    new Intl.DateTimeFormat(undefined, { dateStyle: "long" }).format(seconds * 1000)), [later, earlier]);
  desktop.state.media = [
    { id: 1, path: "/fixture/Latest.mkv" },
    { id: 2, path: "/fixture/Missing.mkv" },
    { id: 3, path: "/fixture/Earlier.mkv" },
  ];
  desktop.handlers.set("library_dates", () => [
    { id: 1, modified_at: later }, { id: 3, modified_at: earlier },
    ...(desktop.state.media.some(file => file.id === 4) ? [{ id: 4, modified_at: later }] : []),
  ]);
  await page.getByRole("button", { name: "Library", exact: true }).click();
  const titles = page.locator("#media .item-title");
  const groups = page.locator("#media .library-group");
  await expect(titles).toHaveText(["Earlier.mkv", "Missing.mkv", "Latest.mkv"]);
  expect(desktop.calls).toEqual([]);
  await page.getByLabel("Group by").selectOption("date");
  await expect(groups).toHaveText([...dateNames, "Unknown date"]);
  await expect(titles).toHaveText(["Latest.mkv", "Earlier.mkv", "Missing.mkv"]);
  await page.getByRole("searchbox", { name: "Search library" }).fill("missing");
  await expect(groups).toHaveText(["Unknown date"]);
  expect(desktop.calls).toEqual([{ op: "library_dates" }]);
  await page.getByRole("searchbox", { name: "Search library" }).clear();

  desktop.state.media.push({ id: 4, path: "/fixture/New.mkv" });
  await expect(titles).toHaveText(["New.mkv", "Latest.mkv", "Earlier.mkv", "Missing.mkv"]);
  expect(desktop.calls).toEqual([{ op: "library_dates" }, { op: "library_dates" }]);
});

test("queue progress keeps library rows intact while file and source changes refresh them", async ({ page, desktop }) => {
  const view = jobView(7, "https://media.example.test/playlist");
  view.job.status = "running";
  desktop.state.worker_active = true;
  desktop.state.jobs = [view];
  const file = { id: 1, job_id: 7, path: "/fixture/Track.mkv" };
  desktop.state.media = [file];
  await page.getByRole("button", { name: "Library", exact: true }).click();
  const favorite = page.getByRole("button", { name: "Add favorite" });
  await expect(favorite).toBeVisible();
  const original = await favorite.elementHandle();

  view.progress = 42;
  await expect(page.locator("#jobs progress")).toHaveJSProperty("value", 42);
  expect(await original.evaluate(button => button.isConnected)).toBe(true);

  file.favorite = true;
  await expect(page.getByRole("button", { name: "Remove favorite" })).toBeVisible();
  await page.getByLabel("Group by").selectOption("source");
  const heading = page.locator("#media .library-group");
  await expect(heading).toHaveText(view.job.sources[0]);
  const grouped = await heading.elementHandle();
  view.progress = 61;
  await expect(page.locator("#jobs progress")).toHaveJSProperty("value", 61);
  expect(await grouped.evaluate(node => node.isConnected)).toBe(true);

  view.job.sources[0] = "https://media.example.test/updated";
  await expect(heading).toHaveText(view.job.sources[0]);
  desktop.state.jobs = [];
  await expect(heading).toHaveText("Imported files");
});
