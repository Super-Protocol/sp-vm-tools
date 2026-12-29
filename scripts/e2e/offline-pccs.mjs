// Run in a private Linux network namespace with a prepopulated Intel PCCS.
import { spawn } from "node:child_process";
import { once } from "node:events";
import { networkInterfaces } from "node:os";
import { readFileSync as read, mkdtempSync } from "node:fs";
import assert from "node:assert/strict";
import { setTimeout as wait } from "node:timers/promises";
import net from "node:net";
import { createAttestationVerifier } from "@super-protocol/attestation-wasm/node";

assert.deepEqual(Object.keys(networkInterfaces()), ["lo"]);
const quote = Buffer.from(
  JSON.parse(read("fixture.json")).quoteBase64,
  "base64",
);
const verifier = await createAttestationVerifier();
const pem = read("pccs/ssl_key/file.crt", "utf8");
const options = {
  pccsUrl: "https://127.0.0.1:18081",
  pccsCaPem: pem,
  getCollateral: true,
  checkRevocations: true,
  network: { retries: false, timeoutMs: 8000 },
};
const fresh = () => mkdtempSync("./tdx-");
const warm = fresh();
async function verify(cacheDir, override = {}) {
  const r = await verifier.verifyTdxQuote(quote, {
    ...options,
    cacheDir,
    ...override,
  });
  assert.equal(r.result.quoteIntegrity, true);
  assert.equal(r.result.certChainRevocationStatusOk, true);
  return r.result.tdxTcbStatus;
}
async function withPccs(task) {
  const proc = spawn(process.execPath, ["pccs_server.js"], {
    cwd: "pccs",
    stdio: "ignore",
  });
  const exit = once(proc, "exit");
  try {
    for (let i = 0; i < 60; i++) {
      assert.equal(proc.exitCode, null, "PCCS exited");
      const up = await new Promise((resolve) => {
        const socket = net.connect(18081, "127.0.0.1", () => {
          socket.destroy();
          resolve(true);
        });
        socket.on("error", () => resolve(false));
      });
      if (up) return await task();
      await wait(250);
    }
    throw Error("PCCS startup timed out");
  } finally {
    proc.kill();
    const timer = setTimeout(() => proc.kill("SIGKILL"), 3000);
    await exit;
    clearTimeout(timer);
  }
}
await withPccs(async () => {
  await assert.rejects(
    verify(fresh(), { pccsCaPem: undefined }),
    /fetch|certificate|collateral/i,
  );
  console.log("Offline PCCS verified", await verify(warm));
});
await assert.rejects(verify(fresh()), /fetch|collateral|connect/i);
console.log("Cold outage rejected");
console.log("Warm outage", await verify(warm));
await withPccs(async () => console.log("Recovery", await verify(fresh())));
