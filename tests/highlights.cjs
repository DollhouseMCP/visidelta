const fs = require("node:fs");
const path = require("node:path");
const assert = require("node:assert/strict");
const root = process.argv[2];
const routes = require(path.join(root, "routes.json"));
routes.push({ id: "h001", file: "info.html", route: "/info.html", old_route: "/about/" });
fs.writeFileSync(path.join(root, "routes.json"), JSON.stringify(routes));
fs.writeFileSync(path.join(root, "new/panel.html"), `<!doctype html>
  <div id="mask" style="overflow: hidden; width: 120px; border: 3px solid">
    <div id="panel" style="overflow: auto; width: 180px; height: 80px; border: 4px solid">
      <div style="margin-top: 40px; height: 60px">Changed</div>
      <div style="height: 140px"></div>
    </div>
  </div>`);

// Runs in the generated viewer. Check the actual marker boxes, including
// CSS and alignment, not just the button state or the numbers in the bar.
async function checkHighlights() {
  const byId = id => document.getElementById(id);
  const click = id => byId(id).click();
  const meta = () => byId("diffMeta").textContent;
  const count = selector => document.querySelectorAll(selector).length;
  const check = (condition, message) => {
    if (!condition) throw new Error(message + " (counts: " + meta() + ")");
  };
  async function until(condition, message) {
    for (let i = 0; i < 150; i++) {
      if (condition()) return;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    check(false, message);
  }
  function marked(frame, selector, kind) {
    const target = frame.contentDocument?.querySelector(selector);
    if (!target) return false;
    const box = target.getBoundingClientRect();
    const pane = frame.getBoundingClientRect();
    return [...frame.nextElementSibling.querySelectorAll(".rsd-" + kind + "-hl")].some(marker => {
      const rect = marker.getBoundingClientRect();
      const style = getComputedStyle(marker);
      return rect.width > 0 && rect.height > 0 && style.pointerEvents === "none" &&
        style.visibility === "visible" && style.backgroundColor !== "rgba(0, 0, 0, 0)" &&
        Math.abs(rect.left - pane.left - box.left) < 1 && Math.abs(rect.top - pane.top - box.top) < 1 &&
        Math.abs(rect.width - box.width) < 1 && Math.abs(rect.height - box.height) < 1;
    });
  }

  await until(() => meta() === "+3 / -2 / ~1", "Unexpected initial diff");
  // The first route replaces the placeholder frames after routes.json loads.
  let old = byId("oldFrame");
  let current = byId("newFrame");
  check(!count(".highlights > div"), "Highlights should start off");
  click("highlightBtn");
  await until(() => marked(old, "header", "del") && marked(current, "h1", "add"), "Missing replacement");
  check(marked(old, "p", "del") && marked(current, "p", "add"), "Lost one-word edit");
  check(!count(".rsd-move-hl"), "Moved defaults off");
  check(!old.contentDocument.querySelector("style, [class*=rsd-]"), "Site DOM modified");
  check(old.contentDocument.querySelector("img").src === new URL("./old/logo.svg", location.href).href,
    "Incorrect subpath asset rewrite");
  check(old.contentWindow.getComputedStyle(old.contentDocument.querySelector("header")).zIndex === "2147483647",
    "Same-origin stylesheet failed to load");
  const logo = current.contentDocument.querySelector("img");
  logo.src = "./logo.svg?v=2";
  await until(() => marked(current, "img", "add") && marked(old, "img", "del"), "Image URL change");
  logo.src = "./logo.svg";
  await until(() => meta() === "+3 / -2 / ~1", "Unchanged images should match");
  click("moveBtn");
  check(count(".rsd-move-hl") === 2, "Missing moved pair");
  click("addBtn");
  check(!count(".rsd-add-hl") && count(".rsd-del-hl"), "Additions filter");
  click("delBtn");
  check(!count(".rsd-del-hl") && count(".rsd-move-hl"), "Deletions filter");
  click("moveBtn");
  click("addBtn");
  click("delBtn");
  click("newBtn");
  await until(() => marked(current, "p", "add"), "Single-pane resize");
  click("splitBtn");
  current.contentDocument.querySelector("footer").scrollIntoView();
  await until(() => marked(current, "footer", "add") && !marked(current, "h1", "add"), "Scroll");

  // Deleting the first A leaves B and the second A in their original order.
  click("moveBtn");
  old.contentDocument.body.innerHTML = "<p>A</p><p>B</p><p>A</p>";
  current.contentDocument.body.innerHTML = "<p>B</p><p>A</p>";
  await until(() => meta() === "+0 / -1 / ~0", "Spurious changes after deleting a duplicate");
  check(count(".highlights > div") === 1 && marked(old, "p:first-child", "del"),
    "Only the first A should be marked as deleted");
  click("moveBtn");
  click("highlightBtn");
  check(!count(".highlights > div"), "Markers left after toggle off");

  click("nextBtn");
  old = byId("oldFrame");
  current = byId("newFrame");
  click("highlightBtn"); // Before either navigation can finish.
  check(!count(".highlights > div"), "Stale markers during navigation");
  await until(() => marked(old, "button", "del") && marked(current, "button", "add"), "Permalink change");
  check(meta() === "+1 / -1 / ~0", "Stale counts");
  current.contentDocument.body.appendChild(current.contentDocument.createElement("p")).textContent = "Late";
  await until(() => marked(current, "p", "add"), "Late-rendered text");
  const previous = current.contentDocument;
  current.src = current.src;
  await until(() => previous !== current.contentDocument && meta() === "+1 / -1 / ~0" &&
    marked(current, "button", "add"), "Iframe reload");

  const link = current.contentDocument.querySelector("a");
  link.href = "./panel.html";
  link.click();
  await until(() => current.contentDocument?.getElementById("panel") && meta() === "+1 / -3 / ~0",
    "Same-origin link did not reconnect highlights");
  const panel = current.contentDocument.getElementById("panel");
  const mask = current.contentDocument.getElementById("mask");
  function clipped(top, height) {
    const markers = current.nextElementSibling.querySelectorAll(".rsd-add-hl");
    if (markers.length !== 1) return false;
    const rect = markers[0].getBoundingClientRect();
    const pane = current.getBoundingClientRect();
    const box = panel.getBoundingClientRect();
    return Math.abs(rect.left - pane.left - box.left - panel.clientLeft) < 1 &&
      Math.abs(rect.right - pane.left - mask.getBoundingClientRect().left - mask.clientLeft - mask.clientWidth) < 1 &&
      Math.abs(rect.top - pane.top - box.top - panel.clientTop - top) < 1 &&
      Math.abs(rect.height - height) < 1;
  }
  await until(() => clipped(40, 40), "Marker escaped nested clip before scroll");
  panel.scrollTop = 70;
  await until(() => clipped(0, 30), "Marker escaped nested clip after scroll");
  panel.scrollTop = 99;
  await until(() => clipped(0, 1), "Marker grew beyond one visible pixel");
  panel.scrollTop = 120;
  await until(() => !count(".rsd-add-hl"), "Fully clipped marker still visible");
  const fixed = panel.appendChild(current.contentDocument.createElement("div"));
  fixed.id = "fixed";
  fixed.style.cssText = "position: fixed; top: 300px; left: 10px";
  fixed.textContent = "Fixed";
  await until(() => meta() === "+2 / -3 / ~0" && marked(current, "#fixed", "add"),
    "Missing viewport-fixed addition after navigation");
  panel.style.transform = "translateZ(0)";
  await until(() => !count(".rsd-add-hl"), "Fixed descendant escaped its transformed container");

  click("prevBtn");
  click("nextBtn");
  click("prevBtn");
  current = byId("newFrame");
  await until(() => meta() === "+3 / -2 / ~1" && marked(current, "h1", "add"), "Rapid route changes");
}

async function run() {
  const { chromium } = require("playwright-core");
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    for (const base of ["http://127.0.0.1:4310/", "https://example.test/website-visidelta-preview/website/feat-35/52465639454-1/"]) {
      const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
      const errors = [];
      page.on("pageerror", error => errors.push(error.message));
      page.on("console", msg => { if (msg.type() === "error") errors.push(msg.text()); });
      // Serve only local fixture files, at both origins. No live network.
      await page.route("**/*", route => {
        const url = route.request().url();
        assert.ok(url.startsWith(base), url);
        const file = url.slice(base.length).split("?")[0];
        return route.fulfill({ path: path.join(root, file, file.endsWith("/") ? "index.html" : "") });
      });
      await page.goto(base + "viewer.html");
      await page.evaluate(checkHighlights);
      // An opaque document must clear both layers without trying to
      // read its DOM. Returning to the same origin should reconnect.
      await page.evaluate(() => { document.getElementById("newFrame").src = "data:text/html,other"; });
      await page.waitForFunction(() => document.getElementById("diffMeta").textContent.includes("same-origin"));
      assert.equal(await page.locator(".highlights > div").count(), 0);
      await page.click("#nextBtn");
      await page.waitForSelector(".rsd-add-hl");
      assert.deepEqual(errors, []);
      await page.close();
      console.log("Highlight tests passed at " + base);
    }
  } finally {
    await browser.close();
  }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
