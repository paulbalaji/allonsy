import { test as base, expect } from "@playwright/test";
import { fileURLToPath } from "node:url";

const defaultSetup = () => ({ platform: "macos", manager_available: true, missing: [] });

const resources = new Map([
  ["/index.html", "index.html"],
  ["/app.js", "app.js"],
  ["/qrcodegen-v1.8.0-es6.js", "assets/qrcodegen-v1.8.0-es6.js"],
  ["/transfer.js", "assets/transfer.js"],
  ["/app.css", "app.css"],
  ["/brand.css", "assets/brand.css"],
  ["/allonsy-mark.png", "assets/allonsy-mark.png"],
  ["/navigation-icons.png", "assets/navigation-icons.png"],
  ["/doto-allonsy.woff2", "assets/doto-allonsy.woff2"],
  ["/space-mono-regular.woff2", "assets/space-mono-regular.woff2"],
]);

export function jobView(id, source, options = {}) {
  return { job: { id, sources: [source], options, status: "queued" }, progress: null };
}

export const test = base.extend({
  desktopOrigin: ["https://allonsy.test", { option: true }],
  desktop: async ({ context, page, desktopOrigin }, use) => {
    const state = {
      jobs: [], media: [], profiles: [], subscriptions: [], worker_active: false,
      home: "/fixture", destination: "/fixture/Movies",
    };
    const handlers = new Map([
      ["setup_status", defaultSetup],
      ["playback_details", () => ({ position_ms: 0, bookmarks: [] })],
      ["playback_position", () => null],
    ]);
    const calls = [];
    const errors = [];

    page.on("pageerror", error => errors.push(error.message));
    // Supply the bundled resources at their in-app paths without a server or network requests.
    await context.route("**/*", async route => {
      const { origin, pathname, protocol } = new URL(route.request().url());
      if (origin === desktopOrigin && protocol === "blob:") return route.continue();
      const resource = origin === desktopOrigin && resources.get(pathname);
      if (resource) {
        await route.fulfill({ path: fileURLToPath(new URL(`../../desktop/${resource}`, import.meta.url)) });
      } else {
        errors.push(`Unexpected resource: ${route.request().url()}`);
        await route.abort();
      }
    });
    // The native host returns engine JSON as a string and the directory-picker result as an object.
    await page.exposeFunction("allonsyTestRequest", async request => {
      const { op, ...payload } = request;
      if (op === "snapshot") return JSON.stringify({ ok: true, data: state });
      if (op === "clipboard_available") return { ok: true, data: true };
      if (op !== "setup_status" || handlers.get(op) !== defaultSetup) calls.push(request);
      const handler = handlers.get(op);
      if (!handler) {
        const message = `Unexpected bridge operation: ${op}`;
        errors.push(message);
        return JSON.stringify({ ok: false, message });
      }
      try {
        const response = { ok: true, data: (await handler(payload)) ?? null };
        return op === "choose_directory" ? response : JSON.stringify(response);
      } catch (error) {
        return JSON.stringify({ ok: false, message: error.message });
      }
    });
    await page.addInitScript(() => {
      window.webkit = { messageHandlers: { allonsy: { postMessage: window.allonsyTestRequest } } };
    });
    await page.goto(`${desktopOrigin}/index.html`);
    await expect(page.getByText("~/Movies", { exact: true })).toHaveAttribute("title", state.destination);

    await use({ state, handlers, calls });
    expect(errors).toEqual([]);
  },
});

export { expect };
