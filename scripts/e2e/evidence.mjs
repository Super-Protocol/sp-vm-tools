// Run from the guest test directory, with node_modules pointing to the baked PKI packages.
import fs from "node:fs";
import { randomBytes } from "node:crypto";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { FsBytesCache } from "@super-protocol/attestation-common/node";
import * as wasm from "@super-protocol/attestation-wasm/node";

const [action, platform, mode, label] = process.argv.slice(2);
const read = (f) => fs.readFileSync(f);
const text = (f) => read(f).toString().trim();
const snp = platform === "snp";
const config = JSON.parse(text("vm.json"));
const cacheDir = process.env.CACHE || "/tmp/snp-mrenclave-cache";
async function seed(dir) {
  await new FsBytesCache(dir + "/asset", 100).set(
    config.image.prefix,
    read("vm.json"),
    86400000,
  );
  await new FsBytesCache(dir + "/ovmf", 100).set(
    config.bios_amd.sha256,
    read("OVMF_AMD.fd"),
  );
}
async function generate() {
  const { TeeNative } = createRequire(import.meta.url)(
    "@super-protocol/addons-tee",
  );
  const nonce = randomBytes(64);
  const bytes = snp
    ? await TeeNative.SevSNP.generateSerializedSnpReportOnly(nonce)
    : await new TeeNative.DcapQuoteVerifyService().generateSerializedTDXQemuEvidence(
        nonce,
      );
  fs.writeFileSync(label + ".bin", bytes);
  fs.writeFileSync(label + ".nonce", nonce);
  console.log("Generated", platform, bytes.length);
}
async function verify() {
  const local = mode === "online";
  const network = { retries: false, timeoutMs: 30000 };
  const dir =
    process.env.COLD || action === "outage"
      ? fs.mkdtempSync("/tmp/e7-verify-")
      : "/tmp/e7/verification-cache";
  const opts = {
    tdx: {
      getCollateral: true,
      checkRevocations: true,
      cacheDir: dir,
      network,
      pccsUrl: local ? "https://127.0.0.1:8081" : "https://pccs.test",
      pccsCaPem: text(local ? "/etc/swarm/pccs-local-ca.pem" : "pccs.pem"),
    },
    sevSnp: {
      checkRevocation: true,
      cacheDir: dir,
      network,
      ...(local
        ? {}
        : { kdsUrl: "https://kds.test", kdsCaPem: text("kds.pem") }),
    },
  };
  const bytes = read(label + ".bin");
  const decoded = wasm.TeeEvidence.decode(bytes);
  const nonce = read(label + ".nonce");
  const valid = async (data, expected) => {
    const checked = await wasm.verifyTeeEvidence(data, opts);
    const r = checked.result;
    assert.equal(snp ? r.attestationReportIntegrity : r.quoteIntegrity, true);
    assert.equal(r.certChainRevocationStatusOk, true);
    if (!Buffer.from(checked.reportData).equals(expected))
      throw Error("reportData mismatch");
    return r;
  };
  if (action === "outage") {
    assert.equal(mode, "site");
    if (snp) opts.sevSnp.kdsUrl = "https://kds.test:29998";
    else opts.tdx.pccsUrl = "https://pccs.test:29998";
    await assert.rejects(
      wasm.verifyTeeEvidence(bytes, opts),
      /NETWORK_ERROR|fetch failed/i,
    );
    console.log(platform, "unavailable site rejected");
    return;
  }
  const r = await valid(bytes, nonce);
  const m = snp
    ? await wasm.calculateSnpSingleCoreMrEnclave(
        decoded.amdSevSnpQemu.snpReport,
        { cacheDir },
      )
    : (await wasm.calculateMrEnclave(bytes)).mrEnclave;
  assert.equal(m.length, 32);
  await assert.rejects(valid(bytes, randomBytes(64)), /reportData mismatch/);
  if (snp) decoded.amdSevSnpQemu.snpReport.rawReport[80] ^= 1;
  else decoded.intelTdxQemu.quote[60] ^= 1;
  await assert.rejects(valid(wasm.TeeEvidence.encode(decoded).finish(), nonce));
  if (!local) {
    const target = snp ? opts.sevSnp : opts.tdx;
    target[snp ? "kdsCaPem" : "pccsCaPem"] = text(snp ? "pccs.pem" : "kds.pem");
    await assert.rejects(valid(bytes, nonce));
  }
  console.log(
    JSON.stringify({
      platform,
      mode,
      integrity: true,
      crl: true,
      measurementBytes: m.length,
      reportData: true,
      tamperRejected: true,
      swappedCaRejected: local ? null : true,
      tcb: r.tdxTcbStatus,
      generation: r.cpuGeneration,
    }),
  );
}
try {
  if (action === "seed") await seed(cacheDir);
  else if (action === "generate") await generate();
  else if (action === "verify" || action === "outage") await verify();
  else throw Error("Unsupported action");
} catch (e) {
  console.error(
    (e.code || "") +
      " " +
      String(e.message)
        .replace(/[0-9a-f]{48,}/gi, "[redacted]")
        .slice(0, 320),
  );
  process.exitCode = 1;
}
