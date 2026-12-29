const crypto = require("node:crypto"),
  fs = require("fs");
const text = (f) => fs.readFileSync(f, "utf8").trim();
if (
  !/^(snp|tdx)[12]$/.test(process.argv[2]) ||
  text("/etc/swarm/swarm-network-type") !== "untrusted"
)
  throw Error("Disposable guests only");
const hostname = process.argv[2] + ".test";
const tlsLeaf = text("/tmp/e7/site.pem");
const certFingerprint =
  "sha256/" +
  crypto
    .createHash("sha256")
    .update(new crypto.X509Certificate(tlsLeaf).raw)
    .digest("base64url");
process.chdir("/etc/super/certs/vm");
const key = crypto.createPrivateKey(text("vm_key.pem"));
const certChain = (text("vm_cert.pem") + "\n" + text("vm_ca.pem")).match(
  /-----BEGIN CERTIFICATE-----[^-]+-----END CERTIFICATE-----/g,
);
if (!new crypto.X509Certificate(certChain[0]).checkPrivateKey(key))
  throw Error("key mismatch");
const alg = key.asymmetricKeyType === "rsa" ? "RS256" : "ES256K";
const payload = {
  version: "1",
  kind: "DeploymentEvidence",
  hostname,
  issuedAt: new Date().toISOString(),
  certFingerprint,
};
const encode = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");
const base =
  encode({ alg }) +
  "." +
  encode({
    ...payload,
    evidenceDigest:
      "sha256/" +
      crypto
        .createHash("sha256")
        .update(fs.readFileSync("/tmp/e7/vm.json"))
        .digest("base64url"),
  });
const jws =
  base +
  "." +
  crypto
    .sign("sha256", Buffer.from(base), { key, dsaEncoding: "ieee-p1363" })
    .toString("base64url");
console.log(JSON.stringify({ ...payload, jws, certChain, tlsLeaf }));
