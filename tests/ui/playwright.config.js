import { defineConfig } from "@playwright/test";

export default defineConfig({
  forbidOnly: Boolean(process.env.CI),
  use: {
    browserName: "webkit",
    viewport: { width: 1090, height: 750 },
    trace: "retain-on-failure",
  },
});
