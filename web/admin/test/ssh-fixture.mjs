import { createHash, generateKeyPairSync } from "node:crypto";
import { request } from "node:https";
import ssh2 from "ssh2";

const { Server, utils } = ssh2;
const [origin, encodedCertificate] = process.argv.slice(2);
if (new URL(origin).hostname !== "127.0.0.1") throw new Error("Expected loopback fixture");
const certificate = Buffer.from(encodedCertificate, "base64");
const { privateKey: key } = generateKeyPairSync("ec", {
  namedCurve: "prime256v1",
  privateKeyEncoding: { format: "pem", type: "sec1" },
});
const fingerprint = "SHA256:" + createHash("sha256").update(utils.parseKey(key).getPublicSSH())
  .digest("base64").replace(/=+$/, "");

function registerKey(publicKey, stream) {
  const req = request(new URL("/fixture-enroll", origin), {
    method: "POST",
    ca: certificate,
    headers: { "content-type": "application/json" },
    timeout: 5000,
  }, res => {
    let result = "";
    res.setEncoding("utf8");
    res.on("data", data => { result += data; });
    res.on("end", () => {
      if (res.statusCode !== 201) return finish(stream, 1);
      const { server_id, device_id } = JSON.parse(result);
      finish(stream, 0, JSON.stringify({ server_id, device: { id: device_id } }));
    });
  });
  req.on("timeout", () => req.destroy());
  req.on("error", () => finish(stream, 1));
  req.end(JSON.stringify({ name: "SSH simulator fixture", public_key: publicKey }));
}

function finish(stream, status, output = "") {
  if (output) stream.write(output);
  stream.exit(status);
  stream.end();
}

const server = new Server({ hostKeys: [key] }, client => {
  client.on("error", () => {});
  client.on("authentication", ctx => {
    if (ctx.username === "root" && ctx.method === "password" && ctx.password === "local-ssh-fixture") {
      ctx.accept();
    } else {
      ctx.reject(["password"]);
    }
  });
  client.on("ready", () => {
    client.on("session", accept => {
      accept().on("exec", (acceptCommand, _rejectCommand, { command }) => {
        const stream = acceptCommand();
        if (command.startsWith('test "$(id -u)')) return finish(stream, 0);
        if (command.startsWith("if test -x /apps/")) return finish(stream, 0, "apps");
        if (command.startsWith("if test -r /var/lib/portkeeper/")) return finish(stream, 0, "state");
        if (command.endsWith(" -bootstrap-info")) {
          const metadata = JSON.stringify({ admin_enabled: true, certificate_pem: certificate.toString() });
          return finish(stream, 0, metadata);
        }
        const registration = command.match(/ -device add .* -device-key '([A-Za-z0-9_-]+)'$/);
        if (registration) return registerKey(registration[1], stream);
        finish(stream, 1);
      });
    });
  });
});
server.listen(0, "127.0.0.1", () => {
  process.stdout.write(JSON.stringify({ port: server.address().port, fingerprint }) + "\n");
});
