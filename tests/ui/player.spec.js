import { test, expect } from "./desktop.fixture.js";

const playerOrigin = "http://127.0.0.1:49152";
const token = "abcde012".repeat(4);
const endpoint = `${playerOrigin}/${token}/`;

test.use({ desktopOrigin: "http://127.0.0.1:49151" });

function wavFixture() {
  const samples = Buffer.alloc(32000);
  const header = Buffer.from("524946460000000057415645666d74201000000001000100401f0000803e0000020010006461746100000000", "hex");
  header.writeUInt32LE(samples.length + 36, 4);
  header.writeUInt32LE(samples.length, 40);
  return Buffer.concat([header, samples]);
}

test("the library player prepares, seeks, navigates, and closes its session", async ({ page, desktop }) => {
  const audio = wavFixture();
  let statusChecks = 0;
  let closes = 0;
  await page.route(`${endpoint}**`, async route => {
    const resource = route.request().url().slice(endpoint.length);
    const headers = { "Access-Control-Allow-Origin": "*" };
    if (resource === "status") {
      statusChecks += 1;
      await route.fulfill({ headers, json: { state: statusChecks === 1 ? "preparing" : "ready", subtitle: true } });
    } else if (resource === "media") {
      await route.fulfill({ headers, body: audio, contentType: "audio/wav" });
    } else if (resource === "captions.vtt") {
      await route.fulfill({ headers, body: "WEBVTT\n\n00:00:00.500 --> 00:00:01.000\nSample <b>caption</b>\n", contentType: "text/vtt" });
    } else {
      expect(resource).toBe("close");
      expect(route.request().method()).toBe("POST");
      closes += 1;
      await route.fulfill({ headers, status: 204 });
    }
  });
  desktop.state.media.push({ id: 31, path: "/fixture/session-one.wav" }, { id: 32, path: "/fixture/session-two.wav" });
  desktop.handlers.set("player_open", () => ({ endpoint }));
  desktop.handlers.set("library_metadata", () => ({ chapters: [{ start_time: "1.25", tags: { title: "Field notes" } }] }));
  await page.getByRole("button", { name: "Library" }).click();
  const play = page.locator("#media .row").filter({ hasText: "session-two.wav" }).getByRole("button", { name: "Play", exact: true });
  await play.click();
  const player = page.getByRole("region", { name: "session-two.wav" });
  await expect(player.getByRole("status")).toHaveText("Preparing playback…");
  const media = player.locator("video");
  await expect(media).toHaveAttribute("src", endpoint + "media");
  await expect(media.locator("track")).toHaveAttribute("src", endpoint + "captions.vtt");
  await expect.poll(() => media.evaluate(video => video.duration)).toBe(2);
  await media.evaluate(video => video.pause());
  await player.getByText("Chapters", { exact: true }).click();
  await player.getByRole("button", { name: /Field notes/ }).click();
  await expect.poll(() => media.evaluate(video => video.currentTime)).toBe(1.25);
  await player.getByText("Transcript", { exact: true }).click();
  await player.getByRole("button", { name: /Sample caption/ }).click();
  await expect.poll(() => media.evaluate(video => video.currentTime)).toBe(0.5);
  await expect(player.getByRole("button", { name: "Previous" })).toBeDisabled();
  await player.getByRole("button", { name: "Next" }).click();
  await expect(page.getByRole("region", { name: "session-one.wav" })).toBeVisible();
  await expect(page.getByRole("button", { name: /Sample caption/ })).toBeHidden();
  await expect.poll(() => closes).toBe(1);
  await page.getByRole("button", { name: "Close player" }).click();
  await expect(player).toBeHidden();
  await expect(page.locator('[data-control="play-31"]')).toBeFocused();
  await expect.poll(() => closes).toBe(2);
  expect(desktop.calls.filter(({ op }) => op === "player_open").map(({ id, transcode }) => [id, transcode]))
    .toEqual([[32, false], [31, false]]);
});

test("a decoder error requests one compatible preview and reports preparation failure", async ({ page, desktop }) => {
  let requests = 0;
  await page.route(`${endpoint}**`, async route => {
    const resource = route.request().url().slice(endpoint.length);
    const headers = { "Access-Control-Allow-Origin": "*" };
    if (resource === "status") {
      requests += 1;
      await route.fulfill({ headers, json: { state: requests === 1 ? "ready" : "failed" } });
    } else if (resource === "media") {
      await route.fulfill({ headers, contentType: "video/mp4", body: "unplayable contents" });
    } else {
      await route.fulfill({ headers, status: 204 });
    }
  });
  desktop.state.media.push({ id: 33, path: "/fixture/unsupported-codec.mkv" });
  desktop.handlers.set("player_open", () => ({ endpoint }));
  await page.getByRole("button", { name: "Library" }).click();
  await page.locator("#media").getByRole("button", { name: "Play", exact: true }).click();
  await expect(page.getByRole("region", { name: "unsupported-codec.mkv" }).getByRole("status"))
    .toHaveText("This file could not be prepared for playback. Open it in your system player.");
  expect(desktop.calls.filter(({ op }) => op === "player_open").map(({ transcode }) => transcode)).toEqual([false, true]);
  await expect(page.getByRole("button", { name: "Open file" })).toBeVisible();
});
