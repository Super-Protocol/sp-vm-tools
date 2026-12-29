import { readFileSync as read, mkdtempSync } from "node:fs";
import { request } from "node:https";
import assert from "node:assert/strict";
import * as wasm from "@super-protocol/attestation-wasm/node";
import { kdsPaths } from "@super-protocol/attestation-common/node";

const text = (f) => read(f, "utf8").trim();
const ca = text("tls/server.crt");
const url = (mode) => "https://127.0.0.1:" + text(mode + ".port");
const input = ["snp1", "snp2"].map((n) => read(n + ".bin"));
const paths = input.map((v) =>
  kdsPaths(
    wasm.TeeEvidence.decode(v).amdSevSnpQemu.snpReport.rawReport,
    "Genoa",
  ),
);
function verify(data, mode, pem = ca) {
  return wasm.verifyTeeEvidence(data, {
    sevSnp: {
      kdsUrl: url(mode),
      kdsCaPem: pem,
      cacheDir: mkdtempSync("cache-"),
      checkRevocation: true,
      network: { retries: false, timeoutMs: 40000 },
    },
  });
}
function call(mode, path, data) {
  return new Promise((ok, fail) => {
    const req = request(
      url(mode) + path,
      {
        method: data ? "POST" : "GET",
        ca,
        headers: data
          ? {
              "content-type": "application/json",
              authorization: "Bearer " + text("token"),
            }
          : {},
      },
      (res) => {
        const list = [];
        res.on("data", (v) => list.push(v));
        res.on("end", () =>
          res.statusCode >= 400
            ? fail(Error("KDS HTTP " + res.statusCode))
            : ok(Buffer.concat(list)),
        );
      },
    );
    req.on("error", fail);
    req.end(data ? JSON.stringify(data) : undefined);
  });
}
async function main() {
  const ids = [];
  for (const raw of input) {
    const r = await verify(raw, "online");
    assert.equal(r.result.certChainRevocationStatusOk, true);
    if (process.argv[2] === "verify") continue;
    await assert.rejects(verify(raw, "offline"), (e) => {
      ids.push(e.requestId);
      return (
        e.code === "CERTIFICATE_PENDING" && !!e.requestId && e.retryAfter > 0
      );
    });
  }
  if (ids.length) {
    assert(
      paths[0].vcek === paths[1].vcek,
      "Test reports have different Chip ID/TCB",
    );
    assert(ids[0] === ids[1], "Duplicate request");
    console.log("Online VCEK and CRL OK, one pending request for both guests");
    if (process.argv[2] === "pending") return;
    for (const [kind, path] of [
      ["chains/Genoa", "chain"],
      ["crls/Genoa", "crl"],
      ["certificates", "vcek"],
    ]) {
      const file = await call("online", paths[0][path]);
      await call("offline", "/api/v1/admin/" + kind + "/import", {
        dataBase64: file.toString("base64"),
        requestId: path === "vcek" ? ids[0] : undefined,
      });
      console.log(kind, "imported");
    }
  }
  for (const raw of input) {
    for (const pem of [ca, ca + "\n" + text("pccs.pem")]) {
      const r = await verify(raw, "offline", pem);
      assert.equal(r.result.certChainRevocationStatusOk, true);
    }
    await assert.rejects(verify(raw, "offline", text("pccs.pem")));
  }
  console.log(
    "Offline import, fresh client caches, trust isolation and CA bundle OK",
  );
}
main().catch((e) => {
  console.error(
    e.message.replace(/[0-9a-f]{48,}/gi, "[redacted]").slice(0, 200),
  );
  process.exitCode = 1;
});
