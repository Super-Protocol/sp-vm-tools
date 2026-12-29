// LIVE_HTTPS=1 exercises the actual site. Default runs isolate Phase 2 with a seeded root.
// The service worker performs Phase 2, including actual WASM and collateral requests.
const { chromium } = require("playwright-core");
const fs = require("node:fs"),
  crypto = require("node:crypto"),
  assert = require("node:assert/strict");
const read = (f) => fs.readFileSync(f, "utf8").trim();
const ext = process.env.EXTENSION;
const live = process.env.LIVE_HTTPS === "1";
const sitePort = Number(process.env.SITE_PORT || 443);
assert(Number.isInteger(sitePort) && sitePort > 0 && sitePort <= 65535);
(async () => {
  const c = await chromium.launchPersistentContext(
    process.cwd() + "/browser/profile",
    {
      executablePath: process.env.CHROME,
      headless: true,
      args: [
        "--disable-extensions-except=" + ext,
        "--load-extension=" + ext,
        "--no-proxy-server",
        live
          ? `--host-resolver-rules=MAP *.test 127.0.0.1:${sitePort}, MAP * ~NOTFOUND, EXCLUDE 127.0.0.1`
          : "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
        "--disable-background-networking",
      ],
    },
  );
  try {
    const w =
      c.serviceWorkers()[0] ||
      (await c.waitForEvent("serviceworker", { timeout: 15000 }));
    const update = (ports) =>
      w.evaluate(
        async ([p, k]) =>
          chrome.storage.local.set({
            "settings:pccsUrl": "https://127.0.0.1:" + p,
            "settings:kdsUrl": "https://127.0.0.1:" + k,
          }),
        ports,
      );
    await update([
      read("pccs.port"),
      read(process.env.KDS_PORT_FILE || "offline.port"),
    ]);
    const v = await w.evaluate(
      async ({ vm, bios }) => {
        const db = await new Promise((ok, fail) => {
          const req = indexedDB.open("sp-attestation-cache", 2);
          req.onupgradeneeded = () => {
            for (const t of [
              "assetUrl",
              "asset",
              "ovmf",
              "vcek",
              "chain",
              "crl",
            ])
              req.result.createObjectStore(t, { keyPath: "key" });
          };
          req.onsuccess = () => ok(req.result);
          req.onerror = () => fail(req.error);
        });
        const info = JSON.parse(vm);
        for (const [name, key, value] of [
          ["asset", info.image.prefix, new TextEncoder().encode(vm)],
          ["ovmf", info.bios_amd.sha256, Uint8Array.fromBase64(bios)],
        ]) {
          const tx = db.transaction(name, "readwrite");
          tx.objectStore(name).put({
            key,
            value: value.buffer,
            ts: Date.now(),
            expiresAt: null,
          });
          await new Promise((ok, fail) => {
            tx.oncomplete = ok;
            tx.onerror = fail;
          });
        }
        db.close();
        return chrome.runtime.id;
      },
      {
        vm: read("vm.json"),
        bios: fs.readFileSync("OVMF_AMD.fd").toString("base64"),
      },
    );
    assert(v);
    for (const name of process.argv.slice(2)) {
      const pem = read(name + ".pem"),
        id = new crypto.X509Certificate(pem).fingerprint256;
      const host = name + ".test";
      if (live) {
        await w.evaluate(async (host) => {
          const keys = Object.keys(await chrome.storage.local.get(null));
          await chrome.storage.local.remove(
            keys.filter(
              (k) => k === "check:" + host || k.startsWith("tee:v5:"),
            ),
          );
        }, host);
      } else {
        await w.evaluate(
          ({ host, id, pem }) =>
            chrome.storage.local.set({
              ["check:" + host]: {
                hostname: host,
                checkedAt: new Date().toISOString(),
                result: {
                  ok: true,
                  matchedRoot: { fingerprint: id },
                  rootCertificatePem: pem,
                },
              },
            }),
          { host, id, pem },
        );
      }
      const page = await c.newPage();
      if (!live)
        await page.route("https://" + host + "/**", (r) =>
          r.fulfill({ body: "isolated test" }),
        );
      await page.goto("https://" + host + "/");
      let lookup = id;
      if (live) {
        let checked;
        for (let i = 0; i < 60 && !checked; i++) {
          await page.waitForTimeout(500);
          checked = await w.evaluate(
            async (host) =>
              (await chrome.storage.local.get("check:" + host))["check:" + host]
                ?.result,
            host,
          );
        }
        assert.equal(
          checked?.ok,
          true,
          "Live swarm-evidence HTTPS verification failed",
        );
        assert.equal(
          new crypto.X509Certificate(checked.rootCertificatePem).fingerprint256,
          id,
        );
        lookup = checked.matchedRoot.fingerprint;
      }
      let result;
      for (let i = 0; i < 60 && !result; i++) {
        await page.waitForTimeout(500);
        result = await w.evaluate(
          async (id) =>
            (await chrome.storage.local.get("tee:v5:" + id))["tee:v5:" + id]
              ?.evidence,
          lookup,
        );
      }
      console.log(
        name,
        JSON.stringify({
          ok: result?.ok,
          error: result?.error?.slice(0, 160),
          kind: result?.details?.kind,
          trust: result?.details?.mrEnclaveTrusted,
          binding: result?.reportDataBinding?.matches,
          revocation: result?.details?.result?.certChainRevocationStatusOk,
        }),
      );
      if (process.env.EXPECT_ERROR)
        assert(
          !result?.ok &&
            new RegExp(process.env.EXPECT_ERROR, "i").test(result?.error || ""),
        );
      else if (
        !result?.ok ||
        !result.details.result.certChainRevocationStatusOk ||
        !result.reportDataBinding?.matches
      )
        process.exitCode = 1;
      await page.close();
    }
    await update([read("pccs.port"), read("online.port")]);
    await new Promise((r) => setTimeout(r, 500));
    assert(
      await w.evaluate(
        async () =>
          !Object.keys(await chrome.storage.local.get(null)).some((k) =>
            k.startsWith("tee:v5:"),
          ),
      ),
    );
    console.log("Settings invalidated the evidence cache");
  } finally {
    await c.close();
  }
})().catch((e) => {
  console.error(e.message.slice(0, 300));
  process.exitCode = 1;
});
