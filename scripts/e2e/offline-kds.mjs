// Runs in the Cached KDS network namespace with no external interfaces.
import assert from "node:assert/strict";
import { readFileSync as read, mkdtempSync } from "node:fs";
import { X509Certificate } from "node:crypto";
import { request } from "node:https";
import { networkInterfaces } from "node:os";
import {
  TeeEvidence,
  verifyTeeEvidence,
} from "@super-protocol/attestation-wasm/node";
import { kdsPaths } from "@super-protocol/attestation-common/node";

assert.deepEqual(Object.keys(networkInterfaces()), ["lo"]);
const mode = process.argv[2];
const text = (name) => read(name, "utf8").trim();
const ca = text("active.pem");
const url = "https://127.0.0.1:8443";
const evidence = TeeEvidence.decode(
  Buffer.from(JSON.parse(text("fixture.json")).evidenceBase64, "base64"),
);
const snp = evidence.amdSevSnpQemu;
const [ark, ask, vcek] = [0, 1, 2].map(
  (type) => snp.certs.find((c) => c.type === type).cert,
);
const embedded = TeeEvidence.encode(evidence).finish();
snp.certs = [];
const empty = TeeEvidence.encode(evidence).finish();
const verify = (pem = ca, bytes = empty) =>
  verifyTeeEvidence(bytes, {
    sevSnp: {
      kdsUrl: url,
      kdsCaPem: pem,
      cacheDir: mkdtempSync("/tmp/cold-"),
      checkRevocation: true,
      network: { retries: false, timeoutMs: 8000 },
    },
  });
function call(path, body) {
  return new Promise((resolve, reject) => {
    const req = request(
      url + path,
      {
        ca,
        method: body ? "POST" : "GET",
        headers: body
          ? {
              authorization: "Bearer " + text("token"),
              "content-type": "application/json",
            }
          : {},
      },
      (res) => {
        res.resume();
        res.on("end", () => resolve(res.statusCode));
      },
    );
    req.on("error", reject);
    req.end(body ? JSON.stringify(body) : undefined);
  });
}
const paths = kdsPaths(snp.snpReport.rawReport, "Genoa");
for (let i = 0; i < 30; i++) {
  try {
    await call("/");
    break;
  } catch (err) {
    if (i === 29) throw err;
    await new Promise((r) => setTimeout(r, 500));
  }
}
if (mode === "import") {
  const crl = read("Genoa.crl");
  const damaged = Buffer.from(crl);
  damaged[damaged.length - 1] ^= 1;
  await assert.rejects(verify(ca, embedded), /crl|unavailable|pending|failed/i);
  let id;
  for (let i = 0; i < 2; i++)
    await assert.rejects(verify(), (err) => {
      id ??= err.requestId;
      return (
        err.code === "CERTIFICATE_PENDING" &&
        !!id &&
        id === err.requestId &&
        err.retryAfter > 0
      );
    });
  const changed = new URL(url + paths.vcek);
  const old = Number(changed.searchParams.get("blSPL"));
  changed.searchParams.set("blSPL", String(old === 0 ? 1 : old - 1));
  assert.equal(await call(changed.pathname + changed.search), 503);
  for (const [kind, bytes] of [
    [
      "chains/Genoa",
      Buffer.from([ask, ark].map((c) => new X509Certificate(c)).join("\n")),
    ],
    ["crls/Genoa", read("Genoa.crl")],
    ["certificates", vcek],
  ]) {
    if (kind === "crls/Genoa") {
      const bad = await call("/api/v1/admin/crls/Genoa/import", {
        dataBase64: damaged.toString("base64"),
      });
      assert.ok([400, 422].includes(bad), "Invalid CRL returned " + bad);
      assert.notEqual(await call(paths.crl), 200);
    }
    const status = await call("/api/v1/admin/" + kind + "/import", {
      dataBase64: Buffer.from(bytes).toString("base64"),
      requestId: kind === "certificates" ? id : undefined,
    });
    assert.ok(status >= 200 && status < 300, kind + " HTTP " + status);
  }
  assert.equal(await call(changed.pathname + changed.search), 503);
  assert.equal(
    (await verify(ca, embedded)).result.certChainRevocationStatusOk,
    true,
  );
  const clock = Date.now;
  const expiry = Number(text("expiry")) * 1000;
  assert.ok(expiry > clock());
  try {
    Date.now = () => expiry + 60000;
    await assert.rejects(verify(ca, embedded), /crl|expired|valid/i);
  } finally {
    Date.now = clock;
  }
  console.log(
    "Missing, corrupt and expired CRLs rejected; valid import restored verification",
  );
  console.log(
    "Pending deduplication, manual import and distinct TCB isolation passed",
  );
}
for (const result of await Promise.all(
  Array.from({ length: 4 }, () => verify()),
)) {
  assert.equal(result.result.attestationReportIntegrity, true);
  assert.equal(result.result.certChainRevocationStatusOk, true);
}
await assert.rejects(
  verify(text("wrong.pem")),
  (err) => err.code === "NETWORK_ERROR",
);
console.log(
  mode,
  "fresh WASM verification, revocation and CA isolation passed",
);
