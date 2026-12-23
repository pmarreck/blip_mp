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
  // Default view highlights our 128 B portable C GMP win (0.34x = 2.9x faster).
  await ratio("0.34×");
  assert.equal(await page.locator(".win-card").count(), 4);
  // Each series must plot CPU time for BOTH methods.
  async function checkChart(count, blip, gmp) {
    const lines = await page.locator(".axes polyline").evaluateAll(elements =>
      elements.map(line => [...line.points].map(({x,y}) => [x,y])));
    assert.equal(lines.length, 2, "expected two measured CPU-time series");
    for (const points of lines) {
      assert.equal(points.length,count);
      assert(points[0][1] > points.at(-1)[1]);
      assert(points.every(([x,y],i) => x>=0 && x<=100 && y>=0 && y<=100 &&
        (!i || x>points[i-1][0])));
    }
    assert.deepEqual(lines[0].map(p=>p[0]),lines[1].map(p=>p[0]));
    assert.deepEqual(await page.locator(".times strong").allTextContents(), [blip,gmp]);
    assert.match(await page.locator(".axis-name").innerText(), /log/i);
    assert.match(await page.locator(".readout").innerText(), /paired median/i);
    return lines;
  }
  await checkChart(15,"251.47 ns","659.38 ns");
  // Click headline win card #2: Wire multiply 16 B (0.35x vs GMP asm).
  await page.locator(".win-card").nth(1).click();
  await ratio("0.35×");
  const wire = await checkChart(15,"28.46 ns","80.91 ns");
  assert(wire[0][0][1]>wire[1][0][1]);
  assert(wire[0][14][1]<wire[1][14][1]);
  // Tab 3: Modular inverse vs GMP asm (0.57x at 16 B / 128-bit).
  await page.locator(".tabs a").nth(2).click();
  await ratio("0.57×");
  await checkChart(9,"320.08 ns","562.04 ns");
  // Tab 4: Wire division vs GMP asm (0.48x at 8 B).
  await page.locator(".tabs a").nth(3).click();
  await ratio("0.48×");
  await checkChart(12,"56.76 ns","118.77 ns");
  // Tab 5: Native multiply vs GMP asm.
  await page.locator(".tabs a").nth(4).click();
  await ratio("1.93×");
  await checkChart(15,"14.18 ns","7.44 ns");
  await page.locator(".steps a").first().click();
  await ratio("3.44×");
  await checkChart(15,"9.11 ms","2.65 ms");
  // Tab 6: Native division vs GMP asm (key: public).
  await page.locator(".tabs a").nth(5).click();
  await ratio("2.11×");
  await checkChart(12,"44.40 ns","21.34 ns");
  await page.locator(".steps a").first().click();
  await ratio("3.22×");
  await checkChart(12,"1.78 ms","554.23 µs");
  // Verify legacy historical links (#benchmarks/small/0 and #benchmarks/fft/7) still work.
  await page.goto(url + "#benchmarks/small/0");
  await ratio("0.67×");
  const short = await checkChart(12,"25.38 ns","30.22 ns");
  assert(short[0][11][0]-short[0][10][0]<0.01, "4096 and 4097 must be adjacent");
  await page.locator(".dot").nth(10).click();
  await ratio("3.28×");
  await page.goto(url + "#benchmarks/fft/0");
  await ratio("6.41×");
  await checkChart(8,"2.02 ms","316.46 µs");
  assert.match(await page.locator(".note").innerText(), /forced/i);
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
  assert.equal(await fallback.locator("tbody tr").count(), 15);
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
