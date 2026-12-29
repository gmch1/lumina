// Keep the user on the selected season and preserve vertical and horizontal
// positions across playback and detail views, including a virtualized catalog.
const { chromium } = require("playwright-core");
const assert = require("node:assert/strict");
const path = require("node:path");
const web = path.resolve(__dirname, "../../Sources/Lumina/Resources/Web");
const clip = path.resolve(
  __dirname,
  "../../android/app/src/androidTest/assets/test.mp4",
);

async function check(browser, width) {
  const p = await browser.newPage({
    viewport: { width, height: 810 },
    hasTouch: width < 900,
  });
  const errors = [];
  p.on("pageerror", e => errors.push(e.message));
  p.setDefaultTimeout(5000);
  const sources = Array.from({ length: 5 }, (_, i) => ({
    id: "s" + i,
    name: "媒体库" + i,
    kind: "SMB",
  }));
  const items = Array.from({ length: 200 }, (_, i) => ({
    id: String(i),
    sourceId: "s0",
    relativePath: "Album/2026/" + i + ".mp4",
    title: "测试 " + i,
    mediaKind: i < 6 ? "episode" : "movie",
    seriesKey: i < 6 ? "show" : null,
    episodeNumber: (i % 3) + 1,
    seasonNumber: i === 0 ? 0 : i < 3 ? 1 : 2,
    duration: 12,
    directPlayable: true,
    isInProgress: i === 1,
    playbackPosition: i === 1 ? 4 : 0,
  }));
  const library = {
    sources,
    allItems: items,
    movieIds: items.slice(6).map((i) => i.id),
    continueWatchingIds: ["1"],
    recentlyAddedIds: ["7", "8", "9"],
    series: [
      {
        id: "show",
        title: "两季剧集",
        episodeIds: ["0", "1", "2", "3", "4", "5"],
        seasons: [0, 1, 2],
        nextUpId: "1",
      },
    ],
  };
  await p.route("**/*", (r) => {
    const url = new URL(r.request().url()).pathname;
    if (url === "/api/info")
      return r.fulfill({ json: { castEnabled: true, castActiveTitle: "正在投屏的影片" } });
    if (url.endsWith("/library")) return r.fulfill({ json: library });
    if (url.endsWith(".mp4")) return r.fulfill({ path: clip });
    if (url.startsWith("/api/")) return r.fulfill({ json: {} });
    return r.fulfill({
      path: path.join(
        web,
        url.startsWith("/assets/") ? path.basename(url) : "index.html",
      ),
    });
  });
  const scroll = () => p.locator("#content").evaluate((el) => el.scrollTop);
  const settle = () =>
    p.evaluate(
      () =>
        new Promise((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
        ),
    );
  await p.goto("http://localhost/");
  await p.waitForSelector(".resume-banner");
  if (width <= 390) {
    const play = p.locator(".resume-banner .btn-primary");
    const box = await play.boundingBox();
    await p.tap(".resume-banner [data-more-id]");
    await p.waitForSelector(".menu-scrim");
    await p.touchscreen.tap(box.x + box.width / 2, box.y + box.height / 2);
    await p.waitForSelector(".menu-scrim", {state:"detached"});
    await settle();
    assert.equal(await p.locator("video").count(), 0);
  }
  if (width < 900) {
    await p.click("[data-tab=library]");
    await p.waitForSelector("[data-open-source=s4]");
    await p.click("[data-open-source=s0]");
    await p.waitForSelector("#webCastPill");
    for (const focused of [false,true]) {
      if (focused) await p.focus("#searchInput");
      await settle();
      assert((await p.locator("#pageTitle").boundingBox()).width >= 40);
    }
    await p.locator("#searchInput").blur();
    await p.click("#pageTitle button");
    await p.waitForSelector("[data-open-source=s4]");
    await p.click("[data-tab=home]");
    await p.click("[data-tab=favorites]");
    await p.locator(".list-switch button").nth(1).click();
    await p.click("#pageTitle button");
    await p.waitForSelector(".resume-banner");
    await p.click("[data-tab=search]");
    assert(
      await p
        .locator("#searchInput")
        .evaluate((el) => el === document.activeElement),
    );
  }
  const show = p.locator("[data-series-id=show]").first();
  const shelf = p.locator("[data-shelf=movies] .shelf");
  await shelf.evaluate((el) => {
    el.scrollLeft = 800;
  });
  await show.scrollIntoViewIfNeeded();
  await settle();
  const y = await scroll();
  assert(y > 0);
  await show.click();
  await p.click('[data-season="0"]');
  await p.waitForURL("**/series/show?s=0");
  assert.equal(await p.locator(".hero .btn-primary").getAttribute("data-play-id"), "0");
  assert.equal(await p.innerText(".section-count"), "共 1 集");
  await p.click('[data-season="2"]');
  assert.equal(
    await p.locator(".hero .btn-primary").getAttribute("data-play-id"),
    "3",
  );
  await p.click(".hero .btn-primary");
  await p.waitForURL("**/watch/3");
  await p.click("#closePlayerBtn");
  await p.waitForSelector('[data-season="2"].active');
  await p.click("#pageTitle button");
  await p.waitForSelector(".resume-banner");
  await settle();
  assert.equal(await scroll(), y);
  assert.equal(await shelf.evaluate((el) => el.scrollLeft), 800);
  await p.click("[data-section=movies]");
  await p.selectOption("[aria-label=排序]", "name");
  await p.selectOption("[aria-label=观看状态]", "unwatched");
  await p.locator("#content").evaluate((el) => {
    el.scrollTop = 1500;
  });
  await settle();
  await p.locator(".grid .card").evaluateAll((nodes) =>
    nodes
      .find((el) => {
        const top = el.getBoundingClientRect().top;
        return top > 220 && top < 570;
      })
      .click(),
  );
  await p.click("#closePlayerBtn");
  await p.waitForSelector("video", { state: "detached" });
  await settle();
  assert.equal(await scroll(), 1500);
  assert.equal(await p.inputValue("[aria-label=排序]"), "name");
  assert.equal(await p.inputValue("[aria-label=观看状态]"), "unwatched");
  // Unmount the grid completely, then restore the previous history entry.
  await p.click("#pageTitle button");
  await p.waitForSelector(".resume-banner");
  await p.goForward();
  await p.waitForSelector(".grid.windowed");
  await settle();
  assert.equal(await scroll(),1500);
  assert.equal(await p.inputValue("[aria-label=排序]"),"name");
  assert.equal(await p.inputValue("[aria-label=观看状态]"),"unwatched");
  if (width === 390) {
    await p.evaluate(()=>sessionStorage.setItem("lumina.web.private.token","test"));
    for (const list of ["favorites","later"]) {
      await p.goto("http://localhost/private/browse/"+list);
      await p.waitForSelector(".resume-banner");
      assert.equal(await p.locator(".list-switch").count(),0);
    }
    await p.click("[data-tab=library]");
    await p.click("[data-open-source=s0]");
    await p.click("[data-src-mode=folders]");
    await p.click('[data-folder-path="Album"]');
    await p.click('[data-folder-path="Album/2026"]');
    await p.click("#pageTitle button");
    await p.waitForSelector('[data-folder-path="Album/2026"]');
    await p.click("#pageTitle button");
    await p.waitForSelector('[data-folder-path="Album"]');
    await p.click("#pageTitle button");
    await p.click("[data-open-source=s0]");
    await p.waitForSelector('[data-folder-path="Album"]');
    assert.equal(p.url(),"http://localhost/private");
  }
  assert.deepEqual(errors,[]);
  await p.close();
  console.log("Navigation passed", width);
}
(async () => {
  const b = await chromium.launch({
    executablePath: process.env.CHROMIUM_PATH,
  });
  try {
    for (const w of [320, 390, 820, 1366]) await check(b, w);
  } finally {
    await b.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
