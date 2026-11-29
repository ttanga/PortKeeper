import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium } from "playwright-core";

test("browser login, IPv4/IPv6 grants, audit and automation permissions", async () => {
  const { PORTKEEPER_TEST_ORIGIN: origin, PORTKEEPER_TEST_SPKI: spki, PORTKEEPER_TEST_CHROME: executablePath } = process.env;
  assert.equal(new URL(origin).hostname, "127.0.0.1");
  assert.match(spki, /^[A-Za-z0-9+/]{43}=$/);
  const browser = await chromium.launch({
    executablePath,
    args: [`--ignore-certificate-errors-spki-list=${spki}`, "--disable-background-networking"],
  });
  try {
    const page = await browser.newPage({ acceptDownloads: true });
    page.setDefaultTimeout(7000);
    await page.route("**/*", route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
    page.on("dialog", dialog => dialog.accept());
    await page.goto(origin);
    await page.getByLabel("Пароль").fill("local-browser-fixture");
    await page.getByRole("button", { name: "Войти", exact: true }).click();

    await page.getByRole("button", { name: "Open for another IP" }).first().click();
    await page.getByLabel("Target IP").fill("192.0.2.0/24");
    await page.getByRole("button", { name: "Open access" }).click();
    await page.getByRole("alert").filter({ hasText: "Enter one IPv4 or IPv6 address." }).waitFor();

    for (const ip of ["192.0.2.42", "2001:db8::42"]) {
      await page.getByLabel("Target IP").fill(ip);
      await page.getByLabel("Duration").selectOption("1");
      await page.getByLabel("Comment").fill("browser acceptance");
      await page.getByRole("button", { name: "Open access" }).click();
      await page.getByText(ip, { exact: true }).waitFor();
    }
    const v6 = page.getByRole("listitem").filter({ hasText: "2001:db8::42" });
    await v6.getByRole("button", { name: "Renew" }).click();
    await page.getByRole("status").filter({ hasText: "Access expires" }).waitFor();
    await v6.getByRole("button", { name: "Revoke" }).click();
    await page.getByRole("status").filter({ hasText: "Temporary access revoked." }).waitFor();
    await v6.waitFor({ state: "detached" });

    await page.getByRole("button", { name: "Audit", exact: true }).click();
    await page.getByRole("listitem").filter({ hasText: "2001:db8::42" }).first().waitFor();
    await page.getByRole("button", { name: "Access Rules", exact: true }).click();
    await page.getByRole("button", { name: "Automation permissions", exact: true }).first().click();
    await page.getByLabel("Name", { exact: true }).fill("Browser fixture client");
    await page.getByRole("button", { name: "Add all current ports" }).click();
    await page.getByRole("button", { name: "Save client", exact: true }).click();
    await page.getByRole("heading", { name: "Save this secret now" }).waitFor();
    const downloaded = page.waitForEvent("download");
    await page.getByRole("button", { name: "Download curl config" }).click();
    assert.equal((await downloaded).suggestedFilename(), "portkeeper.curl");
    await page.getByRole("button", { name: "Hide secret" }).click();
    await page.getByRole("heading", { name: "Save this secret now" }).waitFor({ state: "detached" });

    const allowed = page.getByRole("group", { name: "Allowed clients" });
    await allowed.getByLabel("Browser fixture client", { exact: true }).uncheck();
    const saved = page.waitForResponse(response => response.request().method() === "PUT" &&
      response.url().endsWith("/clients") && response.ok());
    await allowed.getByRole("button", { name: "Save port permissions" }).click();
    await saved;
    const unchecked = page.getByRole("group", { name: "Allowed ports" }).getByRole("checkbox").first();
    await unchecked.locator("xpath=self::*[not(@checked)]").waitFor();

    await page.getByRole("button", { name: "Access Rules", exact: true }).click();
    assert.equal(await page.evaluate(async () => {
      const prior = await fetch("/api/config");
      const config = await prior.json();
      config.default_ttl = "12h";
      return (await fetch("/api/config", {
        method: "PUT",
        headers: { "Content-Type": "application/json", "X-PortKeeper-Request": "1", "If-Match": prior.headers.get("ETag") },
        body: JSON.stringify(config),
      })).status;
    }), 200);
    await page.getByRole("button", { name: "Сохранить конфигурацию", exact: true }).click();
    await page.getByText("configuration changed; reload before saving", { exact: false }).waitFor();

    await page.getByRole("button", { name: "Выйти" }).click();
    await page.getByRole("button", { name: "Войти", exact: true }).waitFor();
  } finally {
    await browser.close();
  }
});
