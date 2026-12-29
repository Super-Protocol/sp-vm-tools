import fs from "node:fs";
import { createServer, get } from "node:https";
import { X509Certificate } from "node:crypto";
import assert from "node:assert/strict";
import * as wasm from "@super-protocol/attestation-wasm/node";
import {
  kdsPaths,
  splitKdsChain,
} from "@super-protocol/attestation-common/node";
const read = (f) => fs.readFileSync(f);
const ca = read("tls/server.crt").toString();
const raw = read("snp1.bin"),
  e = wasm.TeeEvidence.decode(raw);
const paths = kdsPaths(e.amdSevSnpQemu.snpReport.rawReport, "Genoa");
const download = (path) =>
  new Promise((resolve, reject) => {
    get(
      "https://127.0.0.1:" + read("offline.port").toString().trim() + path,
      { ca },
      (res) => {
        const list = [];
        res.on("data", (data) => list.push(data));
        res.on("end", () => {
          if (res.statusCode === 200) resolve(Buffer.concat(list));
          else reject(Error("KDS unavailable"));
        });
      },
    ).on("error", reject);
  });
const { ark, ask } = splitKdsChain(await download(paths.chain));
const vcek = await download(paths.vcek),
  crl = await download(paths.crl);
e.amdSevSnpQemu.certs = [ark, ask, vcek].map((cert, type) => ({ type, cert }));
const embedded = wasm.TeeEvidence.encode(e).finish();
let status = 200,
  data = crl,
  requests = [];
const srv = createServer(
  { key: read("tls/server.key"), cert: ca },
  (req, res) => {
    requests.push(req.url === paths.crl ? "crl" : "other");
    res.writeHead(status);
    res.end(data);
  },
);
await new Promise((r) => srv.listen(0, "127.0.0.1", r));
const url = "https://127.0.0.1:" + srv.address().port;
const cold = () => fs.mkdtempSync("neg-");
const verify = (bytes = embedded, cacheDir = cold(), kdsUrl = url) =>
  wasm.verifyTeeEvidence(bytes, {
    sevSnp: {
      kdsUrl,
      kdsCaPem: ca,
      cacheDir,
      checkRevocation: true,
      network: { retries: false },
    },
  });
const clock = Date.now;
try {
  const warm = cold();
  const r = await verify(embedded, warm);
  assert(
    r.result.attestationReportIntegrity && r.result.certChainRevocationStatusOk,
  );
  assert.deepEqual(requests, ["crl"]);
  console.log("Embedded chain, CRL only: PASS");
  const policy = wasm.parsePolicySet({
    Genoa: [{ name: "snp", operator: "ge", value: 255 }],
  });
  assert.throws(() => wasm.verifyPolicy(r.result, policy));
  console.log("TCB below test policy: PASS");
  status = 503;
  await assert.rejects(verify());
  const cached = await verify(embedded, warm);
  assert(cached.result.certChainRevocationStatusOk);
  console.log("Missing CRL fails cold, valid cache succeeds: PASS");
  status = 200;
  data = Buffer.from(crl);
  data[data.length - 1] ^= 1;
  await assert.rejects(verify(), /crl|signature/i);
  console.log("Invalid CRL signature: PASS");
  data = crl;
  const { execFileSync } = await import("node:child_process");
  const exp = Date.parse(
    execFileSync(
      "openssl",
      ["crl", "-inform", "DER", "-noout", "-nextupdate"],
      { input: crl },
    )
      .toString()
      .split("=")[1],
  );
  assert(Number.isFinite(exp));
  Date.now = () => exp + 60000;
  await assert.rejects(verify(embedded, warm), /crl|expir|valid/i);
  Date.now = clock;
  console.log("Expired CRL rejected with process-local test clock: PASS");
  const alt = wasm.TeeEvidence.decode(
    Buffer.from(JSON.parse(read("fixture.json")).evidenceBase64, "base64"),
  );
  const foreign = alt.amdSevSnpQemu.certs.find((x) => x.type === 2).cert;
  if (!new X509Certificate(foreign).raw.equals(new X509Certificate(vcek).raw)) {
    e.amdSevSnpQemu.certs[2].cert = foreign;
    const bad = await verify(wasm.TeeEvidence.encode(e).finish()).catch(
      () => null,
    );
    assert(!bad?.result?.attestationReportIntegrity);
    console.log("Mismatched VCEK rejected: PASS");
  } else throw Error("The negative fixture must contain a different VCEK");
} finally {
  Date.now = clock;
  srv.close();
}
