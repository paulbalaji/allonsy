import { test, expect } from "@playwright/test";
import { fileURLToPath } from "node:url";

test("landing page loads its assets and exposes install commands on a narrow screen", async ({ context, page }) => {
  const failed = [];
  page.on("pageerror", error => failed.push(error.message));
  page.on("response", response => { if (!response.ok()) failed.push(response.url()); });
  await context.route("https://allonsy.download/**", route => {
    const { pathname } = new URL(route.request().url());
    const path = fileURLToPath(new URL(`../../site/dist${pathname === "/" ? "/index.html" : pathname}`, import.meta.url));
    return route.fulfill({ path });
  });
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "clipboard", {
      value: { writeText: async text => { window.copiedCommands = text; } },
    });
  });
  await page.setViewportSize({ width: 320, height: 740 });
  await page.goto("https://allonsy.download/");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await expect.poll(() => page.locator(".hero-shot img").evaluate(image => image.naturalWidth)).toBe(2180);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(320);

  await page.getByRole("link", { name: "Get started", exact: true }).click();
  await expect(page).toHaveURL(/#install$/);
  for (const id of ["mac-commands", "desktop-commands"]) {
    await page.locator(`[data-copy="${id}"]`).click();
    const commands = await page.locator(`#${id}`).textContent();
    expect(await page.evaluate(() => window.copiedCommands)).toBe(commands);
  }
  expect(failed).toEqual([]);
});
