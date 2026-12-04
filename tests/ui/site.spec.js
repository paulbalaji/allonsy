import { test, expect } from "@playwright/test";
import { fileURLToPath } from "node:url";

for (const { platform, preferred, width, mobile } of [
  { platform: "MacIntel", preferred: "macos", width: 1280 },
  { platform: "Win32", preferred: "windows", width: 1280 },
  { platform: "Linux x86_64", preferred: "linux", width: 320 },
  { platform: "Linux aarch64", width: 390, mobile: true },
]) {
  test(`landing page offers direct downloads on ${platform}`, async ({ context, page }) => {
    const failed = [];
    page.on("pageerror", error => failed.push(error.message));
    page.on("response", response => { if (!response.ok()) failed.push(response.url()); });
    await context.route("https://allonsy.download/**", route => {
      const { pathname } = new URL(route.request().url());
      const path = fileURLToPath(new URL(`../../site/dist${pathname === "/" ? "/index.html" : pathname}`, import.meta.url));
      return route.fulfill({ path });
    });
    await page.addInitScript(({ platform, mobile }) => {
      Object.defineProperty(navigator, "platform", { value: platform });
      if (mobile) Object.defineProperty(navigator, "userAgent", { value: "Android" });
    }, { platform, mobile });
    await page.setViewportSize({ width, height: 740 });
    await page.goto("https://allonsy.download/");
    await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
    if (preferred) await expect(page.locator(".download-platform.preferred")).toHaveAttribute("data-platform", preferred);
    else await expect(page.locator(".download-platform.preferred")).toHaveCount(0);
    for (const [name, assetPath] of [
      ["macOS Apple Silicon", "latest/download/allonsy-macos-arm64.dmg"],
      ["macOS Intel", "latest/download/allonsy-macos-x86_64.dmg"],
      ["Windows x64", "download/v3.4.0/allonsy-windows-x86_64-setup.exe"],
      ["Linux x86-64", "download/v3.4.0/allonsy-linux-x86_64.tar.gz"],
    ]) {
      await expect(page.getByRole("link", { name: `Download for ${name}` })).toHaveAttribute("href", `https://github.com/paulbalaji/allonsy/releases/${assetPath}`);
    }
    await expect.poll(() => page.locator(".hero-shot img").evaluate(image => image.naturalWidth)).toBe(2180);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    await page.getByRole("link", { name: "Setup guide", exact: true }).click();
    await expect(page).toHaveURL(/#install$/);
    await expect(page.getByRole("heading", { name: "Open and set up." })).toBeVisible();
    expect(failed).toEqual([]);
  });
}
