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
  // Default view highlights small signed i64 signed32 multiply (0.56x = 1.80x faster).
  await ratio("0.56×");
  assert.equal(await page.locator(".win-card").count(), 4);
  assert.match(await page.locator(".cohort").innerText(), /cd7de1b/);

  async function checkChart(count, blip, gmp, monotonicY = true) {
    const lines = await page.locator(".axes polyline").evaluateAll(elements =>
      elements.map(line => [...line.points].map(({x,y}) => [x,y])));
    assert.equal(lines.length, 2, "expected two measured CPU-time series");
    for (const points of lines) {
      assert.equal(points.length, count);
      if (monotonicY) assert(points[0][1] > points.at(-1)[1]);
      assert(points.every(([x,y], i) => x>=0 && x<=100 && y>=0 && y<=100 &&
        (!i || x>points[i-1][0])));
    }
    assert.deepEqual(lines[0].map(p=>p[0]), lines[1].map(p=>p[0]));
    assert.deepEqual(await page.locator(".times strong").allTextContents(), [blip, gmp]);
    assert.match(await page.locator(".axis-name").innerText(), /log/i);
    assert.match(await page.locator(".readout").innerText(), /paired median/i);
    return lines;
  }

  // Tab 1: Small i64 (linear categorical X axis, includes promoted i128 cohorts).
  await checkChart(11, "4.29 ns", "7.71 ns", false);
  // Click headline card #2: Portable C GMP 128 B (0.34x = 2.92x faster).
  await page.locator(".win-card").nth(1).click();
  await ratio("0.34×");
  await checkChart(15, "202.47 ns", "592.22 ns");
  // Click headline card #3: Wire (limbs) 16 B (0.67x vs __gmpz_limbs_*).
  await page.locator(".win-card").nth(2).click();
  await ratio("0.67×");
  const wireLimbs = await checkChart(15, "29.15 ns", "43.69 ns");
  assert(wireLimbs[0][1][1] > wireLimbs[1][1][1]);
  assert(wireLimbs[0][14][1] < wireLimbs[1][14][1]);
  // Tab 4: Wire (std) mpz_import/export 8 B (0.53x).
  await page.locator(".tabs a").nth(3).click();
  await ratio("0.53×");
  await checkChart(15, "28.68 ns", "54.05 ns");
  // Tab 5: Off-grid widths (9..384 B vs __gmpz_limbs_*).
  await page.locator(".tabs a").nth(4).click();
  await ratio("0.70×");
  await checkChart(16, "31.26 ns", "45.05 ns");
  // Tab 6: InvMod vs GMP asm (0.56x at 16 B / 128-bit; 1.00x near parity at 32 B).
  await page.locator(".tabs a").nth(5).click();
  await ratio("0.56×");
  await checkChart(9, "274.44 ns", "495.27 ns");
  await page.locator(".dot").nth(2).click();
  await ratio("1.00×");
  assert.match(await page.locator(".change").innerText(), /Near parity/i);
  // Tab 7: Native mul vs GMP asm.
  await page.locator(".tabs a").nth(6).click();
  await ratio("1.91×");
  await checkChart(15, "14.72 ns", "7.73 ns");
  // Tab 8: Native div vs GMP asm (key: public).
  await page.locator(".tabs a").nth(7).click();
  await ratio("1.63×");
  await checkChart(12, "35.11 ns", "21.52 ns");
  // Secondary div-wire deep link.
  await page.goto(url + "#benchmarks/div-wire/0");
  await ratio("0.70×");
  await checkChart(12, "50.62 ns", "72.21 ns");
  // Verify legacy historical links (#benchmarks/small/0 and #benchmarks/fft/7) still work.
  await page.goto(url + "#benchmarks/small/0");
  await ratio("0.67×");
  const short = await checkChart(12, "25.38 ns", "30.22 ns");
  assert(short[0][11][0]-short[0][10][0]<0.01, "4096 and 4097 must be adjacent");
  await page.locator(".dot").nth(10).click();
  await ratio("3.28×");
  await page.goto(url + "#benchmarks/fft/0");
  await ratio("6.41×");
  await checkChart(8, "2.02 ms", "316.46 µs");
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

  // Calculator checks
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
  assert.equal(await fallback.locator("tbody tr").count(), 11);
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
