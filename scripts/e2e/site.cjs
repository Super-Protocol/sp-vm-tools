const fs = require("fs");
const port = Number(process.env.SITE_PORT || 28443);
require("https")
  .createServer(
    { key: fs.readFileSync("site.key"), cert: fs.readFileSync("site.pem") },
    (req, res) => {
      const host = req.headers.host.split(".")[0];
      if (!/^(snp|tdx)[12]$/.test(host)) {
        res.writeHead(404);
        res.end();
        return;
      }
      if (req.url === "/.well-known/swarm-evidence") {
        console.log(host, "bundle fetched");
        res.setHeader("content-type", "application/json");
        if (!fs.existsSync(host + ".bundle")) {
          res.writeHead(404);
          res.end();
          return;
        }
        res.end(fs.readFileSync(host + ".bundle"));
      } else res.end("Isolated attestation test");
    },
  )
  .listen(port, "127.0.0.1");
