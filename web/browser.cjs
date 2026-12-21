// Exercise the optimized artifact, including its inline Wasm and browser history.
const { chromium } = require(process.env.PLAYWRIGHT_CORE);
const assert = require("node:assert/strict");
const { pathToFileURL } = require("node:url");
const url = process.argv[2] || pathToFileURL("result-pages/README.html").href;

async function verify(browser) {
  const errors = [];
  const open = async (options = {}) => {
    const page = await browser.newPage(options);
    page.setDefaultTimeout(10000);
    page.on("pageerror", e => errors.push(e.message));
    page.on("console", m => { if (m.type() === "error") errors.push(m.text()); });
    return page;
  };
  const page = await open();
  const ratio = text => page.locator(".readout").getByText(text, {exact:true}).waitFor();
  const result = text => page.locator(".output").getByText(text, {exact:true}).waitFor();
  await page.goto(url);
  await result("305419896");
  assert.deepEqual(await page.locator(".bytes span").allTextContents(), ["84","78","56","34","12"]);
  await ratio("0.67×");
  await page.locator(".dot").nth(10).click();
  await ratio("3.28×");
  await page.locator(".tabs a").nth(1).click();
  await ratio("2.17×");
  await page.locator(".tabs a").last().press("Enter");
  await ratio("6.41×");
  await page.locator(".steps a").first().click();
  await ratio("5.83×");
  assert.equal(new URL(page.url()).hash, "#benchmarks/fft/7");
  await page.goBack();
  await ratio("6.41×");
  await page.goForward();
  await ratio("5.83×");
  await page.reload();
  await ratio("5.83×");
  await page.getByLabel("First integer").fill("-12345678901234567890");
  await page.getByLabel("Operation").selectOption("2");
  const second = page.getByLabel("Second integer");
  await second.fill("987654321");
  await second.press("Enter");
  await result("-12193263112482853211126352690");
  for (const invalid of ["1234x", "   " + "1".repeat(301)]) {
    await second.fill(invalid);
    await second.press("Enter");
    await page.locator(".error").waitFor();
    assert.equal(await page.locator(".decimal").count(), 0);
  }
  await page.getByText("Reset", {exact:true}).click();
  await result("305419896");
  await page.locator("summary").first().press("Enter");
  await page.locator("details[open]").waitFor();
  for (const width of [320, 375, 391, 768, 920, 1280, 3440, 320]) {
    await page.setViewportSize({width, height:1440});
    await page.evaluate(() => document.fonts.ready);
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width);
    const credit = page.getByRole("link", {name:"Berkeley Mono"});
    assert(await credit.isVisible());
    assert.equal(await credit.getAttribute("href"), "https://usgraphics.com/products/berkeley-mono");
    assert(await page.evaluate(() => [...document.querySelectorAll("a,button,summary,select")]
      .every(e => getComputedStyle(e).cursor === "pointer")));
  }
  const mobile = await open({hasTouch:true, isMobile:true, viewport:{width:320,height:640}});
  await mobile.goto(url + "#calculator");
  await mobile.getByText("127 + 1", {exact:true}).tap();
  await mobile.locator(".output").getByText("128", {exact:true}).waitFor();
  assert.deepEqual(await mobile.locator(".bytes span").allTextContents(), ["82","80","00"]);
  await mobile.getByText("0 − 129", {exact:true}).tap();
  await mobile.locator(".output").getByText("-129", {exact:true}).waitFor();
  const fallback = await open({javaScriptEnabled:false});
  await fallback.goto(url);
  assert.equal(await fallback.locator("tbody tr").count(), 12);
  await fallback.locator("#calculator").waitFor();
  const blocked = await open();
  await blocked.addInitScript(() => { window.WebAssembly = undefined; });
  await blocked.goto(url);
  await blocked.getByText(/WebAssembly is unavailable/).waitFor();
  await blocked.locator(".readout").waitFor();
  assert.deepEqual(errors, []);
  console.log("Browser checks passed at", url);
}

(async () => {
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM || chromium.executablePath()});
  try { await verify(browser); } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
