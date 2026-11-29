#!/usr/bin/env node
// make-dmg.mjs — wrap an .app in a "drag to Applications" disk image.
//
//   node scripts/make-dmg.mjs dist/Atbotify.app dist/Atbotify-1.2.0.dmg
//
// The image opens to a 660×400 Finder window: the app on the left, an Applications
// shortcut on the right, and builder/dmg-background.tiff behind them (an arrow and "Drag
// Atbotify into Applications"; drawn by builder/make-art.swift). Finder keeps that layout
// in the volume's .DS_Store, which only Finder writes, so it's set over AppleScript while
// the image is mounted read-write. That step is best-effort: if Finder can't be scripted
// (no automation permission, a runner without a session), the image still holds the app
// and the Applications link, in Finder's default layout.
//
// Signing and notarizing the image is release.mjs's job. Dependency-free: node plus
// hdiutil / osascript / plutil, which ship with macOS.
import { execFileSync, spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const BACKGROUND = join(ROOT, "builder/dmg-background.tiff");

// Window geometry, matching the background art: icon centres 190pt from the top.
const WIDTH = 660, HEIGHT = 400, TITLEBAR = 28;
const APP_AT = [180, 190], APPS_AT = [480, 190];

const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
const run = (cmd, args) => execFileSync(cmd, args, { stdio: ["ignore", "pipe", "inherit"], encoding: "utf8" });

/** hdiutil now and then fails with "Resource busy" on a fresh image; try a few times. */
function retry(what, fn, tries = 4) {
  for (let i = 1; ; i++) {
    try {
      return fn(i);
    } catch (e) {
      if (i >= tries) throw e;
      console.log(`    ${what} failed (attempt ${i}), retrying…`);
      sleep(2000 * i);
    }
  }
}

const LAYOUT = `
on run argv
  set volName to item 1 of argv
  set appName to item 2 of argv
  tell application "Finder"
    tell disk volName
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 120, ${200 + WIDTH}, ${120 + HEIGHT + TITLEBAR}}
      set opts to the icon view options of container window
      set arrangement of opts to not arranged
      set icon size of opts to 128
      set text size of opts to 13
      set background picture of opts to file ".background:background.tiff"
      set extension hidden of item appName to true
      set position of item appName of container window to {${APP_AT[0]}, ${APP_AT[1]}}
      set position of item "Applications" of container window to {${APPS_AT[0]}, ${APPS_AT[1]}}
      update without registering applications
      -- Finder only saves the window size after a reopen and a resize, so nudge it.
      close
      open
      delay 1
      set the bounds of container window to {200, 120, ${190 + WIDTH}, ${110 + HEIGHT + TITLEBAR}}
      delay 1
      set the bounds of container window to {200, 120, ${200 + WIDTH}, ${120 + HEIGHT + TITLEBAR}}
      delay 2
    end tell
  end tell
end run`;

export function makeDmg(app, out, { volname = basename(app, ".app") } = {}) {
  app = resolve(app);
  out = resolve(out);
  if (!existsSync(app)) throw new Error(`no app at ${app}`);
  if (!existsSync(BACKGROUND)) throw new Error(`missing ${BACKGROUND} (run: swift builder/make-art.swift)`);
  if (existsSync(`/Volumes/${volname}`)) throw new Error(`/Volumes/${volname} is already mounted; eject it first`);

  const work = mkdtempSync(join(tmpdir(), "atbot-dmg-"));
  const stage = join(work, "stage"), rw = join(work, "rw.dmg");
  const appName = basename(app);
  try {
    console.log(`==> stage ${appName} + Applications link`);
    mkdirSync(join(stage, ".background"), { recursive: true });
    run("ditto", [app, join(stage, appName)]); // ditto keeps the signature, staple and xattrs
    symlinkSync("/Applications", join(stage, "Applications"));
    cpSync(BACKGROUND, join(stage, ".background/background.tiff"));

    // Room for the app plus Finder's .DS_Store; the final image is compressed anyway.
    const kb = Number(run("du", ["-sk", stage]).split(/\s+/)[0]);
    const mb = Math.ceil(kb / 1024) + 20;
    console.log(`==> create a ${mb} MB read-write image`);
    retry("hdiutil create", () =>
      run("hdiutil", ["create", "-ov", "-srcfolder", stage, "-volname", volname, "-fs", "HFS+", "-format", "UDRW", "-size", `${mb}m`, rw]));

    const plist = retry("hdiutil attach", () => run("hdiutil", ["attach", "-plist", "-readwrite", "-noverify", "-noautoopen", rw]));
    const info = JSON.parse(execFileSync("plutil", ["-convert", "json", "-r", "-o", "-", "-"], { input: plist, encoding: "utf8" }));
    const entities = info["system-entities"] ?? [];
    const mount = entities.find((e) => e["mount-point"])?.["mount-point"];
    const device = entities.map((e) => e["dev-entry"]).filter(Boolean).sort((a, b) => a.length - b.length)[0];
    if (!mount || !device) throw new Error("hdiutil attach gave no mount point");

    try {
      console.log(`==> lay out the Finder window (${mount})`);
      const r = spawnSync("osascript", ["-", volname, appName], { input: LAYOUT, encoding: "utf8", timeout: 90_000 });
      if (r.status === 0) {
        // Finder writes .DS_Store when the window closes; give it a moment to land.
        for (let i = 0; i < 20 && !existsSync(join(mount, ".DS_Store")); i++) sleep(500);
        if (!existsSync(join(mount, ".DS_Store"))) console.log("    (warning: Finder saved no .DS_Store; the layout may not stick)");
      } else {
        const why = r.error?.code === "ETIMEDOUT" ? "timed out" : (r.stderr || "").trim() || `exit ${r.status}`;
        console.log(`    (warning: couldn't script Finder, ${why}; the image keeps Finder's default layout)`);
      }
      rmSync(join(mount, ".fseventsd"), { recursive: true, force: true });
      run("sync", []);
    } finally {
      retry("hdiutil detach", (i) => run("hdiutil", ["detach", device, ...(i >= 3 ? ["-force"] : [])]), 5);
    }

    console.log(`==> compress -> ${out}`);
    rmSync(out, { force: true });
    retry("hdiutil convert", () => run("hdiutil", ["convert", rw, "-format", "UDZO", "-imagekey", "zlib-level=9", "-o", out]));
    return out;
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const [app, out] = process.argv.slice(2);
  if (!app || !out) {
    console.error("usage: node scripts/make-dmg.mjs <path/to/App.app> <out.dmg>");
    process.exit(2);
  }
  try {
    console.log(`✓ ${makeDmg(app, out)}`);
  } catch (e) {
    console.error(`✗ ${e.message}`);
    process.exit(1);
  }
}
